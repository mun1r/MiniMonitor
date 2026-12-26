#include "SystemMonitorInternal.h"

#include <CoreFoundation/CFPlugInCOM.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/IOBlockStorageDriver.h>
#include <IOKit/storage/IOStorageDeviceCharacteristics.h>
#include <IOKit/storage/IOStorageProtocolCharacteristics.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>

// Apple NVMe SMART user-client UUIDs & 512-byte NVMe SMART log page ABI
#define MM_NVME_SMART_USER_CLIENT_TYPE_ID CFUUIDGetConstantUUIDWithBytes(NULL, \
    0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F, \
    0xB1, 0x0B, 0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F)
#define MM_NVME_SMART_INTERFACE_ID CFUUIDGetConstantUUIDWithBytes(NULL, \
    0xCC, 0xD1, 0xDB, 0x19, 0xFD, 0x9A, 0x4D, 0xAF, \
    0xBF, 0x95, 0x12, 0x45, 0x4B, 0x23, 0x0A, 0xB6)

#pragma pack(push, 1)
typedef struct {
    uint8_t  CRITICAL_WARNING;
    uint16_t TEMPERATURE;
    uint8_t  AVAILABLE_SPARE;
    uint8_t  AVAILABLE_SPARE_THRESHOLD;
    uint8_t  PERCENTAGE_USED;
    uint8_t  RESERVED1[26];
    uint64_t DATA_UNITS_READ[2];
    uint64_t DATA_UNITS_WRITTEN[2];
    uint64_t HOST_READ_COMMANDS[2];
    uint64_t HOST_WRITE_COMMANDS[2];
    uint64_t CONTROLLER_BUSY_TIME[2];
    uint64_t POWER_CYCLES[2];
    uint64_t POWER_ON_HOURS[2];
    uint64_t UNSAFE_SHUTDOWNS[2];
    uint64_t MEDIA_ERRORS[2];
    uint64_t NUM_ERROR_INFO_LOG_ENTRIES[2];
    uint8_t  RESERVED2[320];
} MMNVMeSMARTData;
#pragma pack(pop)

_Static_assert(sizeof(MMNVMeSMARTData) == 512, "NVMe SMART data struct must be 512 bytes");

typedef struct {
    IUNKNOWN_C_GUTS;
    UInt16 version;
    UInt16 revision;
    IOReturn (*SMARTReadData)(void *interface, MMNVMeSMARTData *data);
} MMIONVMeSMARTInterface;


// MARK: - Disk, live I/O & NVMe SMART

void mm_update_disk(MMSystemMonitor *m) {
    m->snap.diskAvailable = false;
    m->snap.diskName[0] = '\0';
    m->snap.diskPurgeableAvailable = false;
    m->snap.diskPurgeableGB = 0.0;
    // Badges come from the root volume itself, never hardcoded: unknown
    // format/location stays empty/not-known and the UI omits the badge.
    m->snap.diskFormat[0] = '\0';
    m->snap.diskVolumeInternalKnown = false;
    m->snap.diskVolumeIsInternal = false;
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, CFSTR("/"), kCFURLPOSIXPathStyle, true);
    if (!url) return;

    CFTypeRef name_ref = NULL;
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeNameKey, &name_ref, NULL) && name_ref) {
        mm_copy_cfstring(name_ref, m->snap.diskName, sizeof(m->snap.diskName));
        CFRelease(name_ref);
    }
    CFTypeRef format_ref = NULL;
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeLocalizedFormatDescriptionKey,
                                        &format_ref, NULL) && format_ref) {
        mm_copy_cfstring(format_ref, m->snap.diskFormat,
                         sizeof(m->snap.diskFormat));
        CFRelease(format_ref);
    }
    CFTypeRef internal_ref = NULL;
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeIsInternalKey,
                                        &internal_ref, NULL) && internal_ref) {
        if (CFGetTypeID(internal_ref) == CFBooleanGetTypeID()) {
            m->snap.diskVolumeInternalKnown = true;
            m->snap.diskVolumeIsInternal =
                CFBooleanGetValue((CFBooleanRef)internal_ref);
        }
        CFRelease(internal_ref);
    }

    CFTypeRef total_ref = NULL, imp_ref = NULL, reg_ref = NULL;
    int64_t total_val = 0, imp_val = 0, reg_val = 0;
    bool ok_total = false, ok_imp = false, ok_reg = false;

    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeTotalCapacityKey, &total_ref, NULL) && total_ref) {
        ok_total = mm_cfnumber_to_int64(total_ref, &total_val);
        CFRelease(total_ref);
    }
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityForImportantUsageKey, &imp_ref, NULL) && imp_ref) {
        ok_imp = mm_cfnumber_to_int64(imp_ref, &imp_val);
        CFRelease(imp_ref);
    }
    if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityKey, &reg_ref, NULL) && reg_ref) {
        ok_reg = mm_cfnumber_to_int64(reg_ref, &reg_val);
        CFRelease(reg_ref);
    }
    CFRelease(url);

    bool ok_avail = ok_imp || ok_reg;
    int64_t avail_val = ok_imp ? imp_val : reg_val;
    if (!ok_total || !ok_avail || total_val <= 0 || avail_val < 0 ||
        avail_val > total_val) {
        return;
    }

    int64_t used_val = total_val - avail_val;

    m->snap.diskTotalGB = (double)total_val / 1e9;
    m->snap.diskUsedGB  = (double)used_val / 1e9;
    m->snap.diskFreeGB  = m->snap.diskTotalGB - m->snap.diskUsedGB;
    if (m->snap.diskFreeGB < 0.0) m->snap.diskFreeGB = 0.0;
    // Purgeable is only the proven difference of the two capacity
    // readings; with one reading missing (or inconsistent) it is
    // unavailable, never a guessed zero.
    m->snap.diskPurgeableAvailable = ok_imp && ok_reg && imp_val >= reg_val;
    m->snap.diskPurgeableGB = m->snap.diskPurgeableAvailable
        ? (double)(imp_val - reg_val) / 1e9 : 0.0;
    m->snap.diskPercent = mm_clamp((m->snap.diskUsedGB / m->snap.diskTotalGB) * 100.0, 0.0, 100.0);
    m->snap.diskAvailable = true;
}

