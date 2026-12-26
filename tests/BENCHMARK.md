# Benchmark MiniMonitor on Mac mini M4


Quit MiniMonitor and close other GPU/SMART monitoring tools, then run the standalone benchmark from the repository root
with Python 3.9+ and the macOS 27 Xcode/CLT toolchain:

```sh
git fetch origin main
python3 tests/benchmark_minimonitor_m4.py
```

Or run it directly from `tests/` with `./benchmark_minimonitor_m4.py`.
The defaults compare optimized PR #44 (`4876070`) with the current
committed `HEAD`, using disposable detached worktrees and
alternating A/B order. Use `--before 5d92e09 --after 4876070` to reproduce
the original pre-/post-optimization comparison.
Use `--before` / `--after` to select other revisions. No installation or
sudo is needed; keep the Mac awake and background load comparable. The
default is two paired 60 s closed-popover runs plus an isolated 120 s sensor
window per version (roughly 10 minutes excluding builds). The redesigned app
is icon-only; `detailed` is only accepted when both revisions support it.

```sh
python3 tests/benchmark_minimonitor_m4.py --seconds 120 --rounds 2 \
  --modes compact,open,cpu,memory,alerts --sensor-seconds 180 --load-workers 2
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
Thermal state is an OS category, not a measured temperature. The separate sensor probe does not validate thermal-state transitions.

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
CPU/GPU load (two paired rounds; allow approximately 50–60 minutes plus builds/prompts):

```sh
python3 tests/benchmark_minimonitor_m4.py --modes open,cpu,memory,alerts \
  --resource-loads mixed --load-workers 8 --gpu-load --sensor-seconds 0 \
  --seconds 90 --alerts-seconds 360 --warmup 30 --cooldown 20 --rounds 2
```

For `open`, open the overview; for `cpu`, open CPU (including per-core usage
and top processes); for `memory`, open Memory. Follow the prompt and leave
that page open until the run ends. The legacy `system` mode selects CPU on
split-page versions; older revisions prompt for their combined System page
in all three detail modes. Actual pages are recorded in `ui_page` and
`before_page`/`after_page`; different pages retain descriptive resource
medians but have no reported reduction percentage. Confirm the page after
each run. For `alerts`, run from an interactive GUI Terminal. Before each alerts
measurement (and optional delivery test), the exact temporary build starts in
a separate preflight process with Alerts and workloads disabled. If notification
permission is not yet determined, macOS presents its own consent prompt:
choose **Allow**. Each separately signed build may need consent. A denial,
timeout (120 s), or non-interactive run without prior permission stops before
measurement; re-enable notifications in System Settings if previously denied.
The script never resets or bypasses notification permissions.

The preflight app is then stopped and a fresh app starts with Alerts enabled.
Its authorization and engine heartbeat must be verified before warm-up. Keep
the popover closed. The permission wait, preflight process and its logs
(`*-authorization.log`) are separate from measured CPU/RAM and alert evidence.
Unverified A/B pairs are excluded.
A 360 s alert run is intended to cover the approximately five-minute SMART cadence. Inspect the recorded fresh network, disk and SMART attempts separately; an active alert engine alone is not evidence of sensor cadence.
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
popover observations are manual. `compact` is a closed-popover protocol, not an automatically verified UI state. Actual hardware benchmarking is manual; CI runs
the synthetic Python and Swift alert checks, typechecks the benchmark-only
AppDelegate overlay, and compiles/links the native helpers, but does not
start the GPU workload, sensor probes or UI benchmark.
