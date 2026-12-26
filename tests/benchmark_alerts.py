"""Benchmark-only instrumentation and synthetic alert oracle; not app code."""
import collections
import json
import pathlib
import re
import subprocess
import time

PREFIX = "MM_ALERT_BENCH "
SCENARIOS = pathlib.Path(__file__).with_name("benchmark_alert_scenarios.swift")
MAX_TICK_GAP = 6.5  # normal timer period 2s; tolerate scheduling leeway
MAX_AUTH_AGE = 40.0  # refresh <=30s plus asynchronous callback leeway
AUTHORIZATION_TIMEOUT = 120.0  # user response time, never included in measurement

# Injected into each detached worktree, including the historical baseline.
# All output is gated by a per-run token. Only the authorization preflight
# may present the macOS consent prompt; no direct preferences writes or
# Accessibility changes. macOS records the user's explicit choice.
# mmBenchToken, mmBenchRecord, mmBenchState, mmBenchCheckAuthorization, and
# mmBenchPost are internal because AppDelegate+Actions.swift calls them from
# a separate file extension.
SWIFT_MEMBERS = r'''
    let mmBenchToken = ProcessInfo.processInfo.environment["MM_ALERT_BENCH_TOKEN"]
    private let mmBenchDelivery = ProcessInfo.processInfo.environment["MM_ALERT_BENCH_DELIVERY"] == "1"
    private let mmBenchMayRequestPermission = ProcessInfo.processInfo.environment["MM_ALERT_BENCH_REQUEST_PERMISSION"] == "1"
    private var mmBenchRequestedPermission = false
    private var mmBenchLastAuthRequest: Double = -1000
    private var mmBenchAuthInFlight = false
    private var mmBenchTestStarted = false

    func mmBenchRecord(_ kind: String, _ fields: [String: Any] = [:]) {
        guard let token = mmBenchToken else { return }
        var row = fields
        row["kind"] = kind
        row["token"] = token
        row["pid"] = ProcessInfo.processInfo.processIdentifier
        row["t"] = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        else { return }
        let line = "MM_ALERT_BENCH " + String(decoding: data, as: UTF8.self) + "\n"
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    func mmBenchState(_ kind: String) {
        guard mmBenchToken != nil else { return }
        mmBenchRecord(kind, ["enabled": alertsEnabled, "sampling": alertsSamplingFlag.value,
                             "sleeping": isSleeping, "popover_open": isPopoverOpen])
    }

    func mmBenchCheckAuthorization() {
        guard mmBenchToken != nil, !mmBenchAuthInFlight else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        guard now - mmBenchLastAuthRequest >= 30 else { return }
        mmBenchLastAuthRequest = now
        mmBenchAuthInFlight = true
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.mmBenchAuthInFlight = false
                let allowed = settings.authorizationStatus == .authorized
                self.mmBenchRecord("authorization", [
                    "authorized": allowed, "status": settings.authorizationStatus.rawValue,
                    "alert_setting": settings.alertSetting.rawValue,
                    "center_setting": settings.notificationCenterSetting.rawValue
                ])
                // Only an explicitly designated, non-measured preflight
                // process with alerts disabled may request OS consent.
                if settings.authorizationStatus == .notDetermined
                    && self.mmBenchMayRequestPermission && !self.mmBenchRequestedPermission
                    && !self.alertsEnabled && !self.alertsSamplingFlag.value && !self.mmBenchDelivery {
                    self.mmBenchRequestedPermission = true
                    self.mmBenchAuthInFlight = true
                    self.mmBenchRecord("permission_request")
                    UNUserNotificationCenter.current().requestAuthorization(
                        options: [.alert, .sound]) { [weak self] granted, error in
                            DispatchQueue.main.async { [weak self] in
                                guard let self else { return }
                                self.mmBenchRecord("permission_result", [
                                    "granted": granted, "error": error != nil
                                ])
                                self.mmBenchAuthInFlight = false
                                // Verify actual settings immediately, rather
                                // than treating the callback as proof.
                                self.mmBenchLastAuthRequest = -1000
                                self.mmBenchCheckAuthorization()
                            }
                        }
                    return
                }
                if self.mmBenchDelivery && !self.mmBenchTestStarted && allowed
                    && self.alertsEnabled && self.alertsSamplingFlag.value && !self.isSleeping {
                    self.mmBenchTestStarted = true
                    self.postAlertNotification(AlertEvent(category: .thermal, severity: 1,
                        message: "[BENCHMARK TEST] Notification delivery check only. No hardware warning."))
                }
            }
        }
    }

    func mmBenchPost(_ request: UNNotificationRequest, event: AlertEvent) {
        guard mmBenchToken != nil else {
            UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
            return
        }
        let isTest = mmBenchDelivery && event.message ==
            "[BENCHMARK TEST] Notification delivery check only. No hardware warning."
        let identifier = request.identifier
        mmBenchRecord("post", ["id": identifier, "category": event.category.rawValue,
                               "severity": event.severity, "test": isTest])
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.mmBenchRecord("add", ["id": identifier, "accepted": error == nil, "test": isTest])
                if isTest {
                    self.mmBenchPollDelivery(identifier, attempts: 5)
                }
            }
        }
    }

    private func mmBenchPollDelivery(_ identifier: String, attempts: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            UNUserNotificationCenter.current().getDeliveredNotifications { notifications in
                let delivered = notifications.contains { $0.request.identifier == identifier }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if delivered || attempts <= 1 {
                        // Only the uniquely identified test notification is removed.
                        let center = UNUserNotificationCenter.current()
                        center.removePendingNotificationRequests(withIdentifiers: [identifier])
                        center.removeDeliveredNotifications(withIdentifiers: [identifier])
                        self.mmBenchRecord("delivery", ["id": identifier, "observed": delivered])
                    } else {
                        self.mmBenchPollDelivery(identifier, attempts: attempts - 1)
                    }
                }
            }
        }
    }
'''


