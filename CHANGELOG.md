# Changelog

## Unreleased

- Add a single **Keep Awake** toggle to the contextual menu. It requests
  idle-system-sleep prevention only while enabled, without forcing the
  display on or spawning a helper process. Defaults off at every launch.
- Simplify `Thermal & Power` detail view for Mac mini by removing the
  redundant `AC Power` row so only `System Power` (or `SoC` fallback)
  and its history chart are shown; remove the unused
  `adapterPowerLabel` Swift wrapper.
- P1 improvements (conditional thermal icon, E/P core separation, and
  memory process grouping):
  - Render the menu bar thermal icon as a monochrome template image
    when `Nominal` and tint only for `Fair` (yellow), `Serious`
    (orange), and `Critical` (red); popover keeps green for `Nominal`.
  - Separate efficiency and performance core bars on the CPU page
    using a vertical divider and subtle track tint when hardware
    `AppleARMCPU` cluster metadata (`cluster-type` + `logical-cpu-id`)
    matches the logical core count, keeping the flat grid fallback.
  - Aggregate readable user processes in `Memory Processes` by outermost
    `.app` bundle (or process name fallback) across all readable PIDs,
    showing Top 10 compact rows (`App (N)` for multi-process groups).
- Refactor only, no behavior change: split `AppDelegate.swift` into
  cohesive extension files (`AppDelegate+Sampling.swift`,
  `AppDelegate+Popover.swift`, and `AppDelegate+MenuBarIcon.swift`),
  keeping stored properties and lifecycle/sleep-wake in `AppDelegate.swift`,
  and update `build.sh`, `tests/benchmark_alerts.py`, and `REWRITE.md`.
- Ignore activating clicks targeting the popover window itself in the
  global outside-click monitor (matching `event.windowNumber` against
  the popover window number) so clicking inside an open popover does
  not dismiss it, and scope `Esc` dismissal to the popover window.
- Add a clickable `Memory Pressure ›` row on the Memory page that opens
  a `Memory Processes` sub-page showing the Top 10 user processes by
  physical footprint (`proc_pid_rusage` / `ri_phys_footprint`), sampled
  on demand only while the sub-page is open (5 s throttle, immediate
  refresh on open), with `< Back` / `Cmd+[` returning to `Memory`.
- Polish CPU, Memory, Storage, Thermal & Power, and menu bar icon:
  - Resolve truncated top-5 CPU process names (>31-char `pbi_name`) via
    `proc_pidpath` basename into `MMTopProcess.name[64]` and enforce
    single-line `…` tail truncation.
  - Display `0 bytes` for zero Memory/Swap values (matching macOS
    Activity Monitor).
  - Show Apple silicon E/P cluster counts in `Per-Core Usage` from
    `sysctl hw.perflevel*` without guessing core-bar ordering.
  - Rename `Power Adapter` / `Plugged in` to `AC Power` / `Connected`
    for Mac mini desktop terminology.
  - Compact Storage SMART to a single `SMART Status` row (`Verified`
    when healthy), revealing `Media Errors`, `Wear Remaining`, and
    `Available Spare` only when unhealthy or media errors > 0, and add
    an on-demand `External Volumes` section enumerated via non-blocking
    `getfsstat(..., MNT_NOWAIT)`.
  - Use `.semibold` weight and a deeper light-mode green for the menu
    bar thermal icon over the active highlight pill.
- Organize source files into `Sources/CMonitor/` and
  `Sources/MiniMonitor/{App,Core,UI}` with no behavior change; update
  `build.sh`, `tests/run_tests.sh`, benchmark scripts (keeping legacy
  baseline compatibility), `NOTICE`, and `REWRITE.md`.
- Add an MIT `LICENSE` (Copyright (c) 2026 mun1r) and a `NOTICE` file
  carrying the macmon CLPC protocol-facts attribution.
- Standardize user-facing copy on Apple terminology (US English
  `Canceling…`/`Canceled`, `Clipboard`, `Startup disk` / `available`,
  macOS HIG Title Case labels, `Apple silicon` capitalization, and
  `System Settings > ...` menu paths) and switch `mm_format_rate` to
  decimal 1000-based transfer rates (`B/s`, `KB/s`, `MB/s`, `GB/s`)
  with rounding-boundary promotion and aligned chart floors.
