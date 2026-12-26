#include "SystemMonitorInternal.h"

#include <SystemConfiguration/SystemConfiguration.h>
#include <errno.h>
#include <ifaddrs.h>
#include <math.h>
#include <net/route.h>
#include <netdb.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>

static bool mm_is_physical_iface(const char *name) {
    return (strncmp(name, "en", 2) == 0) || (strncmp(name, "pdp_ip", 6) == 0);
}


void mm_monitor_record_wifi(MMSystemMonitor *m,
                            bool power_on,
                            bool connected,
                            int rssi,
                            int noise,
                            double tx_rate_mbps,
                            const char *iface_name) {
    if (!m) return;
    m->snap.wifiPowerOn = power_on;
    m->snap.wifiConnected = connected;
    m->snap.wifiRSSI = rssi;
    m->snap.wifiNoise = noise;
    m->snap.wifiTxRateMbps = tx_rate_mbps;
    if (!iface_name || iface_name[0] == '\0') {
        m->snap.wifiInterface[0] = '\0';
        strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
        m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';
    } else {
        if (strcmp(m->snap.wifiInterface, iface_name) != 0) {
            strncpy(m->snap.wifiInterface, iface_name, sizeof(m->snap.wifiInterface) - 1);
            m->snap.wifiInterface[sizeof(m->snap.wifiInterface) - 1] = '\0';
            strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
            m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';
        }
    }
    if (!power_on || !connected) {
        strncpy(m->snap.wifiIPAddress, "-", sizeof(m->snap.wifiIPAddress) - 1);
        m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';
    }
}


// MARK: - Network

// Interface classification from SCNetworkInterfaceGetInterfaceType, used
// internally to find the Ethernet interface; not part of the snapshot.
// The type enum and cache live in SystemMonitor.h/CoreHelpers.c so the
// TTL policy is unit-tested: authoritative Ethernet/Wi-Fi/cellular
// classifications are cached 5 minutes, fallback/Other only 15 s, and
// wake invalidates the cache. A USB/Thunderbolt Ethernet that appears
// before SystemConfiguration registers it therefore recovers promptly
// instead of staying Other until relaunch.

static MMNetIfaceEntry *mm_find_or_add_iface(MMSystemMonitor *m, uint16_t index,
                                             double now_uptime) {
    // Fast path: a tracked index whose name was validated recently
    // needs no if_indextoname() this tick. The name is re-resolved on
    // the MM_INTERFACE_NAME_CHECK_INTERVAL_SECONDS cadence and after
    // wake, so index reuse is still caught (see below).
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (e->index != index || e->name[0] == '\0') continue;
        if (!mm_interface_name_check_due(e->name_checked_uptime,
                                         now_uptime)) {
            e->last_seen_uptime = now_uptime;
            return e;
        }
        break;
    }
    char name_buf[IFNAMSIZ] = {0};
    if (!if_indextoname((unsigned int)index, name_buf)) return NULL;
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (e->index != index) continue;
        if (strcmp(e->name, name_buf) != 0) {
            // Index reused by a different interface: drop the old identity
            // and counter baseline instead of misclassifying forever.
            memset(e, 0, sizeof(*e));
            e->index = index;
            strncpy(e->name, name_buf, sizeof(e->name) - 1);
            e->is_physical = mm_is_physical_iface(e->name);
        }
        e->name_checked_uptime = now_uptime;
        e->last_seen_uptime = now_uptime;
        return e;
    }
    if (m->net_iface_count >= MM_MAX_NET_IFACES) {
        // Evict the stalest entry not seen this tick so transient
        // interfaces (VPN/bridge churn) cannot lock out physical ones.
        int victim = -1;
        double oldest = now_uptime;
        for (int i = 0; i < m->net_iface_count; i++) {
            MMNetIfaceEntry *e = &m->net_ifaces[i];
            if (!e->seen_this_tick && e->last_seen_uptime < oldest) {
                oldest = e->last_seen_uptime;
                victim = i;
            }
        }
        if (victim < 0) return NULL;
        m->net_ifaces[victim] = m->net_ifaces[--m->net_iface_count];
    }
    MMNetIfaceEntry *e = &m->net_ifaces[m->net_iface_count++];
    memset(e, 0, sizeof(*e));
    e->index = index;
    strncpy(e->name, name_buf, sizeof(e->name) - 1);
    e->is_physical = mm_is_physical_iface(e->name);
    e->name_checked_uptime = now_uptime;
    e->last_seen_uptime = now_uptime;
    return e;
}