def instrument(sources):
    """Fail closed on an unsupported historical AppDelegate layout.

    `sources` maps filename -> text; anchors may live across
    AppDelegate.swift and its AppDelegate+*.swift extension files.
    Each anchor must occur exactly once across all files.
    """
    def replace(old, new):
        hits = [name for name, text in sources.items() if text.count(old)]
        if sum(sources[name].count(old) for name in hits) != 1:
            raise RuntimeError("Unsupported AppDelegate for alerts benchmark: " + old[:100])
        name = hits[0]
        sources[name] = sources[name].replace(old, new, 1)
    # alertsEnabled lost `private` when the alerts section moved to an
    # extension file; historical layouts still declare it private.
    decl = ("    var alertsEnabled = false"
            if any("    var alertsEnabled = false" in t for t in sources.values())
            else "    private var alertsEnabled = false")
    replace(decl, SWIFT_MEMBERS + "\n" + decl)
    replace("        reconcileAlertsAuthorization()\n", "        reconcileAlertsAuthorization()\n"
            '        mmBenchState("launch")\n        mmBenchCheckAuthorization()\n')
    # Do not persist a benchmark-only toggle or authorization reconciliation
    # to the installed app's preferences domain.
    replace("        UserDefaults.standard.set(enabled, forKey: Self.alertsEnabledKey)",
            "        if mmBenchToken == nil { UserDefaults.standard.set(enabled, forKey: Self.alertsEnabledKey) }")
    for anchor, label in (("isSleeping = true", "sleep"), ("isSleeping = false", "wake"),
                          ("isPopoverOpen = true", "popover"), ("isPopoverOpen = false", "popover")):
        statement = "        " + anchor + "\n"
        if label in ("sleep", "wake"):
            boundary = statement + ("        alertsSamplingFlag.value = false\n" if label == "sleep"
                                    else "        alertsSamplingFlag.value = alertsEnabled\n")
            if any(boundary in t for t in sources.values()):
                statement = boundary
        replace(statement, statement + '        mmBenchState("' + label + '")\n')
    # Current builds use a capture epoch and sampler timestamp; historical
    # builds use delivery time. Instrument both without changing semantics.
    current = any("capture: AlertCapture?" in t for t in sources.values())
    flag = "        alertsSamplingFlag.value = enabled" + (" && !isSleeping" if current else "") + "\n"
    replace(flag, flag + '        mmBenchState("toggle")\n')
    guard = ("        guard let capture, acceptAlertCapture(capture, regular: true) else { return }"
             if current else "        guard alertsEnabled, !isSleeping else { return }")
    anchor = guard + "\n        var sample = AlertSample("
    replace(anchor, '        mmBenchState("tick")\n        mmBenchCheckAuthorization()\n' + anchor)
    timestamp = "capture.sampledAt" if current else "ProcessInfo.processInfo.systemUptime"
    evaluation = f"            sample, now: {timestamp})\n"
    replace(evaluation + "        for event in events {",
            evaluation +
            '        mmBenchRecord("evaluated", ["events": events.count, "network_fresh": networkFresh,\n'
            '                                     "disk_fresh": diskFresh, "smart_fresh": smartFresh,\n'
            '                                     "network_available": snapshot.networkIPLookupAvailable,\n'
            '                                     "disk_available": snapshot.diskAvailable && snapshot.diskPercent.isFinite,\n'
            '                                     "smart_available": snapshot.hasSmart,\n'
            f'                                     "sampled_at": {timestamp}])\n'
            "        for event in events {")
    replace("        UNUserNotificationCenter.current().add(\n            request, withCompletionHandler: nil)",
            "        mmBenchPost(request, event: event)")
    return sources


