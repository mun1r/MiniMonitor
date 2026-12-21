# Changelog

## Unreleased

- Cleanup (no behavior change, except the Disk detail usage bar now uses
  the same normal-state color as the overview, `Theme.storage`):
  removed unused snapshot fields and Swift helpers, marked sampled-but-
  unshown per-interface/Wi-Fi fields as reserved, extracted the shared
  async sample-and-refresh and layout helpers, unified the disk usage
  color thresholds, added MARK sections to `SystemMonitor.c`, synced
  README/REWRITE with v0.3.0, and added `.editorconfig`.

## 0.3.0

- Clickable summary sections with 4 dedicated detail pages (`‹ Back` navigation):
  - **System:** Separate CPU & GPU temperature cards, full-width CPU/GPU/Memory
    charts, pressure badge, detailed memory breakdown, and system uptime.
  - **Network:** Combined Download/Upload dual-line chart, session totals,
    Ethernet + Wi-Fi IPv4 list, and built-in macOS `networkQuality` speed test.
  - **Disk:** Volume usage + purgeable space, on-demand live Read/Write I/O
    dual-line chart + session totals (`IOBlockStorageDriver`), and NVMe SMART
    health/TBW/temperature/cycles/hours (`IONVMeSMARTInterface`).
  - **Power:** Full-width System power history chart (`AppleSMC` `PSTR`),
    SoC breakdown (`CPU/GPU/ANE/DRAM`), Adapter power (`PDTR`), fan & thermal.
- Fixed dynamic tooltips using `NSViewToolTipOwner` so 2s refreshes never reset
  macOS hover timers.
- Interface table revalidates reused `ifm_index` entries and evicts stale
  transient interfaces instead of locking out physical ones.
- Network/process baselines advance only after a successful sample, so a
  failed tick no longer inflates the next rate.
- Threading contract documented in `SystemMonitor.h`.
- Availability transitions (temperature, fan, GPU, power) logged once per
  change under the `com.local.MiniMonitor` subsystem; dlopen failures now
  include `dlerror()`.
- `mm_clamp`/formatters are NaN/Inf-safe; unknown energy units no longer
  guess a microjoule scale.
- Unit tests cover edge cases and run with ASan/UBSan from `build.sh`;
  Swift sources are globbed instead of listed by hand.
- Process rows expose a button accessibility role; single-instance guard
  falls back to a running-instance check when the lock file cannot open.
- Added README and this changelog.
- Header/footer buttons (`Processes`, `Activity Monitor`, `Quit`) have resting
  pill affordance, hover highlight, and pointing-hand cursor.
- Tightened menu bar fixed width and centered status item alignment.
- Optimized popover height for 1366×768 displays (690 pt cap), balanced
  3-column Ethernet/Wi-Fi layout, equal-weight Network ↓/↑ rates, WCAG
  secondary text contrast (`Theme.secondaryText`), and `2m` sparkline badge.
- Tailored strictly for Mac mini M4: removed all battery code/fields,
  hardcoded 6 E + 4 P core bars with cluster labels, added SoC power color
  thresholds + left-side power tooltip, dropped legacy SF Symbol fallbacks.
- Kept 2-minute sparkline histories continuously populated on a uniform 2s
  background cadence (no reset on popover open).

## 0.2.2

- Fix inconsistent vertical scroller (overlay style, ceil fittingSize,
  toggle only on overflow).

## 0.2.1

- flock single-instance guard, multi-fan SMC, network delta ordering,
  clickable process rows, documentation sync.

## 0.2.0

- UserDefaults, per-interface traffic, SMC fan RPM, 60-point history,
  single-instance guard, accessibility, unit tests.

## 0.1.6

- macOS squircle AppIcon.

## 0.1.5

- Fix header clipping on process drawer; remove Wi-Fi graph.

## 0.1.4

- Initial release (Swift + AppKit UI, C sampler core).