static bool mm_cfbool_true(CFTypeRef ref, bool *out_known) {
    if (out_known) *out_known = false;
    if (!ref || CFGetTypeID(ref) != CFBooleanGetTypeID()) return false;
    if (out_known) *out_known = true;
    return CFBooleanGetValue((CFBooleanRef)ref);
}

void mm_update_external_volumes(MMSystemMonitor *m) {
    m->snap.externalVolumeCount = 0;
    memset(m->snap.externalVolumes, 0, sizeof(m->snap.externalVolumes));

    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    if (count <= 0) return;
    if (count > 128) count = 128;

    size_t buf_bytes = (size_t)count * sizeof(struct statfs);
    struct statfs *mounts = (struct statfs *)calloc((size_t)count, sizeof(struct statfs));
    if (!mounts) return;

    int actual = getfsstat(mounts, (int)buf_bytes, MNT_NOWAIT);
    if (actual > count) actual = count;
    for (int i = 0; i < actual && m->snap.externalVolumeCount < MM_MAX_EXTERNAL_VOLUMES; i++) {
        if ((mounts[i].f_flags & MNT_LOCAL) == 0) continue;
        const char *path = mounts[i].f_mntonname;
        if (!path || path[0] != '/') continue;
        if (strcmp(path, "/") == 0 ||
            strncmp(path, "/System/", 8) == 0 ||
            strncmp(path, "/dev", 4) == 0 ||
            strncmp(path, "/private/", 9) == 0) {
            continue;
        }
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(
            kCFAllocatorDefault, (const UInt8 *)path, (CFIndex)strlen(path), true);
        if (!url) continue;

        bool local_known = false, browsable_known = false, internal_known = false;
        CFTypeRef local_ref = NULL, browsable_ref = NULL, internal_ref = NULL;
        bool is_local = false, is_browsable = false, is_internal = true;

        if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeIsLocalKey, &local_ref, NULL) && local_ref) {
            is_local = mm_cfbool_true(local_ref, &local_known);
            CFRelease(local_ref);
        }
        if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeIsBrowsableKey, &browsable_ref, NULL) && browsable_ref) {
            is_browsable = mm_cfbool_true(browsable_ref, &browsable_known);
            CFRelease(browsable_ref);
        }
        if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeIsInternalKey, &internal_ref, NULL) && internal_ref) {
            is_internal = mm_cfbool_true(internal_ref, &internal_known);
            CFRelease(internal_ref);
        }
        if (!local_known || !is_local || !browsable_known || !is_browsable ||
            !internal_known || is_internal) {
            CFRelease(url);
            continue;
        }

        char name[sizeof(m->snap.externalVolumes[0].name)];
        name[0] = '\0';
        CFTypeRef name_ref = NULL;
        if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeNameKey, &name_ref, NULL) && name_ref) {
            mm_copy_cfstring(name_ref, name, sizeof(name));
            CFRelease(name_ref);
        }
        if (name[0] == '\0') {
            const char *slash = strrchr(path, '/');
            const char *fallback = (slash && slash[1] != '\0') ? slash + 1 : path;
            strncpy(name, fallback, sizeof(name) - 1);
            name[sizeof(name) - 1] = '\0';
        }

        CFTypeRef total_ref = NULL, imp_ref = NULL, reg_ref = NULL;
        int64_t total_val = 0, imp_val = 0, reg_val = 0;
        bool ok_total = false, ok_imp = false, ok_reg = false;
        if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeTotalCapacityKey, &total_ref, NULL) && total_ref) {
            ok_total = mm_cfnumber_to_int64(total_ref, &total_val);
            CFRelease(total_ref);
        }
        if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityForImportantUsageKey, &imp_ref, NULL) && imp_ref) {
            ok_imp = mm_cfnumber_to_int64(imp_ref, &imp_val);
            CFRelease(imp_ref);
        }
        if (CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityKey, &reg_ref, NULL) && reg_ref) {
            ok_reg = mm_cfnumber_to_int64(reg_ref, &reg_val);
            CFRelease(reg_ref);
        }
        CFRelease(url);

        bool ok_avail = ok_imp || ok_reg;
        int64_t avail_val = ok_imp ? imp_val : reg_val;
        if (!ok_total || !ok_avail || total_val <= 0 || avail_val < 0 ||
            avail_val > total_val) {
            continue;
        }

        int slot = m->snap.externalVolumeCount++;
        strncpy(m->snap.externalVolumes[slot].name, name,
                sizeof(m->snap.externalVolumes[slot].name) - 1);
        m->snap.externalVolumes[slot].name[sizeof(m->snap.externalVolumes[slot].name) - 1] = '\0';
        m->snap.externalVolumes[slot].totalGB = (double)total_val / 1e9;
        m->snap.externalVolumes[slot].availableGB = (double)avail_val / 1e9;
        m->snap.externalVolumes[slot].usedPercent = mm_clamp(
            ((double)(total_val - avail_val) / (double)total_val) * 100.0, 0.0, 100.0);
    }
    free(mounts);
}