def _find_in_tree(tree, *candidates):
    for rel in candidates:
        path = tree / rel
        if path.exists():
            return path
    return None


def install_overlay(tree):
    candidates = {
        "AppDelegate.swift": (
            "Sources/MiniMonitor/App/AppDelegate.swift",
            "AppDelegate.swift",
        ),
        "AppDelegate+Actions.swift": (
            "Sources/MiniMonitor/App/AppDelegate+Actions.swift",
            "AppDelegate+Actions.swift",
        ),
        "AppDelegate+MenuBarIcon.swift": (
            "Sources/MiniMonitor/App/AppDelegate+MenuBarIcon.swift",
        ),
        "AppDelegate+Popover.swift": (
            "Sources/MiniMonitor/App/AppDelegate+Popover.swift",
        ),
        "AppDelegate+Sampling.swift": (
            "Sources/MiniMonitor/App/AppDelegate+Sampling.swift",
        ),
    }
    paths = {}
    sources = {}
    for name, rels in candidates.items():
        path = _find_in_tree(tree, *rels)
        if path is not None:
            paths[name] = path
            sources[name] = path.read_text()
    for name, text in instrument(sources).items():
        paths[name].write_text(text)


def read_records(log, token, pid):
    records = []
    for line in log.read_text(errors="replace").splitlines(keepends=True):
        if not line.startswith(PREFIX) or not line.endswith("\n"):
            continue
        # A torn final line may be encountered during live polling; a
        # malformed complete record must never qualify a run.
        try:
            row = json.loads(line[len(PREFIX):])
        except json.JSONDecodeError as exc:
            raise RuntimeError("Malformed alert evidence in " + str(log)) from exc
        if row.get("token") == token and row.get("pid") == pid:
            records.append(row)
    return records


def state_ok(row):
    return (row.get("enabled") is True and row.get("sampling") is True
            and row.get("sleeping") is False and row.get("popover_open") is False)


