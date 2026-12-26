# MiniMonitor

Lightweight macOS menu bar system monitor built for a **Mac mini M4** (`arm64`, macOS 27). Written in Swift + AppKit with a plain C sampler core and zero external dependencies.

## Features

- **Menu Bar:** Shows an icon by default (`waveform.path.ecg`). Right-click the status item to toggle **Detailed Menu Bar** (fixed-width 2-line readout of CPU, GPU, RAM, Power, Network ↓/↑, and live Disk R/W), **Alerts**, or **Launch at Login**.
- **Compact Overview:** Single-glance popover covering CPU, GPU, Memory, Network, Storage, and Power/Thermal. Click any section to drill down; reopening within 30 seconds restores the last detail page.
- **System:** Full-width CPU, GPU, and memory charts, memory breakdown (App/Wired/Compressed/Cache/Free/Swap), and uptime.
- **Network:** Combined download/upload chart, session totals, Ethernet + Wi-Fi addresses (click an IPv4 address to copy), and a built-in speed test via macOS `networkQuality`.
- **Disk:** Root volume usage and purgeable space, live read/write I/O chart and session totals across physical drives, and internal NVMe SMART telemetry.
- **Power & Thermal:** System/SoC power readout and history chart, SoC rail breakdown (CPU/GPU/ANE/DRAM/Other), adapter power, fan RPM, thermal state, and M4 hotspot/die/SSD temperatures — all without `sudo`.
- **Opt-in Alerts:** Off by default. Local notifications for sustained thermal or memory pressure, root disk ≥ 90%, internal SSD SMART degradation, and stable Ethernet/Wi-Fi/IPv4 changes.

## Build & Install

Requires **macOS 27** and **Xcode Command Line Tools 27** (`xcode-select --install`); after a factory reset on a Mac mini M4 (which ships with macOS 15), update to macOS 27 and install CLT 27 before building.

Quit any running MiniMonitor first (the single-instance guard reactivates an already running copy), then run from the repository root:

```sh
test -f ./build.sh && ./build.sh && rm -rf /Applications/MiniMonitor.app.new && cp -R MiniMonitor.app /Applications/MiniMonitor.app.new && rm -rf /Applications/MiniMonitor.app && mv /Applications/MiniMonitor.app.new /Applications/MiniMonitor.app && touch /Applications/MiniMonitor.app && open /Applications/MiniMonitor.app
```

`build.sh` runs the C (ASan/UBSan) and Swift unit tests first, compiles with `-mcpu=apple-m4` (`MINIMONITOR_MCPU=apple-m1..apple-m4` to override), strips and ad-hoc signs the staged bundle, verifies it with `codesign --verify --deep --strict`, and swaps it atomically into `MiniMonitor.app`. Copy the app to `/Applications` before enabling **Launch at Login**.

The right-click menu displays `MiniMonitor <version> (<build>) · <commit>` so the running build is always identifiable.

## Optional M4 A/B benchmark

Quit MiniMonitor and close other GPU/SMART monitoring tools, then run the standalone benchmark from the repository root
with Python 3.9+ and the macOS 27 Xcode/CLT toolchain:

```sh
git fetch origin main
python3 tests/benchmark_minimonitor_m4.py
```

Or run it directly from `tests/` with `./benchmark_minimonitor_m4.py`.
The defaults compare pre-optimization `5d92e09` with merged PR #44
(`4876070`), using disposable detached worktrees and alternating A/B order.
Use `--before` / `--after` to select other revisions. No installation or
sudo is needed; keep the Mac awake and background load comparable. The
default is two paired 60 s resource runs per Compact/Detailed mode plus
an isolated 120 s sensor window per version (roughly 15–17 minutes excluding builds).

```sh
python3 tests/benchmark_minimonitor_m4.py --seconds 120 --rounds 2 \
  --modes compact,detailed,open,alerts --sensor-seconds 180 --load-workers 2
```

### High-load sensor and UI checks

Sensor versions now run in distinct windows, not simultaneously. Each owns
its sampler and workload, warms up, measures, then exits before cooldown
and the next version. With two sensor rounds the order is AB then BA.
There is no extra read of the GPU driver utilization counter, and SMART
results count fresh attempts only. This avoids contention within the benchmark.

For targeted GPU and SMART validation without repeating the CPU/mixed tests:

```sh
python3 tests/benchmark_minimonitor_m4.py --sensor-only \
  --sensor-phases gpu-load --sensor-rounds 2 --sensor-seconds 130 \
  --warmup 20 --cooldown 15 --gpu-load
```

This uses four isolated windows (about 11 minutes plus builds); SMART's
60-second attempt cadence is preserved. Include `idle,gpu-load` in
`--sensor-phases` for an additional idle comparison. The Metal workload
verifies actual GPU command execution, not a separate utilization sensor.

Run the four sensor phases (idle, CPU-only, native Metal GPU-only, mixed) on
a Mac mini M4. Eight CPU workers leave some scheduling headroom on the
10-core M4; actual load is recorded rather than assumed. The Metal workload
uses a bounded compute dispatch and a 16 MiB GPU buffer. No sudo, external
benchmarks, disk filling, or deliberate thermal/memory-pressure triggers.

```sh
python3 tests/benchmark_minimonitor_m4.py --sensor-only \
  --sensor-seconds 180 --warmup 30 --cooldown 20 --load-workers 8 --gpu-load
```