static bool mm_is_virtual_disk_driver(io_registry_entry_t entry) {
    // Skip mounted disk images (DMG) and virtual block devices so I/O reflects
    // physical drives (internal NVMe + external USB/Thunderbolt).
    io_registry_entry_t parent = 0;
    if (IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS && parent != 0) {
        bool is_img = IOObjectConformsTo(parent, "AppleDiskImageDevice") ||
                      IOObjectConformsTo(parent, "IOHDIXHDDrive");
        IOObjectRelease(parent);
        if (is_img) return true;
    }
    CFTypeRef proto = IORegistryEntrySearchCFProperty(
        entry, kIOServicePlane, CFSTR(kIOPropertyProtocolCharacteristicsKey),
        kCFAllocatorDefault, kIORegistryIterateRecursively | kIORegistryIterateParents);
    if (proto) {
        bool is_virtual = false;
        if (CFGetTypeID(proto) == CFDictionaryGetTypeID()) {
            CFTypeRef interconnect = CFDictionaryGetValue(
                (CFDictionaryRef)proto,
                CFSTR(kIOPropertyPhysicalInterconnectTypeKey));
            is_virtual = mm_cfstring_equals(
                interconnect, CFSTR(kIOPropertyPhysicalInterconnectTypeVirtual));
        }
        CFRelease(proto);
        if (is_virtual) return true;
    }
    return false;
}

