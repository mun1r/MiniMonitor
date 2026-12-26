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

Quit MiniMonitor and run the standalone benchmark from the repository root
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
default is two paired 60 s runs per Compact/Detailed mode plus a 120 s
paired sensor phase (roughly 13 minutes excluding builds).

```sh
python3 tests/benchmark_minimonitor_m4.py --seconds 120 --rounds 2 \
  --modes compact,detailed,open,alerts --sensor-seconds 180 --load-workers 2
```

Open and Alerts modes are interactive; authorize notifications first for
Alerts and verify its checkmark. Use a longer measurement (e.g. `--seconds 360`)
for Alerts to include the ~5-minute SMART cadence. CPU load workers run only
during the optional sensor-load phase. See `--help` for all options.

Results go into a timestamped `mm-benchmark-*/` directory (gitignored):
`report.md`, `resource_comparison.csv` (CPU, RSS and physical footprint),
`sensor_comparison.csv` (fresh time-paired sensor differences, availability,
MAE/RMSE/P95), `os_reference_errors.csv` (OS CPU/memory cross-checks),
raw samples, build logs and metadata. Paired hardware sensor differences
test agreement, not absolute calibration. Actual benchmarking is manual;
CI runs only `--self-test` and `--check-native` (compile/link the helpers,
without executing them).

## Notes

- **macOS 26+ Menu Bar visibility:** If MiniMonitor is running but its icon is hidden, enable it under **System Settings → Menu Bar**.
- **Units & honesty:** Memory uses GiB labeled `GB` (matching Activity Monitor); storage uses decimal `GB` (matching Finder). Unavailable readings show `--` or `N/A` instead of fabricated zeros.
- **Accessibility:** Supports VoiceOver, Full Keyboard Access, Increase Contrast, and Differentiate Without Color.

## Documentation

- [REWRITE.md](REWRITE.md) — Architecture, file layout, sensor mapping, and sampling details.
- [CHANGELOG.md](CHANGELOG.md) — Release history.