`--sensor-seconds` applies per version and phase. One sensor round is the
default; use `--sensor-rounds 2` for AB/BA. Four phases now take about 31
minutes plus builds with one round.

```sh
# See the precise options
python3 tests/benchmark_minimonitor_m4.py --help
```

For popover and alerts resource measurements under combined
CPU/GPU load (two paired rounds; about 35–40 minutes plus builds/prompts):

```sh
python3 tests/benchmark_minimonitor_m4.py --modes open,alerts \
  --resource-loads mixed --load-workers 8 --gpu-load --sensor-seconds 0 \
  --seconds 90 --alerts-seconds 360 --warmup 30 --cooldown 20 --rounds 2
```

Only Open mode is interactive: open Overview within the countdown and
leave it open until the run ends. Alerts mode uses **automatic in-process
verification**. Grant MiniMonitor notification permission beforehand,
quit the installed app, and keep its benchmark popover closed. The script
requires actual authorization and active alert evaluation heartbeats, logs
toggle/sleep/popover transitions, checks for stalls, and polls authorization
about every 30 seconds. Unverified pairs are excluded. A denied or missing
permission stops the run; no permission is requested or bypassed by the
script. If macOS does not authorize a temporary ad-hoc-signed bundle even
after the installed app was authorized, report the authorization log rather
than disabling system security.

Both historical revisions receive the identical benchmark-only overlay in
disposable worktrees; production sources, installed app and its Alerts
preference are left unchanged. Logging/authorization polling adds small
overhead, so compare these instrumented alert runs against each other, not
older uninstrumented results. The actual event and OS notification-request
acceptance counts are recorded automatically, not interpreted as visible
banner counts. A 360 s run includes the approximate five-minute SMART
cadence; zero normal-load alerts is a valid outcome.

### Safe notification accuracy

Run the same independent, deterministic scenarios on each revision's actual
pure Swift AlertEngine (no application launch, sensors, stresses or
notifications). Cases cover normal conditions, sustained thermal and memory
episodes, disk thresholds and hysteresis, SMART degradation, network stability
including skipped ticks, cooldown, escalation, and sleep/wake. Each expected
event's category, severity, message and sample step are checked. The historical
baseline is expected to miss the skipped-network-tick scenario.

```sh
python3 tests/benchmark_minimonitor_m4.py --alerts-check-only
```

The synthetic checks also run automatically in any Alerts benchmark. To
test resource use and optionally verify actual Notification Center delivery,
use:

```sh
python3 tests/benchmark_minimonitor_m4.py --modes alerts \
  --resource-loads idle,mixed --sensor-seconds 0 --alerts-seconds 360 \
  --rounds 2 --warmup 30 --cooldown 30 --load-workers 8 --gpu-load \
  --alerts-delivery-test
```

This opt-in flag attempts exactly one clearly labelled harmless test
notification per version outside measured intervals, checks its unique
request ID in Notification Center, and removes only that test item. If
delivery cannot be observed, the result is inconclusive (e.g. Focus or
notification settings); it never proves banner/sound presentation. Omit the
flag for a no-test-notification resource comparison. Actual sensor alerts can
still post normally. Do not overheat the Mac, allocate pressure memory, fill
the disk, alter SMART or disconnect networking to test notifications. Ctrl-C
stops only the script's owned workloads and worktrees; an interrupted
optional delivery check may leave its harmless test item visible.


Results go into a timestamped `mm-benchmark-*/` directory (gitignored):
`report.md`, `resource_comparison.csv` (CPU, RSS and physical footprint),
`sensor_comparison.csv` (isolated before/after distributions, availability,
zeros and median differences), `sensor_session_summary.csv` (per-window
statistics), `sensor_diagnostics.csv` (schedule quality and SMART attempts),
`os_reference_errors.csv` (independent CPU/memory read MAE/RMSE/P95),
`load_summary.csv` (observed CPU/GPU levels), `gpu_workload_windows.csv`
(Metal GPU-command duty), `resource_runs.csv` (UI state, verified alerts,
OS request counts and host CPU), `*-alert-evidence.csv` (per-run monotonic
state/authorization/event evidence), `alert_synthetic_steps.csv` and
`alert_synthetic_summary.csv` (expected vs actual, false positives/negatives),
optional `alert_delivery.csv`, raw samples, logs and metadata.
The before/after sensor windows are not simultaneous: median differences
are descriptive agreement checks, not pointwise MAE or absolute calibration.
Metal command time is not device utilization. Sensor probes are separate from the actual UI process; UI
popover observations are manual. Actual hardware benchmarking is manual;
CI runs the synthetic Python tests, compiles/links native helpers, and typechecks
both historical overlays and runs their safe Swift scenarios, without starting
GPU workload, sensor probes, the UI benchmark, or posting notifications.

## Notes

- **macOS 26+ Menu Bar visibility:** If MiniMonitor is running but its icon is hidden, enable it under **System Settings → Menu Bar**.
- **Units & honesty:** Memory uses GiB labeled `GB` (matching Activity Monitor); storage uses decimal `GB` (matching Finder). Unavailable readings show `--` or `N/A` instead of fabricated zeros.
- **Accessibility:** Supports VoiceOver, Full Keyboard Access, Increase Contrast, and Differentiate Without Color.

## Documentation

- [REWRITE.md](REWRITE.md) — Architecture, file layout, sensor mapping, and sampling details.
- [CHANGELOG.md](CHANGELOG.md) — Release history.