def preflight_state(records, interactive):
    """Classify permission evidence from this exact, non-measured process."""
    states = [r for r in records if r["kind"] in
              ("launch", "toggle", "tick", "sleep", "wake", "popover")]
    if any(r.get("enabled") is not False or r.get("sampling") is not False for r in states):
        return "alerts-active"
    if not states:
        return "waiting"
    auth = [(i, r) for i, r in enumerate(records) if r["kind"] == "authorization"]
    if not auth:
        return "waiting"
    index, latest = auth[-1]
    if latest.get("authorized") is True:
        return "authorized"
    # Only .notDetermined (0) may show a prompt. A denial or provisional
    # authorization must not be repeatedly prompted or treated as success.
    if latest.get("status") != 0:
        return "not-authorized"
    if not interactive:
        return "needs-interactive-terminal"
    results = [(i, r) for i, r in enumerate(records) if r["kind"] == "permission_result"]
    if results:
        result_index, result = results[-1]
        if result.get("error") is not False or result.get("granted") is not True:
            return "request-failed"
        if index > result_index:
            return "not-authorized"
    return "waiting"


def wait_authorization(log, token, proc, interactive, timeout=AUTHORIZATION_TIMEOUT):
    """Wait for verified OS consent outside the resource measurement."""
    deadline = time.monotonic() + timeout
    announced = False
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError("Notification authorization app exited; see log.")
        rows = read_records(log, token, proc.pid)
        state = preflight_state(rows, interactive)
        if state == "authorized":
            return
        if state != "waiting":
            raise RuntimeError(
                f"Notification authorization preflight failed ({state}). "
                "Allow MiniMonitor notifications in macOS System Settings, "
                "then retry from a GUI Terminal. No measurements started.")
        if not announced and any(r["kind"] == "permission_request" for r in rows):
            print("  [PERMISSION] Choose Allow in the macOS notification prompt "
                  "for this temporary MiniMonitor build.", flush=True)
            announced = True
        time.sleep(.2)
    raise RuntimeError("Notification authorization timed out; no measurements started. "
                       "Retry from a GUI Terminal and respond to the macOS prompt.")