// The interface carrying the default route, per configd. Empty when there
// is no default route.
static void mm_primary_interface_name(char *out, size_t out_len) {
    out[0] = '\0';
    // Created once and kept: this runs on the sampler queue only. A
    // failed creation is retried on the next call because store stays
    // NULL; a missing value simply means no default route is known.
    static SCDynamicStoreRef store = NULL;
    if (!store) store = SCDynamicStoreCreate(NULL, CFSTR("MiniMonitor"), NULL, NULL);
    if (!store) return;
    CFDictionaryRef global = (CFDictionaryRef)SCDynamicStoreCopyValue(
        store, CFSTR("State:/Network/Global/IPv4"));
    if (global) {
        if (CFGetTypeID(global) == CFDictionaryGetTypeID()) {
            CFStringRef primary = (CFStringRef)CFDictionaryGetValue(
                global, CFSTR("PrimaryInterface"));
            if (primary && CFGetTypeID(primary) == CFStringGetTypeID()) {
                CFStringGetCString(primary, out, (CFIndex)out_len, kCFStringEncodingUTF8);
            }
        }
        CFRelease(global);
    }
}

// Classify one SystemConfiguration entry. `authoritative` is false
// only when the entry exists but carries no type string at all.
static MMNetInterfaceType mm_classify_sc_interface(SCNetworkInterfaceRef iface,
                                                   bool *out_authoritative) {
    CFStringRef type = SCNetworkInterfaceGetInterfaceType(iface);
    *out_authoritative = type != NULL;
    if (type && CFStringCompare(type, kSCNetworkInterfaceTypeIEEE80211, 0) == kCFCompareEqualTo) {
        return MM_INTERFACE_TYPE_WIFI;
    }
    if (type && CFStringCompare(type, kSCNetworkInterfaceTypeEthernet, 0) == kCFCompareEqualTo) {
        return MM_INTERFACE_TYPE_ETHERNET;
    }
    if (type && CFStringCompare(type, kSCNetworkInterfaceTypeWWAN, 0) == kCFCompareEqualTo) {
        return MM_INTERFACE_TYPE_CELLULAR;
    }
    // Entry exists but its type is missing/unrecognized: Other for
    // now, short TTL via the cache policy.
    return MM_INTERFACE_TYPE_OTHER;
}

// One lazy SystemConfiguration enumeration per network sample, shared by
// counter classification and IP selection. A failed enumeration is also
// memoized for that sample; the negative-cache TTL still controls retries.
typedef struct {
    bool attempted;
    CFArrayRef interfaces;
} MMInterfaceLookup;