// Enumerate physical non-virtual IOBlockStorageDrivers with per-driver
// identity (registry entry ID) and both byte counters. Any physical driver
// that cannot be identified or read completely fails the whole sample:
// reporting a partial sum as "all physical drives" would be a fabrication.
// Zero counters are valid readings.
bool mm_read_disk_driver_samples(MMDiskDriverSample *samples,
                                        int *out_count, double *sample_uptime) {
    if (!samples || !out_count || !sample_uptime) return false;
    double begin = mm_uptime_seconds();
    *out_count = 0;
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, IOServiceMatching("IOBlockStorageDriver"), &iter) != KERN_SUCCESS) {
        return false;
    }
    bool ok = true;
    int count = 0;
    io_registry_entry_t entry = 0;
    while ((entry = IOIteratorNext(iter)) != 0) {
        if (ok && !mm_is_virtual_disk_driver(entry)) {
            uint64_t registry_id = 0;
            int64_t read_bytes = 0, write_bytes = 0;
            bool readable =
                IORegistryEntryGetRegistryEntryID(entry, &registry_id) ==
                    KERN_SUCCESS &&
                registry_id != 0;
            CFTypeRef stats_ref = readable
                ? IORegistryEntryCreateCFProperty(
                      entry, CFSTR(kIOBlockStorageDriverStatisticsKey),
                      kCFAllocatorDefault, 0)
                : NULL;
            if (stats_ref && CFGetTypeID(stats_ref) == CFDictionaryGetTypeID()) {
                CFDictionaryRef dict = (CFDictionaryRef)stats_ref;
                readable =
                    mm_cfnumber_to_int64(
                        CFDictionaryGetValue(
                            dict,
                            CFSTR(kIOBlockStorageDriverStatisticsBytesReadKey)),
                        &read_bytes) &&
                    read_bytes >= 0 &&
                    mm_cfnumber_to_int64(
                        CFDictionaryGetValue(
                            dict,
                            CFSTR(kIOBlockStorageDriverStatisticsBytesWrittenKey)),
                        &write_bytes) &&
                    write_bytes >= 0;
            } else {
                readable = false;
            }
            if (stats_ref) CFRelease(stats_ref);
            if (!readable || count >= MM_MAX_DISK_DRIVERS) {
                ok = false;
            } else {
                samples[count].registry_id = registry_id;
                samples[count].read_bytes = (uint64_t)read_bytes;
                samples[count].write_bytes = (uint64_t)write_bytes;
                count++;
            }
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(iter);
    if (!ok || count == 0) return false;
    *sample_uptime = mm_sample_midpoint(begin, mm_uptime_seconds());
    if (!isfinite(*sample_uptime)) return false;
    *out_count = count;
    return true;
}

void mm_update_disk_io(MMSystemMonitor *m) {
    double now_uptime = 0.0;
    MMDiskDriverSample samples[MM_MAX_DISK_DRIVERS];
    int sample_count = 0;
    MMDiskIOResult result;
    bool ok = mm_read_disk_driver_samples(samples, &sample_count, &now_uptime) &&
              mm_disk_io_state_update(&m->disk_io_state, samples,
                                      sample_count, now_uptime, &result);
    if (!ok) {
        // Enumeration/state failure: unavailable + history gap. Per-driver
        // session state is retained for recovery; rate continuity is not,
        // so the next successful sample is a fresh baseline, not an
        // average across the failure.
        mm_disk_io_state_invalidate_rate(&m->disk_io_state);
        m->snap.diskIOAvailable = false;
        m->snap.diskIORateAvailable = false;
        m->snap.diskIOUnavailableReason =
            MM_DISK_IO_REASON_ENUMERATION_FAILED;
        m->snap.diskReadBps = m->snap.diskWriteBps = 0.0;
        int c_r = m->snap.diskIOHistoryCount;
        int c_w = m->snap.diskIOHistoryCount;
        mm_history_push(m->snap.diskReadHistory, &c_r, NAN);
        mm_history_push(m->snap.diskWriteHistory, &c_w, NAN);
        m->snap.diskIOHistoryCount = c_r;
        return;
    }
    m->snap.diskIOAvailable = true;
    m->snap.diskIORateAvailable = result.rate_available;
    m->snap.diskIOUnavailableReason = result.unavailable_reason;
    m->snap.diskReadBps = result.read_bps;
    m->snap.diskWriteBps = result.write_bps;
    m->snap.diskSessionReadBytes = result.session_read_bytes;
    m->snap.diskSessionWriteBytes = result.session_write_bytes;

    int c_r = m->snap.diskIOHistoryCount;
    int c_w = m->snap.diskIOHistoryCount;
    mm_history_push(m->snap.diskReadHistory, &c_r,
                    result.rate_available ? result.read_bps : NAN);
    mm_history_push(m->snap.diskWriteHistory, &c_w,
                    result.rate_available ? result.write_bps : NAN);
    m->snap.diskIOHistoryCount = c_r;
}

// SMART is bound to the internal SSD only. Candidates from every match
// source are filtered by Protocol Characteristics location (searched
// through registry parents, with the top-level location/interconnect
// properties AppleANS3NVMeController publishes as fallback), deduplicated
// by registry entry ID, and grouped by ancestor/descendant relationship
// so the block device and its controller count as one physical drive.
// An external Thunderbolt/USB NVMe can therefore never win by enumeration
// order. If several distinct internal drives remain, only a unique
// Apple Fabric (internal Apple SSD interconnect) group is accepted;
// anything else is unavailable rather than a guess.
#define MM_MAX_SMART_CANDIDATES 16

typedef struct {
    io_service_t service;
    uint64_t     registry_id;
    int          priority; // 0 SMART-capable, 1 block device, 2 controller
    bool         is_apple_fabric;
    char         model[64];
} MMSmartCandidate;

static CFTypeRef mm_search_registry_property(io_registry_entry_t entry,
                                             CFStringRef key) {
    return IORegistryEntrySearchCFProperty(
        entry, kIOServicePlane, key, kCFAllocatorDefault,
        kIORegistryIterateRecursively | kIORegistryIterateParents);
}

static void mm_smart_candidate_metadata(io_service_t svc, bool *out_internal,
                                        bool *out_apple_fabric,
                                        char model[64]) {
    *out_internal = false;
    *out_apple_fabric = false;
    model[0] = '\0';
    bool location_found = false;
    bool interconnect_found = false;

    CFTypeRef proto = mm_search_registry_property(
        svc, CFSTR(kIOPropertyProtocolCharacteristicsKey));
    if (proto) {
        if (CFGetTypeID(proto) == CFDictionaryGetTypeID()) {
            CFDictionaryRef dict = (CFDictionaryRef)proto;
            CFTypeRef location = CFDictionaryGetValue(
                dict, CFSTR(kIOPropertyPhysicalInterconnectLocationKey));
            if (location && CFGetTypeID(location) == CFStringGetTypeID()) {
                location_found = true;
                *out_internal = mm_cfstring_equals(
                    location, CFSTR(kIOPropertyInternalKey));
            }
            CFTypeRef interconnect = CFDictionaryGetValue(
                dict, CFSTR(kIOPropertyPhysicalInterconnectTypeKey));
            if (interconnect &&
                CFGetTypeID(interconnect) == CFStringGetTypeID()) {
                interconnect_found = true;
                *out_apple_fabric =
                    mm_cfstring_equals(interconnect, CFSTR("Apple Fabric"));
            }
        }
        CFRelease(proto);
    }
    // AppleANS3NVMeController also publishes location/interconnect as
    // top-level properties. Only consult them when the protocol
    // dictionary said nothing, so a nearer External verdict stands.
    if (!location_found) {
        CFTypeRef location = mm_search_registry_property(
            svc, CFSTR(kIOPropertyPhysicalInterconnectLocationKey));
        if (location) {
            *out_internal =
                mm_cfstring_equals(location, CFSTR(kIOPropertyInternalKey));
            CFRelease(location);
        }
    }
    if (!interconnect_found) {
        CFTypeRef interconnect = mm_search_registry_property(
            svc, CFSTR(kIOPropertyPhysicalInterconnectTypeKey));
        if (interconnect) {
            *out_apple_fabric =
                mm_cfstring_equals(interconnect, CFSTR("Apple Fabric"));
            CFRelease(interconnect);
        }
    }

    CFTypeRef device = mm_search_registry_property(
        svc, CFSTR(kIOPropertyDeviceCharacteristicsKey));
    if (device) {
        if (CFGetTypeID(device) == CFDictionaryGetTypeID()) {
            mm_copy_cfstring(
                CFDictionaryGetValue((CFDictionaryRef)device,
                                     CFSTR(kIOPropertyProductNameKey)),
                model, 64);
        }
        CFRelease(device);
    }
    if (model[0] == '\0') {
        // Controller-published model (e.g. "APPLE SSD AP0512Q"). The serial
        // number property beside it is deliberately never read.
        CFTypeRef model_ref =
            mm_search_registry_property(svc, CFSTR("Model Number"));
        if (model_ref) {
            mm_copy_cfstring(model_ref, model, 64);
            CFRelease(model_ref);
        }
    }
}

static bool mm_registry_entry_has_ancestor(io_registry_entry_t entry,
                                           uint64_t ancestor_id) {
    io_registry_entry_t current = entry;
    bool release_current = false;
    bool found = false;
    for (int depth = 0; depth < 64; depth++) {
        io_registry_entry_t parent = 0;
        if (IORegistryEntryGetParentEntry(current, kIOServicePlane,
                                          &parent) != KERN_SUCCESS ||
            parent == 0) {
            break;
        }
        if (release_current) IOObjectRelease(current);
        current = parent;
        release_current = true;
        uint64_t id = 0;
        if (IORegistryEntryGetRegistryEntryID(current, &id) == KERN_SUCCESS &&
            id == ancestor_id) {
            found = true;
            break;
        }
    }
    if (release_current) IOObjectRelease(current);
    return found;
}

// Collect internal candidates from one matching source. The matching
// dictionary is consumed. False means identity/overflow trouble: the
// caller must report unavailable instead of using a partial candidate set.
static bool mm_collect_smart_candidates(CFMutableDictionaryRef matching,
                                        int priority,
                                        MMSmartCandidate *candidates,
                                        int *count) {
    if (!matching) return false;
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MM_IO_MAIN_PORT, matching, &iter) !=
        KERN_SUCCESS) {
        return false;
    }
    bool ok = true;
    io_service_t svc = 0;
    while ((svc = IOIteratorNext(iter)) != 0) {
        if (!ok) {
            IOObjectRelease(svc);
            continue;
        }
        bool is_internal = false;
        bool is_apple_fabric = false;
        char model[64];
        mm_smart_candidate_metadata(svc, &is_internal, &is_apple_fabric,
                                    model);
        if (!is_internal) {
            IOObjectRelease(svc);
            continue;
        }
        uint64_t registry_id = 0;
        if (IORegistryEntryGetRegistryEntryID(svc, &registry_id) !=
                KERN_SUCCESS ||
            registry_id == 0) {
            ok = false;
            IOObjectRelease(svc);
            continue;
        }
        MMSmartCandidate *existing = NULL;
        for (int i = 0; i < *count; i++) {
            if (candidates[i].registry_id == registry_id) {
                existing = &candidates[i];
                break;
            }
        }
        if (existing) {
            existing->is_apple_fabric =
                existing->is_apple_fabric || is_apple_fabric;
            if (existing->model[0] == '\0' && model[0] != '\0') {
                strncpy(existing->model, model, sizeof(existing->model) - 1);
            }
            IOObjectRelease(svc);
            continue;
        }
        if (*count >= MM_MAX_SMART_CANDIDATES) {
            ok = false;
            IOObjectRelease(svc);
            continue;
        }
        MMSmartCandidate *candidate = &candidates[(*count)++];
        candidate->service = svc; // ownership transferred
        candidate->registry_id = registry_id;
        candidate->priority = priority;
        candidate->is_apple_fabric = is_apple_fabric;
        strncpy(candidate->model, model, sizeof(candidate->model) - 1);
        candidate->model[sizeof(candidate->model) - 1] = '\0';
    }
    IOObjectRelease(iter);
    return ok;
}