def wait_ready(log, token, proc, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError("Alerts benchmark app exited; see log.")
        rows = read_records(log, token, proc.pid)
        auth = [r for r in rows if r["kind"] == "authorization"]
        if auth and auth[-1].get("authorized") is not True:
            raise RuntimeError("MiniMonitor authorization is not available to this process. "
                               "The preflight must verify permission for the same build. "
                               "No consent requests or measurements run in this unauthorized process.")
        states = [r for r in rows if r["kind"] in ("launch", "toggle", "tick", "sleep", "wake", "popover")]
        if auth and states and state_ok(states[-1]) and any(r["kind"] == "evaluated" for r in rows):
            return
        time.sleep(.2)
    raise RuntimeError("No authorized active alert engine heartbeat; run aborted; see log.")


def verify_window(records, start, end):
    """Verify both sides of measurement using monotonic DispatchTime/monotonic().
    Exclude incomplete, disabled, sleeping, UI-open, stale or unauthorized runs.
    Count real submission attempts/acceptances, not visible banner deliveries.
    """
    records = sorted(records, key=lambda r: r["t"])
    def within(r):
        return start <= r["t"] <= end

    def at_boundary(kind):
        prior = [r for r in records if r["kind"] in kind and r["t"] <= start]
        middle = [r for r in records if r["kind"] in kind and within(r)]
        return prior[-1:] + [r for r in middle if r not in prior[-1:]]

    states = at_boundary({"launch", "toggle", "tick", "sleep", "wake", "popover"})
    ticks = at_boundary({"evaluated"})
    auth = at_boundary({"authorization"})
    # Every recorded state during the interval must stay in the requested mode.
    def coverage(rows, max_gap):
        if not rows or rows[0]["t"] > start:
            return False
        ts = [r["t"] for r in rows]
        return max([start - ts[0], end - ts[-1]] + [b-a for a,b in zip(ts, ts[1:])]) <= max_gap

    reasons = []
    if not coverage(states, MAX_TICK_GAP) or not all(state_ok(r) for r in states):
        reasons.append("alerts-disabled/sleeping/popover-open")
    if not coverage(ticks, MAX_TICK_GAP) or not any(within(r) for r in ticks):
        reasons.append("missing/stale-evaluation")
    if not coverage(auth, MAX_AUTH_AGE) or not all(r.get("authorized") is True for r in auth):
        reasons.append("missing/stale/denied-authorization")
    posts = [r for r in records if r["kind"] == "post" and within(r) and not r.get("test")]
    additions = {r["id"]: r for r in records if r["kind"] == "add" and not r.get("test")}
    accepted = sum(additions.get(r["id"], {}).get("accepted") is True for r in posts)
    rejected = sum(additions.get(r["id"], {}).get("accepted") is False for r in posts)
    return {"ui_verified": "yes" if not reasons else "no",
            "alerts_verification": ";".join(reasons) if reasons else "automatic",
            "alert_window_start_monotonic_s": start, "alert_window_end_monotonic_s": end,
            "alert_evaluations": sum(within(r) for r in ticks),
            "alert_network_fresh": sum(within(r) and r.get("network_fresh", False) for r in ticks),
            "alert_disk_fresh": sum(within(r) and r.get("disk_fresh", False) for r in ticks),
            "alert_smart_fresh": sum(within(r) and r.get("smart_fresh", False) for r in ticks),
            "alert_network_success": sum(within(r) and r.get("network_fresh", False) and r.get("network_available", False) for r in ticks),
            "alert_disk_success": sum(within(r) and r.get("disk_fresh", False) and r.get("disk_available", False) for r in ticks),
            "alert_smart_success": sum(within(r) and r.get("smart_fresh", False) and r.get("smart_available", False) for r in ticks),
            "notification_attempts": len(posts), "notification_accepted": accepted,
            "notification_rejected": rejected, "notification_unconfirmed": len(posts)-accepted-rejected,
            "authorization_status": auth[-1].get("status") if auth else None,
            "notification_alert_setting": auth[-1].get("alert_setting") if auth else None,
            "notification_center_setting": auth[-1].get("center_setting") if auth else None}


def run_scenarios(pure_logic, executable, version):
    # Historical redesign versions used Moderate/Heavy thermal-pressure
    # wording. Current and pre-redesign versions use Apple's thermal-state
    # terms. Select by the old presentation API, not the event messages.
    defines = (["-D", "MM_BENCH_THERMAL_PRESSURE"]
               if "func thermalPressureDescription(" in pure_logic.read_text() else [])
    # AlertEngine was split out of PureLogic.swift; include it when it
    # sits beside the given file (historical extractions have none).
    alert_engine = pure_logic.with_name("AlertEngine.swift")
    engine_text = alert_engine.read_text() if alert_engine.exists() else pure_logic.read_text()
    if "Startup disk is " in engine_text:
        defines.extend(["-D", "MM_BENCH_STARTUP_DISK"])
    if "is no longer Verified." in engine_text:
        defines.extend(["-D", "MM_BENCH_SMART_VERIFIED"])
    extra = [str(alert_engine)] if alert_engine.exists() else []
    subprocess.run(["swiftc", "-warnings-as-errors", *defines, str(pure_logic), *extra, str(SCENARIOS),
                    "-o", str(executable)], check=True)
    raw = subprocess.check_output([str(executable)], text=True)
    rows = []
    for line in raw.splitlines():
        r = json.loads(line)
        expect = collections.Counter(r["expected"])
        actual = collections.Counter(r["actual"])
        rows.append({"version": version, "scenario": r["scenario"], "step": r["step"],
                     "time_s": r["time_s"], "expected": json.dumps(r["expected"]),
                     "actual": json.dumps(r["actual"]), "pass": int(expect == actual),
                     "true_positive": sum((expect & actual).values()),
                     "false_positive": sum((actual - expect).values()),
                     "false_negative": sum((expect - actual).values())})
    if not rows or not any(r["true_positive"] for r in rows):
        raise RuntimeError("Synthetic alert oracle returned no usable observations.")
    return rows


def summarize_scenarios(rows):
    result = []
    for version in dict.fromkeys(r["version"] for r in rows):
        for scenario in dict.fromkeys(r["scenario"] for r in rows if r["version"] == version):
            group = [r for r in rows if r["version"] == version and r["scenario"] == scenario]
            result.append({"version": version, "scenario": scenario, "steps": len(group),
                           "passed": sum(r["pass"] for r in group),
                           **{key: sum(r[key] for r in group)
                              for key in ("true_positive", "false_positive", "false_negative")}})
    return result


def self_test():
    def rec(kind, t, **kw):
        return {"kind": kind, "t": t, **kw}
    # Authorization is a separate process, with alerts disabled. Even
    # a successful callback is not enough until actual settings agree.
    inactive = rec("launch", 0, enabled=False, sampling=False)
    unknown = [inactive, rec("authorization", 1, authorized=False, status=0)]
    request = rec("permission_request", 2)
    granted = rec("permission_result", 3, granted=True, error=False)
    verified = rec("authorization", 4, authorized=True, status=2)
    assert preflight_state([], True) == "waiting"
    assert preflight_state([inactive, verified], False) == "authorized"
    assert preflight_state(unknown, False) == "needs-interactive-terminal"
    assert preflight_state(unknown + [request], True) == "waiting"
    assert preflight_state(unknown + [request, granted], True) == "waiting"
    assert preflight_state(unknown + [request, granted, verified], True) == "authorized"
    assert preflight_state(unknown + [request, granted,
        rec("authorization", 4, authorized=False, status=0)], True) == "not-authorized"
    assert preflight_state(unknown + [request,
        rec("permission_result", 3, granted=False, error=False)], True) == "request-failed"
    assert preflight_state(unknown + [request,
        rec("permission_result", 3, granted=True, error=True)], True) == "request-failed"
    for status in (1, 3, 4):
        assert preflight_state([inactive, rec("authorization", 1,
            authorized=False, status=status)], True) == "not-authorized"
    assert preflight_state([rec("launch", 0, enabled=True, sampling=True),
                            verified], True) == "alerts-active"

    # Poll asynchronously, do not accept a callback without a fresh
    # authorization record, and bound waiting without real notifications.
    from unittest import mock
    proc = mock.Mock(pid=123)
    proc.poll.return_value = None
    with mock.patch.dict(globals(), {"read_records": mock.Mock(side_effect=[
            unknown, unknown + [request, granted],
            unknown + [request, granted, verified]])}), \
         mock.patch.object(time, "monotonic", side_effect=[0, 0, 1, 2]), \
         mock.patch.object(time, "sleep"), mock.patch("builtins.print"):
        wait_authorization(pathlib.Path("unused"), "token", proc, True, timeout=5)
    with mock.patch.dict(globals(), {"read_records": mock.Mock(return_value=unknown + [request, granted])}), \
         mock.patch.object(time, "monotonic", side_effect=[0, 0, 5]), \
         mock.patch.object(time, "sleep"), mock.patch("builtins.print"):
        try:
            wait_authorization(pathlib.Path("unused"), "token", proc, True, timeout=5)
        except RuntimeError as exc:
            assert "timed out" in str(exc)
        else:
            raise AssertionError("unverified callback must not qualify")

    state = dict(enabled=True, sampling=True, sleeping=False, popover_open=False)
    rows = [rec("authorization", 0, authorized=True, status=2),
            rec("tick", 0, **state), rec("evaluated", 0)]
    for t in range(2, 21, 2):
        rows += [rec("tick", t, **state), rec("evaluated", t)]
    rows += [rec("post", 8.5, id="real", test=False),
             rec("add", 9, id="real", accepted=True, test=False),
             rec("post", 10, id="test", test=True),
             rec("post", 12, id="missing", test=False)]
    rows.sort(key=lambda r: r["t"])
    good = verify_window(rows, 1, 20)
    assert good["ui_verified"] == "yes" and good["alert_evaluations"] == 10
    assert good["notification_attempts"] == 2 and good["notification_accepted"] == 1
    assert good["notification_unconfirmed"] == 1
    assert verify_window(rows, .1, 1.9)["ui_verified"] == "no"  # no in-window evaluation
    assert verify_window(rows + [rec("toggle", 11, **{**state, "enabled": False})], 1, 20)["ui_verified"] == "no"
    assert verify_window([r for r in rows if r["kind"] != "authorization"], 1, 20)["ui_verified"] == "no"
    assert verify_window([r for r in rows if not (r["kind"] == "evaluated" and 4 <= r["t"] <= 16)], 1, 20)["ui_verified"] == "no"
    assert verify_window(rows, 1, 60)["ui_verified"] == "no"
    assert verify_window(rows + [rec("authorization", 12, authorized=False)], 1, 20)["ui_verified"] == "no"
    assert verify_window(rows + [rec("popover", 11, **{**state, "popover_open": True})], 1, 20)["ui_verified"] == "no"
    assert verify_window(rows + [rec("sleep", 11, **{**state, "sleeping": True})], 1, 20)["ui_verified"] == "no"
    root = pathlib.Path(__file__).resolve().parent.parent
    candidates = {
        "AppDelegate.swift": ("Sources/MiniMonitor/App/AppDelegate.swift", "AppDelegate.swift"),
        "AppDelegate+Actions.swift": ("Sources/MiniMonitor/App/AppDelegate+Actions.swift", "AppDelegate+Actions.swift"),
        "AppDelegate+MenuBarIcon.swift": ("Sources/MiniMonitor/App/AppDelegate+MenuBarIcon.swift",),
        "AppDelegate+Popover.swift": ("Sources/MiniMonitor/App/AppDelegate+Popover.swift",),
        "AppDelegate+Sampling.swift": ("Sources/MiniMonitor/App/AppDelegate+Sampling.swift",),
    }
    loaded = {}
    for name, rels in candidates.items():
        path = _find_in_tree(root, *rels)
        if path is not None:
            loaded[name] = path.read_text()
    if "AppDelegate.swift" in loaded and len(loaded) > 1:
        split = instrument(dict(loaded))
        private_names = re.findall(r"\bprivate\s+(?:let|var|func)\s+(\w+)", SWIFT_MEMBERS)
        assert private_names
        for ext_name, ext_text in split.items():
            if ext_name == "AppDelegate.swift":
                continue
            for name in private_names:
                assert not re.search(rf"\b{re.escape(name)}\b", ext_text), (
                    f"private benchmark member referenced across extension file {ext_name}: {name}"
                )
        combined = "\n".join(loaded.values()).replace(
            "    var alertsEnabled = false", "    private var alertsEnabled = false", 1
        )
        single = instrument({"AppDelegate.swift": combined})
        assert "mmBenchToken" in single["AppDelegate.swift"]
    alert_engine = _find_in_tree(root, "Sources/MiniMonitor/Core/AlertEngine.swift", "AlertEngine.swift")
    if alert_engine is not None:
        engine_text = alert_engine.read_text()
        assert "Startup disk is " in engine_text, (
            "AlertEngine.swift should use 'Startup disk is ' wording"
        )
        assert "is no longer Verified." in engine_text, (
            "AlertEngine.swift should use 'Verified' SMART wording"
        )
    try:
        instrument({"AppDelegate.swift": "unrelated code"})
    except RuntimeError:
        pass
    else:
        raise AssertionError("unsupported overlay must fail closed")