- Refactor only, no behavior change: split the monoliths per domain
  (`AppDelegate+Actions.swift`, `InteractiveControls.swift`,
  `CopyIPControl.swift`, `AlertEngine.swift`, `CounterState.c`,
  `FormatHelpers.c`, `PowerHelpers.c`) and unify the duplicated disk
  I/O and network counter state machines into one generic two-direction
  core in `CounterState.c`, preserving rate/session/baseline
  definitions, unavailable reasons, and the network warmup
  `commit=false` path exactly.
- Consistency fixes: session byte totals now use decimal (1000-based)
  units throughout, matching Apple's file-size convention and the
  decimal GB already used for storage capacity, with promotion at each
  tier's rounding boundary; a top-process CPU counter that jumps beyond
  every logical core is rejected instead of ranking first; and
  `SystemDetailView.swift` is split into `CPUDetailView.swift` and
  `MemoryDetailView.swift` with no behavioral change.
- Match the popover and right-click menu to the macOS system appearance:
  the popover now uses vibrant light/dark from `NSApp.effectiveAppearance`
  instead of resetting to its vibrant-light default, the options menu uses
  the same effective appearance explicitly, and Auto light/dark transitions
  update an open popover.
- Make status-item clicking behave like Vorssaint/system menu bar items:
  the popover is `.applicationDefined` with instant show/hide
  (`animates = false`, so no double-flicker), dismissal is owned by
  MiniMonitor (outside-click monitors that ignore the icon itself, Esc),
  a right-mouse-up opens the options menu and any other click toggles
  the popover from `isShown`, with no suppression layers swallowing
  deliberate clicks. A click that dismisses the options menu only
  closes the menu, as in Vorssaint.

- Redesign MiniMonitor around "Minimalist Menu Bar, Detailed Popover":
  - Replace the menu bar readout with an **Icon-Only Menu Bar** tinted
    dynamically by **Apple Silicon Thermal Pressure** (green Nominal,
    yellow Fair, orange Serious, red Critical), with no menu-bar style
    toggle in the right-click menu.
  - Add **per-core CPU bars**, **load average (1m/5m/15m)**, and **top CPU
    processes** (full-mode only, zero background overhead) to the System
    detail view.
  - Redesign the Thermal & Power detail view around Apple Silicon Thermal
    Pressure (`Nominal` / `Fair` / `Serious` / `Critical`) with full
    throttling explanations and total power draw.
  - Remove reverse-engineered °C temperature sensors (`MonitorThermal.c`,
    IOHID/SMC key enumeration), fan RPM, GPU utilization (`IOAccelerator`),
    and per-rail SoC power breakdown (CPU/GPU/ANE/DRAM) from both UI and C
    sampler.

- Reduce redundant sampling without lowering the 2 s CPU/GPU/memory/network
  history cadence or changing temperature/power calculations. Reuse at
  most one SystemConfiguration interface enumeration per network sample
  (including failed enumerations), and read discovered temperature keys
  before retrying discovery at launch.
- Correct alert freshness: count actual IP and capacity refresh attempts,
  distinguish skipped samples from failed reads, and preserve network
  debounce across light ticks. Background status polling stays on the
  light sensor cadence, with explicit capacity refresh despite timer
  leeway. SMART is checked every ~5 min with Alerts enabled regardless
  of popover page (internal 60 s throttle unchanged), independently of
  live disk I/O. Ignore results from replaced timers. Add regression
  coverage for refresh boundaries, skipped/failed observations and the
  SMART-only sampler path.

- Target alignment to macOS 27: switched CI runner in
  `.github/workflows/ci.yml` from `macos-26` to `xcode-27` (macOS 27 +
  Xcode 27 SDK, arm64) and aligned deployment target across `build.sh`,
  `tests/run_tests.sh`, `AppSkeleton/Info.plist`, `README.md`, and
  `REWRITE.md` from `15.0` to `27.0`.

- CI hardening & macOS sampler smoke test: added `tests/test_smoke_macos.c`
  (run automatically on macOS by `tests/run_tests.sh` under ASan/UBSan) to
  exercise `SystemMonitor.c` and all `Monitor*.c` modules across
  create → light/full/disk/warmup sample → wake → reset → destroy without
  failing on transient host/VM unavailability; added opt-in
  `MINIMONITOR_WERROR=1` to add `-Werror` to `build.sh`'s C compilation
  (C tests in `tests/run_tests.sh` already used `-Werror`) and
  `-warnings-as-errors` to both `build.sh` and `tests/run_tests.sh` Swift
  compilations (enabled in CI); pinned `.github/workflows/ci.yml` to
  `macos-26`, pinned `actions/checkout` (`v7.0.1`) by full commit SHA with
  `persist-credentials: false`, and scoped workflow permissions to
  `contents: read`.