static bool mm_read_nvme_smart_service(io_service_t svc,
                                       MMNVMeSMARTData *raw) {
    IOCFPlugInInterface **plug = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(
        svc, MM_NVME_SMART_USER_CLIENT_TYPE_ID, kIOCFPlugInInterfaceID,
        &plug, &score);
    if (kr != KERN_SUCCESS || !plug) return false;
    bool ok = false;
    MMIONVMeSMARTInterface **smart_iface = NULL;
    HRESULT hr = (*plug)->QueryInterface(
        plug, CFUUIDGetUUIDBytes(MM_NVME_SMART_INTERFACE_ID),
        (LPVOID *)&smart_iface);
    if (hr == S_OK && smart_iface) {
        memset(raw, 0, sizeof(*raw));
        IOReturn sr = (*smart_iface)->SMARTReadData(smart_iface, raw);
        ok = (sr == kIOReturnSuccess);
        if (!ok) {
            os_log_info(mm_log(), "NVMe SMARTReadData failed: 0x%x", sr);
        }
        (*smart_iface)->Release(smart_iface);
    }
    IODestroyPlugInInterface(plug);
    return ok;
}

void mm_clear_smart_snapshot(MMSystemMonitor *m) {
    m->snap.hasSmart = false;
    m->snap.smartUnavailableReason = MM_SMART_REASON_NOT_CHECKED;
    m->snap.smartStatusOK = false;
    m->snap.smartTempAvailable = false;
    m->snap.smartModel[0] = '\0';
    m->snap.smartCriticalWarning = 0;
    m->snap.smartTotalWrittenTB = 0.0;
    m->snap.smartTotalReadTB = 0.0;
    m->snap.smartTempC = 0;
    m->snap.smartPercentageUsed = 0;
    m->snap.smartWearRemainingPercent = 0;
    m->snap.smartAvailableSparePercent = 0;
    m->snap.smartAvailableSpareThresholdPercent = 0;
    m->snap.smartMediaErrors = 0;
    m->snap.smartPowerCycles = 0;
    m->snap.smartPowerOnHours = 0;
}