static MMNetInterfaceType mm_interface_type_for_bsd(MMSystemMonitor *m,
                                                    const char *bsd_name,
                                                    const char *wifi_name,
                                                    double now_uptime,
                                                    MMInterfaceLookup *lookup) {
    if (!bsd_name || bsd_name[0] == '\0' || strcmp(bsd_name, "-") == 0) {
        return MM_INTERFACE_TYPE_UNKNOWN;
    }
    MMNetInterfaceType cached = MM_INTERFACE_TYPE_UNKNOWN;
    if (mm_interface_type_cache_lookup(&m->interface_type_cache, bsd_name,
                                       now_uptime, &cached)) {
        return cached;
    }
    // Populate the whole cache only on the first miss. A VPN or
    // transient adapter absent from SystemConfiguration can cause other
    // misses in this same tick; they reuse the array rather than calling
    // configd again or repeatedly repopulating and evicting cache entries.
    bool first_miss = !lookup->attempted;
    if (first_miss) {
        lookup->attempted = true;
        lookup->interfaces = SCNetworkInterfaceCopyAll();
    }
    MMNetInterfaceType result = MM_INTERFACE_TYPE_UNKNOWN;
    bool authoritative = false;
    if (lookup->interfaces) {
        CFIndex count = CFArrayGetCount(lookup->interfaces);
        for (CFIndex i = 0; i < count; i++) {
            SCNetworkInterfaceRef iface =
                (SCNetworkInterfaceRef)CFArrayGetValueAtIndex(lookup->interfaces, i);
            CFStringRef bsd = SCNetworkInterfaceGetBSDName(iface);
            if (!bsd) continue;
            char name_buf[32];
            if (!CFStringGetCString(bsd, name_buf, sizeof(name_buf), kCFStringEncodingUTF8)) continue;
            if (strcmp(name_buf, bsd_name) == 0) {
                result = mm_classify_sc_interface(iface, &authoritative);
                if (!first_miss) break;
                continue;
            }
            if (first_miss) {
                bool entry_authoritative = false;
                MMNetInterfaceType entry_type =
                    mm_classify_sc_interface(iface, &entry_authoritative);
                mm_interface_type_cache_store(&m->interface_type_cache, name_buf,
                                              entry_type, entry_authoritative,
                                              now_uptime);
            }
        }
    }
    if (result == MM_INTERFACE_TYPE_UNKNOWN) {
        // Fallback when SystemConfiguration has no entry yet (e.g. a
        // just-plugged USB Ethernet, or VPN-only): the Wi-Fi interface
        // name is known exactly from CoreWLAN. Fallbacks are cached
        // only briefly so registration can replace them.
        if (wifi_name && wifi_name[0] != '\0' && strcmp(bsd_name, wifi_name) == 0) {
            result = MM_INTERFACE_TYPE_WIFI;
        } else if (strncmp(bsd_name, "pdp_ip", 6) == 0) {
            result = MM_INTERFACE_TYPE_CELLULAR;
        } else {
            result = MM_INTERFACE_TYPE_OTHER;
        }
        authoritative = false;
    }
    mm_interface_type_cache_store(&m->interface_type_cache, bsd_name, result,
                                  authoritative, now_uptime);
    return result;
}