- Modular split & macOS CI: split `DetailViews.swift` into
  `DetailShared.swift`, `SystemDetailView.swift`,
  `NetworkDetailView.swift`, `SpeedTestRunner.swift`,
  `DiskDetailView.swift`, and `PowerDetailView.swift`, and split
  `SystemMonitor.c` into `SystemMonitorInternal.h` plus per-domain
  files (`SystemMonitor.c`, `MonitorThermal.c`, `MonitorPower.c`,
  `MonitorDisk.c`, `MonitorNetwork.c`) with zero behavioral change;
  updated `build.sh` to compile `C_SOURCES` in a loop; and added a
  GitHub Actions macOS CI workflow (`.github/workflows/ci.yml`)
  running shell syntax checks, C/Swift unit tests, full app bundle
  build + `codesign --strict` verification, and clean-tree check.

- Menu-bar follow-up fixes: the Detailed power column now reads
  `SYS`/`SOC` after its source (`PWR` when unavailable) instead of
  an unlabeled `PWR`; toggling Detailed on shows `--` for Disk
  until the next regular tick samples disk I/O, instead of briefly
  rendering a stale rate from the previous snapshot (still no extra
  sample, so the CPU averaging window is untouched); Detailed
  column labels use full alpha under Increase Contrast and
  re-render live when that option changes; if the compact SF
  Symbol fails to load, the status item falls back to an `MM` text
  title instead of an empty slot; the icon-only slot is now the
  symbol's own width plus 2 pt padding per side instead of a
  fixed 26 pt, so compact spacing is tighter without shrinking
  the icon. Formatter tests now cover
  extreme (100%, 65.0W, 972.8M) and mixed-availability values.

- Menu bar redesign: compact mode is now icon-only
  (`waveform.path.ecg`, no CPU % title), and Detailed Menu
  Bar is a fixed-width (206 pt) 2-line, 4-column readout of CPU,
  GPU, RAM, Power, Network download/upload, and live Disk I/O
  read/write, replacing the earlier compact CPU % and detailed
  CPU + download/upload titles. Unavailable readings show `--`,
  never a fabricated 0; live disk I/O is sampled on background
  ticks only while Detailed is active (no NVMe SMART polling),
  and the saved `detailedMenuBar` preference carries over.
  Measured on Khan's Mac with the popover closed, Detailed on
  costs ~0.79 CPU-seconds/minute (~1.3% of one core) versus ~0.35
  (~0.6%) icon-only.

- Consistency cleanup, no behavior change beyond unavailable
  Power placeholders keeping their unit (`-- W` / `-- RPM`,
  matching the initial labels, overview, and `-- °C`): REWRITE
  now documents opt-in Alerts and no longer mentions the
  removed processes drawer, the misleading "thermal/memory
  only" light-sample comments now describe the actual rates +
  periodic-sensor sample, the background-CPU entry below moved
  from the 0.5.0 section to Unreleased (it merged after that
  release date), dead `mm_natural_cmp` and the never-read
  snapshot `coreCount` field are removed, manual
  accessibility label/value guards use the shared diff-guarded
  helpers, and the accessibility-value helper joins label/help
  as one getter-based `NSView` extension (per-class value
  caches removed; the status-item button keeps its cache
  because NSButton read-back is unproven).

- Fixed high background CPU with the popover closed (~3.3% of one
  core measured with `top`; a process sample showed 554 of 649
  sampler samples inside `SCNetworkInterfaceCopyAll()`). The
  interface-type cache held only 8 entries, so the more than 8 up
  non-physical interfaces (awdl/llw/bridge/utun/anpi/...) evicted
  each other every 2 s tick and every miss re-enumerated all
  interfaces. The cache now holds 64 entries, one enumeration
  classifies every interface into the cache at once, eviction takes
  expired/soonest-expiring entries first, and index-to-name lookups
  are revalidated on a 15 s cadence (and after wake) instead of
  every tick. TTLs are unchanged (authoritative 5 min, fallback/
  Other 15 s), so a late USB/Thunderbolt Ethernet is still detected
  within the same bound.

