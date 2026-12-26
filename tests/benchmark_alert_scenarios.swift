import Foundation

// Synthetic snapshots only. No sampler, notification center, allocation of
// pressure memory, disk writes, hardware changes, or network operations.
@main
struct AlertScenarios {
    static func main() throws {
        var engine = AlertEngine()
        var time = 0.0
        var name = ""
        var step = 0
        func scenario(_ s: String) {
            engine = AlertEngine()
            time = 0
            name = s
            step = 0
        }
        func sample(thermal: Int = 0, memory: Int = 1,
                    disk: Double? = nil, smart: AlertSmartState? = nil,
                    network: AlertNetworkState? = nil) -> AlertSample {
            AlertSample(thermalRawValue: thermal, memoryPressureRawValue: memory,
                        memoryPercent: 91, diskUsedPercent: disk, diskFreeGB: nil,
                        smart: smart, network: network)
        }
        func check(_ s: AlertSample, _ expected: [String] = [], advance: Double = 2) throws {
            time += advance
            step += 1
            let actual = engine.evaluate(s, now: time).map {
                "\($0.category.rawValue)|\($0.severity)|\($0.message)"
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "scenario": name, "step": step, "time_s": time,
                "expected": expected, "actual": actual
            ], options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        }
        let normal = sample()
        // Independent expected values: do not derive counts or thresholds
        // from AlertEngine constants; this is a behavioral regression oracle.
        #if MM_BENCH_THERMAL_PRESSURE
        let thermalWarning = "thermal|1|Thermal pressure is Heavy. The Mac is running hot."
        let thermalCritical = "thermal|2|Thermal pressure is Critical. The Mac is running hot."
        #else
        let thermalWarning = "thermal|1|Thermal state is Serious. The Mac is running hot."
        let thermalCritical = "thermal|2|Thermal state is Critical. The Mac is running hot."
        #endif
        let memWarning = "memoryPressure|1|Memory pressure is Warning and staying there. Memory is 91% used."
        #if MM_BENCH_STARTUP_DISK
        let diskWarning = "diskFull|1|Startup disk is 90% full."
        let diskCritical = "diskFull|2|Startup disk is 97% full."
        #else
        let diskWarning = "diskFull|1|Root volume is 90% full."
        let diskCritical = "diskFull|2|Root volume is 97% full."
        #endif
        #if MM_BENCH_SMART_VERIFIED
        let smartBad = "smart|2|Internal SSD SMART status is no longer Verified."
        #else
        let smartBad = "smart|2|Internal SSD SMART status is no longer OK."
        #endif
        let smartError = "smart|2|Internal SSD media errors increased to 2."
        let netChange = "network|1|Network changed: Ethernet IPv4 is now 192.0.2.2."
        let net1 = AlertNetworkState(ethConnected: true, ethIPv4: "192.0.2.1",
                                     wifiConnected: false, wifiIPv4: "")
        let net2 = AlertNetworkState(ethConnected: true, ethIPv4: "192.0.2.2",
                                     wifiConnected: false, wifiIPv4: "")
        let healthy = AlertSmartState(statusOK: true, mediaErrors: 0)
        let unhealthy = AlertSmartState(statusOK: false, mediaErrors: 0)
        let errors = AlertSmartState(statusOK: false, mediaErrors: 2)

        scenario("normal_no_spam")
        for _ in 0..<20 { try check(sample(disk: 30, smart: healthy, network: net1)) }

        scenario("thermal_debounce_escalation_cooldown")
        try check(sample(thermal: 2))
        try check(sample(thermal: 2))
        try check(normal)
        try check(sample(thermal: 2))
        try check(sample(thermal: 2))
        try check(sample(thermal: 2), [thermalWarning])
        try check(sample(thermal: 2))
        try check(sample(thermal: 3))
        try check(sample(thermal: 3))
        try check(sample(thermal: 3), [thermalCritical])
        try check(normal)
        for _ in 0..<3 { try check(sample(thermal: 2)) }
        try check(normal, advance: 1801)
        try check(sample(thermal: 2))
        try check(sample(thermal: 2))
        try check(sample(thermal: 2), [thermalWarning])

        scenario("memory_sustained_and_unknown")
        for _ in 0..<14 { try check(sample(memory: 2)) }
        try check(sample(memory: 0))
        for _ in 0..<14 { try check(sample(memory: 2)) }
        try check(sample(memory: 2), [memWarning])
        try check(sample(memory: 2))

        scenario("disk_threshold_hysteresis")
        try check(sample(disk: 89))
        try check(sample(disk: 90))
        try check(normal) // skipped capacity read
        try check(sample(disk: 90))
        try check(sample(disk: 90), [diskWarning])
        try check(sample(disk: 86))
        try check(sample(disk: 97))
        try check(sample(disk: 97))
        try check(sample(disk: 97), [diskCritical])
        try check(sample(disk: 85))
        try check(sample(disk: 97))
        try check(sample(disk: 97))
        try check(sample(disk: 97))
        try check(sample(disk: 84), advance: 43201)
        try check(sample(disk: 90))
        try check(sample(disk: 90))
        try check(sample(disk: 90), [diskWarning])

        scenario("smart_silent_baseline_degradation")
        try check(sample(smart: healthy))
        try check(normal)
        try check(sample(smart: unhealthy), [smartBad])
        try check(sample(smart: unhealthy))
        try check(sample(smart: errors)) // cooldown
        try check(sample(smart: errors), advance: 86401) // no replay
        try check(sample(smart: healthy))
        try check(sample(smart: errors), [smartError])

        scenario("smart_bad_at_start_is_baseline")
        try check(sample(smart: unhealthy))
        try check(sample(smart: unhealthy))

        scenario("network_flap_and_stable")
        try check(sample(network: net1))
        try check(sample(network: net2))
        try check(sample(network: net1))
        try check(sample(network: net2))
        try check(sample(network: net2))
        try check(sample(network: net2), [netChange])
        try check(sample(network: net2))
        for _ in 0..<3 { try check(sample(network: net1)) } // cooldown
        try check(sample(network: net1), advance: 601) // no replay

        scenario("network_skipped_ticks")
        try check(sample(network: net1))
        try check(sample(network: net2))
        try check(normal, advance: 28)
        try check(sample(network: net2))
        try check(normal, advance: 28)
        try check(sample(network: net2), [netChange])

        scenario("sleep_wake_resets_debounce")
        try check(sample(thermal: 2))
        try check(sample(thermal: 2))
        engine.noteSleepWakeBoundary()
        try check(sample(thermal: 2))
        try check(sample(thermal: 2))
        try check(sample(thermal: 2), [thermalWarning])
    }
}
