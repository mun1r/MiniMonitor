# MiniMonitor

Lightweight macOS menu bar system monitor built for a **Mac mini M4** (`arm64`, macOS 27). Written in Swift + AppKit with a plain C sampler core and zero external dependencies.

## Features

- **Icon-Only Menu Bar:** Displays a compact icon tinted dynamically by **Apple Silicon Thermal Pressure** (green Nominal, yellow Moderate, orange Heavy, red Critical), with no menu-bar style toggle in the right-click menu. Right-click to toggle **Alerts** or enable **Launch at Login**.
- **Compact Overview:** Single-glance popover covering CPU, Memory, Network throughput, Storage, and Thermal Pressure + Total Power. Click any section to drill down; reopening within 30 seconds restores the last detail page.
- **System:** CPU usage and 2-minute chart, **per-core CPU utilization bars**, **load average (1m/5m/15m)**, **top CPU processes**, full memory breakdown (App/Wired/Compressed/Cached files/Swap + pressure badge), and uptime.
- **Thermal & Power:** Apple Silicon **Thermal Pressure** (`Nominal` → `Moderate` → `Heavy` → `Critical`) with throttling explanation, plus total power draw (System/SoC), power history chart, and adapter power — without reverse-engineered °C temperature estimates, GPU, fan RPM, or per-rail breakdowns.
- **Network:** Combined download/upload throughput chart, session totals, Ethernet + Wi-Fi addresses (click an IPv4 address to copy), and a built-in speed test via macOS `networkQuality`.
- **Disk:** Root volume usage and purgeable space, live read/write SSD I/O chart and session totals across physical drives, and internal NVMe SMART telemetry.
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
The defaults compare optimized PR #44 (`4876070`) with the current
committed `HEAD` (the redesign), using disposable detached worktrees and
alternating A/B order. Use `--before 5d92e09 --after 4876070` to reproduce
the original pre-/post-optimization comparison.
Use `--before` / `--after` to select other revisions. No installation or
sudo is needed; keep the Mac awake and background load comparable. The
default is two paired 60 s closed-popover runs plus an isolated 120 s sensor
window per version (roughly 10 minutes excluding builds). The redesigned app
is icon-only; `detailed` is only accepted when both revisions support it.

```sh
python3 tests/benchmark_minimonitor_m4.py --seconds 120 --rounds 2 \
  --modes compact,open,system,alerts --sensor-seconds 180 --load-workers 2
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
The redesign removed GPU utilization, raw temperatures, fan RPM and per-rail
power readings; these are explicitly **unsupported**, not failed samples.
Thermal Pressure is an OS category, not a measured temperature.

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

For popover and automatically verified alerts resource measurements under combined
CPU/GPU load (two paired rounds; about 40–45 minutes plus builds/prompts):

```sh
python3 tests/benchmark_minimonitor_m4.py --modes open,system,alerts \
  --resource-loads mixed --load-workers 8 --gpu-load --sensor-seconds 0 \
  --seconds 90 --alerts-seconds 360 --warmup 30 --cooldown 20 --rounds 2
```

For `open`, open Overview; for `system`, open the System detail (including
per-core CPU and top processes) within the countdown and leave that page
open until the run ends. Confirm the page after each run. For `alerts`,
authorize MiniMonitor notifications first and keep the popover closed:
benchmark-only instrumentation verifies authorization, enabled state, and
alert-engine evaluations automatically. Unverified A/B pairs are excluded.
A 360 s alert run covers the approximately five-minute SMART cadence.
No notification during ordinary load is not an alert failure. The
instrumentation logs OS submission acceptance separately from delivery;
it is present only in temporary benchmark worktrees, and its overhead is
included in alerts resource runs on both revisions.

Run safe synthetic notification-decision scenarios without any hardware
load or real notification:

```sh
python3 tests/benchmark_minimonitor_m4.py --alerts-check-only
```

Optionally add `--alerts-delivery-test` to a resource run containing
`alerts`: this posts one clearly labelled test notification per revision,
outside measured windows, and checks Notification Center. It cannot prove
that a banner or sound was shown. Never deliberately overheat the Mac,
fill its disk, or trigger memory pressure to test alerts. Ctrl-C stops the script's
workloads and removes its worktrees; workloads also have a parent/deadline
watchdog. See `--help` for options.

Results go into a timestamped `mm-benchmark-*/` directory (gitignored):
`report.md`, `resource_comparison.csv` (CPU, RSS and physical footprint),
`sensor_comparison.csv` (isolated before/after distributions, availability,
zeros and median differences), `sensor_session_summary.csv` (per-window
statistics), `sensor_diagnostics.csv` (schedule quality and SMART attempts),
`os_reference_errors.csv` (independent CPU/memory read MAE/RMSE/P95),
`load_summary.csv` (observed CPU/GPU levels), `gpu_workload_windows.csv`
(Metal GPU-command duty), `resource_runs.csv` (UI confirmations,
notifications and observed host CPU), `alert_synthetic_summary.csv`,
`alert_synthetic_steps.csv`, per-run alert evidence, optional
`alert_delivery.csv`, raw samples, build logs and metadata.
The before/after sensor windows are not simultaneous: median differences
are descriptive agreement checks, not pointwise MAE or absolute calibration.
Metal command time is not device utilization. Sensor probes are separate from the actual UI process; UI
popover observations are manual. Actual hardware benchmarking is manual; CI runs
the synthetic Python and Swift alert checks, typechecks the benchmark-only
AppDelegate overlay, and compiles/links the native helpers, but does not
start the GPU workload, sensor probes or UI benchmark.

## Notes

- **macOS 26+ Menu Bar visibility:** If MiniMonitor is running but its icon is hidden, enable it under **System Settings → Menu Bar**.
- **Units & honesty:** Memory uses GiB labeled `GB` (matching Activity Monitor); storage uses decimal `GB` (matching Finder). Unavailable readings show `--` or `N/A` instead of fabricated zeros.
- **Accessibility:** Supports VoiceOver, Full Keyboard Access, Increase Contrast, and Differentiate Without Color.

## Documentation

- [REWRITE.md](REWRITE.md) — Architecture, file layout, sensor mapping, and sampling details.
- [CHANGELOG.md](CHANGELOG.md) — Release history.