static void mm_refresh_network_ip(MMSystemMonitor *m, bool use_physical,
                                  double now_uptime, MMInterfaceLookup *lookup) {
    m->last_ip_uptime = now_uptime;
    m->snap.networkIPLookupAvailable = false;
    m->snap.networkHasIPv4 = false;
    char primary_iface[32];
    mm_primary_interface_name(primary_iface, sizeof(primary_iface));
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) != 0 || !ifaddr) return;
    m->snap.networkIPLookupAvailable = true;

    char best_iface[32] = "-", best_ip[64] = "-";
    int best_tier = -1;
    uint64_t best_traffic = 0;

    char best_wifi_ip[64] = "-";
    int best_wifi_tier = -1;

    char best_eth_iface[32] = "-", best_eth_ip[64] = "-";
    uint64_t best_eth_traffic = 0;

    const unsigned int req_flags = (unsigned int)(IFF_UP | IFF_RUNNING);
    const unsigned int lo_flag = (unsigned int)IFF_LOOPBACK;
    char host[NI_MAXHOST];

    for (struct ifaddrs *p = ifaddr; p != NULL; p = p->ifa_next) {
        if (!p->ifa_name || !p->ifa_addr) continue;
        if ((p->ifa_flags & lo_flag) != 0 || (p->ifa_flags & req_flags) != req_flags) continue;
        if (p->ifa_addr->sa_family != AF_INET) continue;

        host[0] = '\0';
        if (getnameinfo(p->ifa_addr, (socklen_t)p->ifa_addr->sa_len, host, (socklen_t)sizeof(host), NULL, 0, NI_NUMERICHOST) != 0) {
            continue;
        }
        bool is_ll = (strncmp(host, "169.254.", 8) == 0);
        bool is_phys = mm_is_physical_iface(p->ifa_name);
        int tier = (is_phys && !is_ll) ? 2 : (!is_ll ? 1 : 0);
        // The default-route interface wins over the traffic heuristic, so
        // an Ethernet primary is not masked by a busier-looking Wi-Fi.
        if (!is_ll && primary_iface[0] != '\0' && strcmp(p->ifa_name, primary_iface) == 0) {
            tier = 3;
        }

        if (m->snap.wifiInterface[0] != '\0' && strcmp(p->ifa_name, m->snap.wifiInterface) == 0) {
            int wtier = is_ll ? 0 : 1;
            if (wtier > best_wifi_tier) {
                best_wifi_tier = wtier;
                strncpy(best_wifi_ip, host, sizeof(best_wifi_ip) - 1);
                best_wifi_ip[sizeof(best_wifi_ip) - 1] = '\0';
            }
        }

        uint64_t traffic = 0;
        for (int i = 0; i < m->net_iface_count; i++) {
            MMNetIfaceEntry *e = &m->net_ifaces[i];
            if (e->seen_this_tick && (!use_physical || e->is_physical) && strcmp(e->name, p->ifa_name) == 0) {
                traffic = e->curr_in + e->curr_out;
                break;
            }
        }
        if (tier > best_tier || (tier == best_tier && traffic >= best_traffic)) {
            best_tier = tier; best_traffic = traffic;
            strncpy(best_iface, p->ifa_name, sizeof(best_iface) - 1); best_iface[sizeof(best_iface) - 1] = '\0';
            strncpy(best_ip, host, sizeof(best_ip) - 1); best_ip[sizeof(best_ip) - 1] = '\0';
        }

        // Best Ethernet interface regardless of primary, for the
        // both-connected display. Type comes from SystemConfiguration
        // (cached), not from the interface name.
        if (!is_ll && is_phys &&
            mm_interface_type_for_bsd(m, p->ifa_name, m->snap.wifiInterface,
                                      now_uptime, lookup) == MM_INTERFACE_TYPE_ETHERNET &&
            traffic >= best_eth_traffic) {
            best_eth_traffic = traffic;
            strncpy(best_eth_iface, p->ifa_name, sizeof(best_eth_iface) - 1);
            best_eth_iface[sizeof(best_eth_iface) - 1] = '\0';
            strncpy(best_eth_ip, host, sizeof(best_eth_ip) - 1);
            best_eth_ip[sizeof(best_eth_ip) - 1] = '\0';
        }
    }
    freeifaddrs(ifaddr);
    m->snap.networkHasIPv4 = strcmp(best_ip, "-") != 0;
    strncpy(m->snap.netInterface, best_iface, sizeof(m->snap.netInterface) - 1);
    m->snap.netInterface[sizeof(m->snap.netInterface) - 1] = '\0';
    strncpy(m->snap.netIPAddress, best_ip, sizeof(m->snap.netIPAddress) - 1);
    m->snap.netIPAddress[sizeof(m->snap.netIPAddress) - 1] = '\0';
    const char *wifi_ip = m->snap.wifiConnected ? best_wifi_ip : "-";
    strncpy(m->snap.wifiIPAddress, wifi_ip, sizeof(m->snap.wifiIPAddress) - 1);
    m->snap.wifiIPAddress[sizeof(m->snap.wifiIPAddress) - 1] = '\0';

    m->snap.ethConnected = (strcmp(best_eth_iface, "-") != 0);
    strncpy(m->snap.ethInterface, best_eth_iface, sizeof(m->snap.ethInterface) - 1);
    m->snap.ethInterface[sizeof(m->snap.ethInterface) - 1] = '\0';
    strncpy(m->snap.ethIPAddress, best_eth_ip, sizeof(m->snap.ethIPAddress) - 1);
    m->snap.ethIPAddress[sizeof(m->snap.ethIPAddress) - 1] = '\0';
    m->snap.ethLinkSpeedBps = 0.0;
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (!e->seen_this_tick) continue;
        if (strcmp(e->name, best_eth_iface) == 0) {
            m->snap.ethLinkSpeedBps = (double)e->baudrate;
        }
    }
}