- Fixed the focus window shifting when hovering elements inside
  the popover. Khan confirmed tooltip-bearing popover elements
  are the trigger: Back, Activity Monitor, Quit, and Speed test
  shifted focus while they carried tooltips, overview rows with
  the same tracking area, hover highlight, and pointing-hand
  cursor but no tooltip never did, and removing the tooltips
  (hover highlight and cursor restored) stopped the shift; the
  exact AppKit pathway is unproven. All remaining popover
  tooltips are now removed too — System/Network/Disk/Power
  unavailable reasons, speed-test error/latency detail, SMART
  scope, Other SoC and Thermal definitions — with their context
  moved to accessibility help/value. The menu-bar status item
  tooltip stays, per Khan's observation that only popover
  tooltips shift focus. Mouse click, VoiceOver press,
  Tab + Space/Return, and Cmd+[ are unchanged.

- Rendering allocation cleanup, no visual change: SparklineView
  previously traversed its 60-point history twice per draw
  (plain segments for the live-edge dot, then indexed segments
  for drawing) and DualSparklineView built nested segment arrays
  with `enumerated().reduce(into:)` plus a concatenated ceiling
  input. Both now share one pure one-pass layout
  (`chartPlot` in PureLogic.swift: flat points + segment starts,
  NaN gaps preserved), the dual ceiling scans both series
  without concatenating them, and the Power chart reuses its
  mapped thermal-state colors between 5-6 s power points
  instead of remapping on every 2 s tick. Segment equivalence
  is unit-tested; `tests/benchmark_pure.swift` is an optional
  same-machine before/after micro-benchmark for the layout path
  (not part of `run_tests.sh`). Network sampling was audited
  and left unchanged: the sysctl buffer is already reused,
  interface types are cached, and `getifaddrs` runs at most
  every 15 s (4 s while an address is missing).

## 0.5.0 (build 12) — 2026-12-23

- Removed the gear button from the popover header. Its menu
  never opened on the first click after the popover opened
  (second click worked), and two fixes — deferring the menu to
  the next runloop turn, then accepting first mouse on popover
  controls — did not cure it on Khan's Mac, so the button is
  gone instead of carrying unproven workarounds. The options
  menu remains on right-click of the status item, unchanged:
  Open MiniMonitor, Detailed Menu Bar (Network), Alerts,
  Launch at Login, Open Activity Monitor, version, Quit.

- Opt-in Alerts (off by default): an **Alerts** toggle in the
  options menu (right-click the status item) requests
  notification
  permission when first turned on and posts local notifications
  for sustained thermal Serious/Critical, sustained memory-pressure
  Warning/Critical, root volume >= 90% used, internal-SSD SMART
  worsening (status OK -> not OK or media errors increasing), and
  stable Ethernet/Wi-Fi connection or IPv4 changes. The decision
  engine is pure logic in `PureLogic.swift` with consecutive-sample
  requirements, disk hysteresis (alert >= 90%, re-arm < 85%),
  per-category cooldowns with escalation bypass, silent first
  SMART/network baselines, and network debounce across sleep/wake.
  With Alerts on and the popover closed, one background tick in 15
  (~30 s) becomes a full sample to refresh network/disk inputs and
  one in 150 (~5 min) also samples SMART; with Alerts off,
  background sampling is unchanged.

## 0.4.0 (build 11) — 2026-12-22

- Small UX/UI polish follow-up: overview sparklines sit directly
  on the System group background (no card-in-card frame); Storage
  identity is saturated teal instead of slate so it no longer
  reads disabled, with amber/red still only the 75%/90%
  thresholds; Disk section titles are short (`Live activity`,
  `SMART · <model suffix>`) with full scope/model in accessibility
  and tooltip; System CPU/GPU/Memory charts show their honest
  fixed `≤100%` ceiling like the other detail charts; detail
  headline typography/spacing share one rhythm; and a gear button
  in the popover header opens the same options menu as the status
  item's right-click.

- Consistency polish from the Light-mode screenshot review: page
  changes measure the page's own content (short pages such as
  Network no longer inherit a taller page's height, while refresh
  ticks still never shrink the popover); one section-title token
  and one pill radius/alpha/padding family across badges, copy
  rows, and header/footer buttons; Speed test uses neutral chrome;
  overview numbers are integer/one-decimal and detail numbers
  one/two-decimal with spaced watts everywhere; Storage identity
  is slate so amber/red mean only the 75%/90% thresholds; chart
  span labels are one language (`2m`, Power `~5–6m` without a
  duplicated subtitle span); the System overview group reads as
  one clickable block; overview sparklines are line-only; and the
  SoC breakdown names the package remainder as Other SoC.