static bool mm_fill_smart_snapshot(MMSystemMonitor *m,
                                   const MMNVMeSMARTData *raw,
                                   const char *model) {
    bool any_counter_nonzero =
        raw->DATA_UNITS_READ[0] || raw->DATA_UNITS_READ[1] ||
        raw->DATA_UNITS_WRITTEN[0] || raw->DATA_UNITS_WRITTEN[1] ||
        raw->POWER_CYCLES[0] || raw->POWER_CYCLES[1] ||
        raw->POWER_ON_HOURS[0] || raw->POWER_ON_HOURS[1] ||
        raw->MEDIA_ERRORS[0] || raw->MEDIA_ERRORS[1];
    if (!mm_smart_log_is_valid((int)raw->AVAILABLE_SPARE,
                               (int)raw->AVAILABLE_SPARE_THRESHOLD,
                               (int)raw->PERCENTAGE_USED,
                               (int)raw->TEMPERATURE,
                               any_counter_nonzero)) {
        return false;
    }
    m->snap.hasSmart = true;
    m->snap.smartUnavailableReason = MM_SMART_REASON_NONE;
    m->snap.smartCriticalWarning = (int)raw->CRITICAL_WARNING;
    m->snap.smartPercentageUsed = (int)raw->PERCENTAGE_USED;
    m->snap.smartWearRemainingPercent =
        mm_smart_wear_remaining_percent(m->snap.smartPercentageUsed);
    m->snap.smartAvailableSparePercent = (int)raw->AVAILABLE_SPARE;
    m->snap.smartAvailableSpareThresholdPercent =
        (int)raw->AVAILABLE_SPARE_THRESHOLD;
    m->snap.smartMediaErrors =
        mm_u128_saturate_u64(raw->MEDIA_ERRORS[0], raw->MEDIA_ERRORS[1]);
    m->snap.smartStatusOK = mm_smart_status_ok(
        m->snap.smartCriticalWarning, m->snap.smartAvailableSparePercent,
        m->snap.smartAvailableSpareThresholdPercent,
        m->snap.smartPercentageUsed, m->snap.smartMediaErrors);
    if (model && model[0] != '\0') {
        strncpy(m->snap.smartModel, model, sizeof(m->snap.smartModel) - 1);
        m->snap.smartModel[sizeof(m->snap.smartModel) - 1] = '\0';
    }
    m->snap.smartTotalReadTB =
        mm_nvme_data_units_to_tb(raw->DATA_UNITS_READ[0],
                                 raw->DATA_UNITS_READ[1]);
    m->snap.smartTotalWrittenTB =
        mm_nvme_data_units_to_tb(raw->DATA_UNITS_WRITTEN[0],
                                 raw->DATA_UNITS_WRITTEN[1]);
    int temp_k = (int)raw->TEMPERATURE;
    m->snap.smartTempAvailable = mm_smart_temperature_is_valid(temp_k);
    m->snap.smartTempC = m->snap.smartTempAvailable
        ? mm_nvme_kelvin_to_celsius(temp_k) : 0;
    m->snap.smartPowerCycles =
        mm_u128_saturate_u64(raw->POWER_CYCLES[0], raw->POWER_CYCLES[1]);
    m->snap.smartPowerOnHours =
        mm_u128_saturate_u64(raw->POWER_ON_HOURS[0], raw->POWER_ON_HOURS[1]);
    return true;
}