// commit_baseline=false (warmup) computes the rate against the existing
// baseline without moving it, so the next timer point still averages over
// its full 2s interval instead of the 1.5s remainder after the warmup.
// Rate/session accounting is the pure per-interface state machine in
// CoreHelpers.c: wake, long/short intervals, interface-set changes, and
// counter resets make the rate unavailable (N/A + NaN gap) while session
// segments are preserved, never a fabricated 0 B/s.
static uint64_t mm_network_identity(uint16_t index, const char *name) {
    uint64_t hash = 1469598103934665603ULL;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
        hash ^= *p;
        hash *= 1099511628211ULL;
    }
    uint64_t identity = hash ^ ((uint64_t)index << 48) ^ (uint64_t)index;
    return identity != 0 ? identity : 1;
}

void mm_update_network(MMSystemMonitor *m,
                              bool refresh_ip,
                              bool push_history,
                              bool replace_last,
                              bool commit_baseline) {
    double now_uptime = 0.0;
    m->snap.networkAvailable = false;
    m->snap.networkRateAvailable = false;
    int mib[6] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t len = 0;
    bool parse_ok = true;
    bool ip_refreshed = false;
    MMInterfaceLookup lookup = {false, NULL};

    if (!m->net_sysctl_buf) {
        if (sysctl(mib, 6, NULL, &len, NULL, 0) != 0 || len == 0) {
            parse_ok = false;
            goto finish_history;
        }
        size_t cap = len * 2;
        if (cap < 16384) cap = 16384;
        m->net_sysctl_buf = (uint8_t *)malloc(cap);
        if (!m->net_sysctl_buf) {
            parse_ok = false;
            goto finish_history;
        }
        m->net_sysctl_cap = cap;
    }
    len = m->net_sysctl_cap;
    double read_begin = mm_uptime_seconds();
    int rc = sysctl(mib, 6, m->net_sysctl_buf, &len, NULL, 0);
    if (rc != 0 && errno == ENOMEM) {
        size_t needed = 0;
        if (sysctl(mib, 6, NULL, &needed, NULL, 0) != 0 || needed == 0) {
            parse_ok = false;
            goto finish_history;
        }
        uint8_t *nb = (uint8_t *)realloc(m->net_sysctl_buf, needed * 2);
        if (!nb) {
            parse_ok = false;
            goto finish_history;
        }
        m->net_sysctl_buf = nb;
        m->net_sysctl_cap = needed * 2;
        len = m->net_sysctl_cap;
        read_begin = mm_uptime_seconds();
        rc = sysctl(mib, 6, m->net_sysctl_buf, &len, NULL, 0);
    }
    // Retry/setup and parsing are not part of the counter interval.
    now_uptime = mm_sample_midpoint(read_begin, mm_uptime_seconds());
    if (rc != 0 || len == 0 || !isfinite(now_uptime)) {
        parse_ok = false;
        goto finish_history;
    }

    for (int i = 0; i < m->net_iface_count; i++) {
        m->net_ifaces[i].seen_this_tick = false;
    }
    const uint32_t req_flags = (uint32_t)(IFF_UP | IFF_RUNNING);
    const uint32_t lo_flag = (uint32_t)IFF_LOOPBACK;
    bool has_physical = false;
    size_t offset = 0;
    while (offset < len) {
        // NET_RT_IFLIST2 interleaves RTM_IFINFO2 records with much
        // smaller address/multicast records (ifa_msghdr is 20 bytes,
        // if_msghdr 112): read only the common msglen/type prefix
        // first and skip non-IFINFO2 records by msglen. Requiring
        // every record to hold a full if_msghdr rejected the first
        // address record and failed the whole enumeration (PR #25
        // regression: counters unavailable, IP refresh never ran).
        if (len - offset < 4) {
            parse_ok = false;
            break;
        }
        uint16_t msglen = 0;
        uint8_t msgtype = 0;
        memcpy(&msglen, m->net_sysctl_buf + offset, sizeof(msglen));
        memcpy(&msgtype, m->net_sysctl_buf + offset + 3, sizeof(msgtype));
        if (!mm_network_record_is_valid(len - offset, msglen,
                                        msgtype == RTM_IFINFO2,
                                        sizeof(struct if_msghdr2))) {
            // A truncated/malformed record means the enumeration is
            // partial; never present it as a complete counter set.
            parse_ok = false;
            break;
        }
        if (msgtype == RTM_IFINFO2) {
            struct if_msghdr2 if2m;
            memcpy(&if2m, m->net_sysctl_buf + offset, sizeof(if2m));
            uint32_t flags = (uint32_t)if2m.ifm_flags;
            if ((flags & lo_flag) == 0 &&
                (flags & req_flags) == req_flags) {
                if (if2m.ifm_index == 0) {
                    parse_ok = false;
                    break;
                }
                MMNetIfaceEntry *e = mm_find_or_add_iface(
                    m, if2m.ifm_index, now_uptime);
                if (!e) {
                    parse_ok = false;
                    break;
                }
                if (e->seen_this_tick) {
                    parse_ok = false;
                    break;
                }
                e->seen_this_tick = true;
                e->curr_in = if2m.ifm_data.ifi_ibytes;
                e->curr_out = if2m.ifm_data.ifi_obytes;
                e->baudrate = if2m.ifm_data.ifi_baudrate;
                // Physical = en*/pdp_ip* name, or an authoritative
                // SystemConfiguration Ethernet/Wi-Fi/cellular type.
                // Name-only classification is a documented limit for
                // not-yet-registered adapters.
                if (!e->is_physical) {
                    MMNetInterfaceType type = mm_interface_type_for_bsd(
                        m, e->name, m->snap.wifiInterface, now_uptime, &lookup);
                    e->is_physical =
                        type == MM_INTERFACE_TYPE_ETHERNET ||
                        type == MM_INTERFACE_TYPE_WIFI ||
                        type == MM_INTERFACE_TYPE_CELLULAR;
                }
                if (e->is_physical) has_physical = true;
            }
        }
        offset += msglen;
    }
    if (!parse_ok) goto finish_history;

    if (refresh_ip) {
        mm_refresh_network_ip(m, has_physical, mm_uptime_seconds(), &lookup);
        ip_refreshed = true;
    }

    MMNetworkInterfaceSample samples[MM_MAX_NETWORK_INTERFACES];
    int sample_count = 0;
    for (int i = 0; i < m->net_iface_count; i++) {
        MMNetIfaceEntry *e = &m->net_ifaces[i];
        if (!e->seen_this_tick) continue;
        if (has_physical && !e->is_physical) continue;
        if (sample_count >= MM_MAX_NETWORK_INTERFACES) {
            parse_ok = false;
            break;
        }
        samples[sample_count].identity =
            mm_network_identity(e->index, e->name);
        samples[sample_count].in_bytes = e->curr_in;
        samples[sample_count].out_bytes = e->curr_out;
        sample_count++;
    }
    if (!parse_ok) goto finish_history;
    if (sample_count == 0) {
        m->snap.networkAvailable = true;
        m->snap.networkRateAvailable = false;
        m->snap.networkUnavailableReason = MM_NETWORK_REASON_NO_INTERFACE;
        m->snap.netInBps = m->snap.netOutBps = 0.0;
        m->snap.ethInBps = m->snap.ethOutBps = 0.0;
        m->snap.wifiInBps = m->snap.wifiOutBps = 0.0;
        if (commit_baseline) {
            mm_network_state_invalidate_rate(&m->network_state);
            m->last_net_uptime = now_uptime;
        }
        goto finish_history;
    }

    MMNetworkResult result;
    if (!mm_network_state_update(&m->network_state, samples, sample_count,
                                 now_uptime, commit_baseline, &result)) {
        parse_ok = false;
        goto finish_history;
    }
    m->snap.networkAvailable = true;
    m->snap.networkRateAvailable = result.rate_available;
    m->snap.networkUnavailableReason = result.unavailable_reason;
    m->snap.netInBps = result.in_bps;
    m->snap.netOutBps = result.out_bps;
    m->snap.netSessionInBytes = result.session_in_bytes;
    m->snap.netSessionOutBytes = result.session_out_bytes;
    m->snap.ethInBps = m->snap.ethOutBps = 0.0;
    m->snap.wifiInBps = m->snap.wifiOutBps = 0.0;
    if (result.rate_available) {
        double elapsed = now_uptime - m->last_net_uptime;
        // last_net_uptime still holds the baseline time here; the
        // state machine already validated the interval.
        if (elapsed >= 0.1 && elapsed <= 15.0) {
            for (int i = 0; i < m->net_iface_count; i++) {
                MMNetIfaceEntry *e = &m->net_ifaces[i];
                if (!e->seen_this_tick || !e->has_prev) continue;
                if (has_physical && !e->is_physical) continue;
                if (e->curr_in < e->prev_in || e->curr_out < e->prev_out) {
                    continue;
                }
                double in_bps = (double)(e->curr_in - e->prev_in) / elapsed;
                double out_bps =
                    (double)(e->curr_out - e->prev_out) / elapsed;
                if (m->snap.ethConnected &&
                    strcmp(e->name, m->snap.ethInterface) == 0) {
                    m->snap.ethInBps = in_bps;
                    m->snap.ethOutBps = out_bps;
                }
                if (m->snap.wifiConnected &&
                    strcmp(e->name, m->snap.wifiInterface) == 0) {
                    m->snap.wifiInBps = in_bps;
                    m->snap.wifiOutBps = out_bps;
                }
            }
        }
    }
    if (commit_baseline) {
        for (int i = 0; i < m->net_iface_count; i++) {
            MMNetIfaceEntry *e = &m->net_ifaces[i];
            if (e->seen_this_tick && (!has_physical || e->is_physical)) {
                e->prev_in = e->curr_in;
                e->prev_out = e->curr_out;
                e->has_prev = true;
            } else if (!e->seen_this_tick) {
                e->has_prev = false;
            }
        }
        m->last_net_uptime = now_uptime;
    }

finish_history:
    if (!parse_ok) {
        // Address lookup is independent of counter enumeration: a
        // counter failure must not masquerade as "Address lookup
        // failed" when getifaddrs was never attempted. Partial
        // counter data is cleared first so it cannot steer the
        // traffic/link-speed heuristics.
        if (refresh_ip && !ip_refreshed) {
            for (int i = 0; i < m->net_iface_count; i++) {
                m->net_ifaces[i].seen_this_tick = false;
            }
            mm_refresh_network_ip(m, false, mm_uptime_seconds(), &lookup);
        }
        m->snap.networkAvailable = false;
        m->snap.networkRateAvailable = false;
        m->snap.networkUnavailableReason =
            MM_NETWORK_REASON_ENUMERATION_FAILED;
        m->snap.netInBps = m->snap.netOutBps = 0.0;
        m->snap.ethInBps = m->snap.ethOutBps = 0.0;
        m->snap.wifiInBps = m->snap.wifiOutBps = 0.0;
        if (commit_baseline) {
            mm_network_state_invalidate_rate(&m->network_state);
        }
    }
    if (lookup.interfaces) CFRelease(lookup.interfaces);
    bool rate_ok = m->snap.networkAvailable && m->snap.networkRateAvailable;
    if (push_history) {
        int c_in = m->snap.netHistoryCount;
        int c_out = m->snap.netHistoryCount;
        mm_history_push(m->snap.netInHistory, &c_in,
                        rate_ok ? m->snap.netInBps : NAN);
        mm_history_push(m->snap.netOutHistory, &c_out,
                        rate_ok ? m->snap.netOutBps : NAN);
        m->snap.netHistoryCount = c_in;
    } else if (replace_last && m->snap.netHistoryCount > 0) {
        int idx = m->snap.netHistoryCount - 1;
        m->snap.netInHistory[idx] = rate_ok ? m->snap.netInBps : NAN;
        m->snap.netOutHistory[idx] = rate_ok ? m->snap.netOutBps : NAN;
    }
}