- Final UI & core cleanup: removed the top-processes drawer and
  `libproc` sampler for a leaner core; moved Temperatures from System
  to Power under a unified Thermal section (`med · now`, left-aligned
  averaging footnote, crisp nominal thermal label); removed the
  redundant `Hardware usage` heading; unified all detail charts with a
  matching top-right time-span header strip (`2m`, `~5–6m`) and
  clean left edges without dashed placeholders; aligned
  `Local IPv4` copy icons to the trailing edge; matched Disk Write green (`Theme.good`)
  with Network Upload; and unified `-- W` and ` °C` spacing.

- Popover no longer jitters on refresh: the applied height is
  held stable for the current page (refresh ticks may grow it
  for taller content, never shrink it back; page changes and
  speed-test row changes reset it), the status item never
  shrinks while the popover is anchored to it, scroll position
  is reset only on a real scrolling transition, the retained
  speed-test label only triggers a refit when its text changes,
  and dynamic tooltips are written only when they change.

- Aesthetics/usability polish from the PR #30 review: the Thermal
  context column is more legible in Light mode, the SoC
  double-fallback context no longer truncates, the averaging
  footnote names its scope (`Hotspot avg · P 10s · E/GPU 5s`),
  IPv4 copy rows keep one height/alignment whether or not an
  address is available (unavailable text dimmed), copy feedback
  swaps in a checkmark/warning glyph without the pill shrinking,
  and the copy pill follows Increase Contrast toggles live.