void mm_update_disk_smart(MMSystemMonitor *m) {
    mm_clear_smart_snapshot(m);
    MMSmartCandidate candidates[MM_MAX_SMART_CANDIDATES];
    memset(candidates, 0, sizeof(candidates));
    int candidate_count = 0;
    bool ok = true;

    // Apple silicon (M1-M4) exposes "NVMe SMART Capable" on
    // IONVMeBlockStorageDevice under AppleANS3NVMeController rather than
    // generic IONVMeController. All three sources are internal-filtered;
    // source order is only a read preference within one physical drive.
    CFMutableDictionaryRef prop_match = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef matching = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (prop_match && matching) {
        CFDictionarySetValue(prop_match, CFSTR("NVMe SMART Capable"),
                             kCFBooleanTrue);
        CFDictionarySetValue(matching, CFSTR(kIOPropertyMatchKey),
                             prop_match);
        CFRelease(prop_match);
        ok = mm_collect_smart_candidates(matching, 0, candidates,
                                         &candidate_count);
    } else {
        if (prop_match) CFRelease(prop_match);
        if (matching) CFRelease(matching);
        ok = false;
    }
    if (ok) {
        ok = mm_collect_smart_candidates(
            IOServiceMatching("IONVMeBlockStorageDevice"), 1, candidates,
            &candidate_count);
    }
    if (ok) {
        ok = mm_collect_smart_candidates(
            IOServiceMatching("AppleANS3NVMeController"), 2, candidates,
            &candidate_count);
    }

    bool got_smart = false;
    int smart_reason = !ok ? MM_SMART_REASON_SEARCH_FAILED
        : candidate_count == 0 ? MM_SMART_REASON_NO_INTERNAL_SSD
        : MM_SMART_REASON_READ_FAILED;
    if (ok && candidate_count > 0) {
        // Group candidates that are the same physical drive (ancestor /
        // descendant, e.g. controller + its block device).
        int group[MM_MAX_SMART_CANDIDATES];
        for (int i = 0; i < candidate_count; i++) group[i] = i;
        for (int i = 0; i < candidate_count; i++) {
            for (int j = i + 1; j < candidate_count; j++) {
                if (group[i] == group[j]) continue;
                bool related =
                    mm_registry_entry_has_ancestor(
                        candidates[i].service, candidates[j].registry_id) ||
                    mm_registry_entry_has_ancestor(
                        candidates[j].service, candidates[i].registry_id);
                if (!related) continue;
                int from = group[j];
                int to = group[i];
                for (int k = 0; k < candidate_count; k++) {
                    if (group[k] == from) group[k] = to;
                }
            }
        }
        int group_count = 0;
        int apple_fabric_groups = 0;
        int apple_fabric_group = -1;
        for (int i = 0; i < candidate_count; i++) {
            bool first_of_group = true;
            bool group_is_apple_fabric = false;
            for (int j = 0; j < candidate_count; j++) {
                if (group[j] != group[i]) continue;
                if (j < i) first_of_group = false;
                if (candidates[j].is_apple_fabric) {
                    group_is_apple_fabric = true;
                }
            }
            if (!first_of_group) continue;
            group_count++;
            if (group_is_apple_fabric) {
                apple_fabric_groups++;
                apple_fabric_group = group[i];
            }
        }
        int selected_group = -1;
        if (group_count == 1) {
            selected_group = group[0];
        } else if (apple_fabric_groups == 1) {
            selected_group = apple_fabric_group;
        } else {
            smart_reason = MM_SMART_REASON_AMBIGUOUS_INTERNAL;
        }
        if (selected_group >= 0) {
            const char *group_model = "";
            for (int i = 0; i < candidate_count; i++) {
                if (group[i] == selected_group &&
                    candidates[i].model[0] != '\0') {
                    group_model = candidates[i].model;
                    break;
                }
            }
            // Candidates were collected in source-priority order; trying
            // each service of the same physical drive is safe, trying a
            // different drive would not be.
            for (int i = 0; i < candidate_count && !got_smart; i++) {
                if (group[i] != selected_group) continue;
                MMNVMeSMARTData raw;
                if (mm_read_nvme_smart_service(candidates[i].service,
                                               &raw)) {
                    const char *model = candidates[i].model[0] != '\0'
                        ? candidates[i].model : group_model;
                    if (mm_fill_smart_snapshot(m, &raw, model)) {
                        got_smart = true;
                    } else {
                        smart_reason = MM_SMART_REASON_INVALID_DATA;
                    }
                }
            }
        }
    }
    for (int i = 0; i < candidate_count; i++) {
        IOObjectRelease(candidates[i].service);
    }
    if (!got_smart) {
        mm_clear_smart_snapshot(m);
        m->snap.smartUnavailableReason = smart_reason;
        os_log_info(mm_log(), "NVMe SMART data unavailable");
    }
}