- Network IPv4 copy shows a static copy affordance (small
  `doc.on.doc` glyph and faint resting background, no hover or
  pressed state). The address is deliberately not a focusable
  control: hovering or clicking it cannot move first responder
  or window focus, and it carries no tooltip. Clicking copies
  exactly the address; VoiceOver press works through one
  accessibility button per address ("Copy Ethernet/Wi-Fi IPv4
  address"). Tab + Space/Return is no longer offered for the
  address — a keyboard-focusable address was what disturbed
  window focus on hover. Unavailable addresses are plain static
  text that cannot be copied, and "Copied" feedback shows only
  after the pasteboard write provably landed; a failed write
  shows "Copy failed" instead.

- Adapter power `PD0R` fallback verified on this Mac16,10: a
  2026-12-22 idle/load/cooldown probe found `PD0R` byte-identical to
  `PDTR` in every sample (ratio 1.000 throughout; idle median
  3.557 W, load median 12.470 W), so it aliases the same adapter
  rail. The fallback only helps if the `PDTR` key itself fails to
  read; a shared-source failure likely takes both keys down. No
  behavior change — comments and docs now record the measurement.

- Power detail Thermal temperatures are one-line rows on the exact
  SoC-breakdown grid (same label/value fonts, spacing, and right
  value column): a small dim middle column names the representative
  median and current raw peak for hotspots (`med 41° · peak 56°`),
  PMU2 for SoC/PMU, the NAND + TH source for SSD, or the proven
  fallback source / too-few-sensors reason when a reading is not
  primary. The trailing-average windows are named once in a
  `Hotspot avg · P 10s · E/GPU 5s` footnote and spelled out in each row's
  accessibility value; tooltips only define the terms.

- Honest unavailable handling across the sampler: network rates now
  use a per-interface state machine like disk I/O (first sample,
  wake, long/short gaps, interface-set changes, and counter resets
  show rate `N/A` with a chart gap and named reason while session
  totals keep accruing; partial enumeration is never shown as
  complete; address-lookup failure is distinguished from no IPv4).
  Monitor-creation failure retries with backoff behind N/A
  placeholders instead of fake zeros. Partial IOReport/CLPC no
  longer blocks a complete fallback source; missing SoC components
  show `--` individually with package-only readings preserved, and
  unknown energy units are rejected. Sensor recovery requires
  required-for-display coverage plus readable services instead of
  exact counts, so optional tiers cannot force aggressive retry
  forever and unreadable equal-count services cannot displace
  readable ones. Top processes are labeled by scope ("Your
  processes" / "All processes") and the first/post-wake CPU ranking
  shows collecting instead of unmeasured zeros. Unknown memory
  pressure/thermal state, unknown volume, and unproven purgeable
  space no longer guess "Normal", a volume name, or 0 GB. SMART logs
  are validated (invalid data is its own reason, temperature
  availability is separate from a valid 0 °C, wake forces a fresh
  read), and Power history points keep the thermal-state color from
  when each point was sampled.
- Chart/UI precision: ceiling labels are prefixed `≤` (scale ceiling,
  not peak), dual-chart placeholders key off the first finite point
  (all-gap history shows no fake zero), isolated points draw as
  dots, the Network page no longer retains a previous page's height,
  Cmd+[ works with Caps Lock/Function, focus transfers cannot steal
  Tab navigation, closing the popover after sleep cannot restore the
  pre-sleep page, process names middle-truncate, the memory chart
  shows `2m`, CPU detail uses one decimal, and `med · peak` is
  defined in tooltip/accessibility. Speed-test retained results no
  longer duplicate the interface, adopted runs keep their original
  120 s deadline, benign `error_code: 0` without a domain no longer
  fails a valid result, and the retained result is lock-protected.
- Build/tests/docs: version 0.4.0 (11) with the source commit shown
  in the right-click menu, atomic build lock, `-mcpu=apple-m4`
  hard-fail with explicit override, preserved-backup path printed
  when fallback restore cannot be proven, safe `&&`-chained install
  instructions, and Swift pure-logic unit tests
  (`PureLogic.swift` + `tests/test_pure.swift`) run by
  `tests/run_tests.sh` (required on macOS) alongside expanded C
  tests for the network state machine, IOReport completeness, SMART
  validation, and formatter rounding.

- Build no longer dirties the working tree: the `Info.plist` template
  moved to `AppSkeleton/Info.plist` and the final bundle's plist
  (which carries the `MMBuildCommit` marker) is gitignored build
  output, so checkout after a build is no longer blocked and the
  marker cannot perpetuate its own `-dirty` suffix.

- Overview Network and Power are one-line rows aligned with Storage:
  the normal Eth/Wi-Fi summary and fan RPM/thermal Normal secondary
  text moved to the detail pages (and remain in the rows'
  accessibility values), Power gained the same fixed title column so
  its value starts at the same x, and abnormal states stay visible in
  the row (network counter/rate/address/connection reasons,
  non-nominal thermal label beside the watts).
- Detailed menu bar now shows CPU % plus compact download/upload
  rates (`8% ↓542B ↑0B`, `8% ↓45.2M ↑340K`, per-second unit
  implicit; `↓-- ↑--` when the rate is unavailable) instead of
  temperature and wattage, which remain in the overview/detail
  pages. The existing `detailedMenuBar` preference carries over,
  the right-click item reads "Detailed Menu Bar (Network)", and the
  now-unused compact `Sys`/`SoC`/`Pwr` power label was removed.
- Power color now follows Apple's official `ProcessInfo.ThermalState`
  instead of wattage: nominal is neutral, fair is amber, and
  serious/critical are red for the overview/detail Power icon and the
  Power history chart; unavailable power is secondary neutral. The
  former 18/28 W UI load bands and the watt-derived severity field were
  removed, so a high watt reading alone no longer implies a thermal
  warning. Thermal-pressure text uses the same fair/serious/critical
  color mapping; on the overview it appears beside the wattage only
  when non-nominal, and always on the Power detail page.

- UX sticky chrome, state restore, unavailable reasons, and
  accessibility appearance: the popover header (Back/title/Processes)
  and footer (Activity Monitor/Quit) now live outside the scroll view
  with the same fitted height/spacing when everything fits, so only
  the page body scrolls when the popover is capped by a short
  display. Reopening within 30 s (wall clock; sleep clears it)
  restores the last detail page, while the process drawer always
  starts closed with no process sampling; a restored Disk page
  samples immediately (SMART throttle still applies). The last
  successful speed-test result is retained in memory across popover
  sessions for one hour with an age label, is never replaced by a
  later cancelled/failed run, and closing the popover still cancels
  an active test (reopening Network adopts the cancelling run
  immediately). Unavailable readings name proven reasons: disk rate
  (new baseline / drive set changed / counter reset / sample too
  soon / sample gap too long / drive scan failed), internal-SSD
  SMART (not checked yet / SSD search failed / no internal SSD found
  / multiple internal drives / SMART read failed), too few
  temperature sensors with valid/expected counts, address lookup
  failed, and Wi-Fi off vs no Ethernet/Wi-Fi; causes the snapshot
  does not distinguish (CPU/GPU/memory/swap counters, fan, volume,
  power sources) keep honest generic wording/tooltips. Increase
  Contrast strengthens secondary text, card/badge borders, chart
  gridlines, and bar tracks, and Differentiate Without Color draws
  dual-chart secondary series dashed with a live-edge marker plus a
  pattern-aware VoiceOver label (ceiling becomes dotted); both react
  live via the workspace accessibility-display notification. Pure
  timing/age/reason-label logic is unit-tested in C. The menu-bar
  item is more compact (11 pt icon hugging the title, 11.5 pt
  monospaced-digit text, thin-space metric separators, tighter
  reserved width) while keeping the Sys/SoC/Pwr source label and
  expanding instead of truncating at 100% / 100°C / ≥10 W. The
  System detail page no longer shows the E/P per-core bars or cluster
  percentage row; total CPU, CPU history, temperature cards, and the
  memory breakdown remain, and the unused per-core snapshot plumbing
  was removed.

- Atomic build, fatal sanitizers, broader pure-logic tests:
  `build.sh` now preflights tools/sources/skeleton, builds into a
  staging bundle inside the repo (same filesystem), strips, ad-hoc
  signs without the deprecated `--deep` signing flag, and verifies
  with `codesign --verify --deep --strict` before swapping the staged
  bundle into `MiniMonitor.app` (`renamex_np`/`RENAME_SWAP`, with a
  move-aside + restore fallback). A failed or interrupted build
  leaves the previous bundle untouched and says so; symlinked
  destination/skeleton paths are refused, and the Swift source list
  is explicit so a stray root-level Swift file cannot join the build.
  `tests/run_tests.sh` compiles with `-g -fno-omit-frame-pointer
  -fno-sanitize-recover=all` (plus halt-on-error sanitizer options),
  so the first ASan/UBSan finding fails the tests instead of printing
  a report with a passing exit code, and `NDEBUG` is rejected so
  `assert()` cannot silently become a no-op. Test coverage adds the
  remaining pure-logic gaps: corrupt history counts, natural-sort
  leading-zero/overflow digit runs (comparison no longer saturates
  through `strtoull`), TB formatter branch, NVMe 128-bit high-word
  conversion, unknown pressure/thermal labels, RSSI 0, formatter
  truncation/NULL safety, disk session-total saturation, and the
  uptime/link-speed/thermal-label formatters extracted from Swift
  into tested C helpers. Swift-only seams without a test harness
  (JSON type rejection, tuple conversion, `AtomicFlag`) remain
  covered by inspection, not unit tests.

- Accessibility activation and invisible process sampling: overview
  section rows and top-process rows are now single VoiceOver buttons
  with current metric labels/values that activate through
  `accessibilityPerformPress()`, and are reachable by Full Keyboard
  Access with a keyboard-only focus ring (none on mouse open/click)
  and Space/Return activation
  (key repeat does not retrigger). The Processes toggle announces
  expanded/collapsed, the menu-bar status item has a tooltip, label,
  help, and an expanded CPU/temperature/power accessibility value,
  and detail charts/bars announce labeled values with correct units
  (percent, B/s, source-labeled W, °C where shown), with N/A instead
  of stale or fabricated-zero values for empty/NaN history and
  unavailable bars. Entering any detail page closes the process
  drawer and stops process sampling before the page is shown (the
  sampler flag is also forced off and the process warmup cancelled
  in AppDelegate); returning to overview does not reopen the drawer.

- Setup retry and interface-cache expiry: transient setup failure at
  login or wake no longer disables a subsystem until relaunch.
  Sensor enumeration (all mapped IOHID families + SMC key set), the
  IOReport subscription (including AppleCLPC channels expected on
  macOS 27), SMC reopen, and fan discovery retry with bounded
  backoff (10/20/40/80/160 s, capped at 300 s) and promptly after
  wake; healthy subsystems are not churned, and partial enumeration
  never replaces a more complete cache. Repeated IOHID enumeration
  failure recreates the client, and 3 consecutive failed IOReport
  samples (or a failed first post-wake delta) recreate the
  subscription, which only primes a new baseline so SoC power stays
  `--` until a valid delta instead of spiking or going stale. SMC
  is reopened only when the fundamental `#KEY` probe also fails, fan
  failure never disables SMC temperature/power, and a fan that stops
  answering is rediscovered. Interface-type classifications now
  expire (authoritative Ethernet/Wi-Fi 5 minutes, fallback/`Other`
  15 s, invalidated on wake) instead of caching fallback `Other`
  forever, so a late-registering USB/Thunderbolt Ethernet appears
  without relaunch while Ethernet stays primary with Wi-Fi alongside.

- Speed test hardening: `networkQuality -c` stdout/stderr are now
  drained concurrently with bounded capture (1 MB / 64 KB retained,
  excess discarded) instead of an unread stderr pipe that could block
  the child. The running button reads **Cancel**, then **Cancelling…**
  (disabled) until the process has exited and been reaped, so a new
  test can never overlap a cancelling one; closing the popover,
  sleeping, or quitting cancels the test, and reopening during exit
  adopts the cancelling run instead of showing stale Running. A 120 s
  external timeout (default parallel runs normally take roughly
  15-20 s) terminates a hung child and escalates to SIGKILL after 5 s.
  Termination status/reason are checked, JSON `error_code`/
  `error_domain` failures are reported even on exit 0, and partial
  output from a failed run is never shown as a result. Cancelled,
  timed-out, launch-failed, process-failed, and invalid-output states
  are distinct and keep any previous result only as "last …". The
  result is labeled with the tested `interface_name` (Ethernet/Wi-Fi
  only on an exact connected-interface match, otherwise the raw name
  or "interface unknown"), and Mbps formatting is adaptive
  (`<0.01` / two decimals below 1 / one decimal below 10 / integer
  above) so a positive value never displays as 0.

- One shared power presentation and honest power history: menu bar
  (compact `Sys`/`SoC` label), overview, and Power detail now render
  the same source selection (SMC whole-system preferred, SoC package
  fallback, unavailable shown as such on all three instead of a stale
  or zero wattage).
  The adapter row says "Plugged in" only when a positive `PDTR`
  reading proves it, otherwise "Power unavailable". The power chart
  labels its locked source and ~5-6 minute span, pushes points only
  on actual power updates (about every 5 s popover-open / 6 s
  background instead of duplicating each value on every 2 s tick),
  gaps on locked-source failures, and relocks to the other source
  after 3 consecutive failed updates with old points cleared rather
  than relabeled; wake/reset starts a fresh single-source history.

- Disk I/O identity and internal SMART binding: live I/O and session
  totals are now explicitly all physical non-virtual drives, tracked
  per `IOBlockStorageDriver` registry entry with per-driver session
  baselines, so plugging/unplugging an external drive or a counter
  reset no longer erases or invents session bytes, and first-sample /
  wake / plug-unplug / reset / long-gap rates show `N/A` with a chart
  gap instead of a fabricated 0 B/s. NVMe SMART is filtered to the
  internal SSD by protocol location (an external NVMe can no longer win
  by enumeration order), shows the drive model, available spare +
  threshold, and media errors, renames "Health" to wear remaining
  (100 − percentage used), and reports OK only with no critical
  warning, no media errors, spare at/above threshold, and percentage
  used below 100. Root-volume format/location badges are read from the
  volume and omitted when unknown instead of hardcoded APFS/Internal,
  and reopening the Disk page no longer bypasses the 60 s SMART
  attempt throttle.

- Fix SoC power breakdown on macOS 27: the IOReport Energy Model mJ
  rails (CPU/ANE/DRAM) no longer update for unentitled readers, so the
  breakdown showed CPU 0.00 W under full load beside a live GPU rail.
  On this M4 the breakdown now reads the AppleCLPC aggregate energy
  reports (package + CPU/GPU/ANE/DRAM, IDs from macmon's CLPC discovery,
  MIT), with Energy Model as fallback; frozen or catch-up-jump samples
  are rejected as `--` instead of a confident 0.00 W. Hotspot sublabel
  now says "raw peak" so a smoothed value above it during cooldown is
  not mistaken for an inconsistency.

- Temperature sensor remap measured on this Mac mini M4 (probe of all
  1369 SMC keys + 40 IOHID temperature services, idle/gpu/disk/cpu
  phases), replacing the substring `tdie`/`gdie`/`gpu` selection and
  average-of-4: System detail now shows CPU P hotspot, CPU E hotspot,
  GPU hotspot and SoC/PMU die cards (smoothed hotspot-tier max with
  representative-median + raw-peak sublabels; SoC/PMU die is the IOHID
  `PMU tdie*` median, no longer labeled CPU) plus an SSD temperature
  row (NAND + `TH*` median). Overview/menu-bar CPU temperature is the
  hotter P/E hotspot and will read higher than the old die average;
  GPU overview now shows its hotspot temperature too. Power-gated GPU
  sentinels and constant/calibration sensors are filtered, unavailable
  readings show `--` instead of 0, SMC keys and IOHID services are
  re-enumerated periodically/on wake, and the SMC connection no longer
  depends on fan readability. Per-core key assignment remains unproven;
  cards are cluster hotspots, not per-core sensors.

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
