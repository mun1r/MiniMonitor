#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

# Personal build target: Mac mini M4 (arm64, macOS 27). No Intel or
# older macOS compatibility is kept.
#
# The new bundle is built, stripped, ad-hoc signed, and verified in a
# staging directory inside this repo (same filesystem as the destination).
# Only after every step succeeds is it swapped into MiniMonitor.app, so a
# failed or interrupted build leaves the previous bundle untouched.
APP_DIR="MiniMonitor.app"
# The Info.plist template lives outside the bundle: the final bundle's
# plist carries the MMBuildCommit marker, so it is gitignored build
# output, not a tracked file the swap would dirty. The icon stays
# tracked in place and is copied byte-identical, so it never dirties.
SKELETON_PLIST="AppSkeleton/Info.plist"
SKELETON_ICON="$APP_DIR/Contents/Resources/AppIcon.icns"

SWIFT_SOURCES=(
    Sources/MiniMonitor/App/AppDelegate.swift
    Sources/MiniMonitor/App/AppDelegate+Actions.swift
    Sources/MiniMonitor/App/AppDelegate+MenuBarIcon.swift
    Sources/MiniMonitor/App/AppDelegate+Popover.swift
    Sources/MiniMonitor/App/AppDelegate+Sampling.swift
    Sources/MiniMonitor/App/LoginItem.swift
    Sources/MiniMonitor/App/main.swift
    Sources/MiniMonitor/Core/AlertEngine.swift
    Sources/MiniMonitor/Core/CInterop.swift
    Sources/MiniMonitor/Core/KeepAwake.swift
    Sources/MiniMonitor/Core/PureLogic.swift
    Sources/MiniMonitor/Core/SpeedTestRunner.swift
    Sources/MiniMonitor/UI/CPUDetailView.swift
    Sources/MiniMonitor/UI/CopyIPControl.swift
    Sources/MiniMonitor/UI/Dashboard.swift
    Sources/MiniMonitor/UI/DetailShared.swift
    Sources/MiniMonitor/UI/DiskDetailView.swift
    Sources/MiniMonitor/UI/InteractiveControls.swift
    Sources/MiniMonitor/UI/MemoryDetailView.swift
    Sources/MiniMonitor/UI/MemoryProcessesDetailView.swift
    Sources/MiniMonitor/UI/NetworkDetailView.swift
    Sources/MiniMonitor/UI/PowerDetailView.swift
    Sources/MiniMonitor/UI/Theme.swift
    Sources/MiniMonitor/UI/Views.swift
)
C_SOURCES=(
    Sources/CMonitor/SystemMonitor.c
    Sources/CMonitor/MonitorPower.c
    Sources/CMonitor/MonitorDisk.c
    Sources/CMonitor/MonitorNetwork.c
    Sources/CMonitor/CoreHelpers.c
    Sources/CMonitor/CounterState.c
    Sources/CMonitor/FormatHelpers.c
    Sources/CMonitor/PowerHelpers.c
)

fail() {
    echo "error: $*" >&2
    exit 1
}

# Preflight: fail before touching anything if the toolchain, sources, or
# tracked app skeleton are missing. Symlinked destination/skeleton paths
# are refused rather than followed into destructive operations.
for tool in bash clang swiftc strip xattr codesign plutil mktemp cp mv rm mkdir du cut; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool not found: $tool"
done
for src in "${SWIFT_SOURCES[@]}" "${C_SOURCES[@]}" Sources/CMonitor/SystemMonitor.h Sources/CMonitor/SystemMonitorInternal.h tests/run_tests.sh tests/test_core.c tests/test_smoke_macos.c tests/test_pure.swift; do
    [[ -f "$src" && ! -L "$src" ]] || fail "required source missing or symlinked: $src"
done
[[ ! -L "$APP_DIR" ]] || fail "$APP_DIR is a symlink; refusing to replace through it"
[[ -d "$APP_DIR" ]] || fail "$APP_DIR skeleton missing; restore the tracked AppIcon.icns skeleton first (git checkout -- $SKELETON_ICON)"
for dir in "$APP_DIR/Contents" "$APP_DIR/Contents/Resources"; do
    [[ -d "$dir" && ! -L "$dir" ]] || fail "app skeleton directory missing or symlinked: $dir"
done
for file in "$SKELETON_PLIST" "$SKELETON_ICON"; do
    [[ -f "$file" && ! -L "$file" && -s "$file" ]] ||
        fail "app skeleton file missing, empty, or symlinked: $file"
done
plutil -lint "$SKELETON_PLIST" >/dev/null ||
    fail "app skeleton Info.plist is not a valid property list: $SKELETON_PLIST"

# This is a personal M4 build: never silently fall back to an older CPU
# target. An explicit override is allowlisted and warned about loudly.
MCPU="${MINIMONITOR_MCPU:-apple-m4}"
case "$MCPU" in
    apple-m1|apple-m2|apple-m3|apple-m4) ;;
    *) fail "MINIMONITOR_MCPU must be apple-m1..apple-m4 (got: $MCPU)" ;;
esac
if ! echo 'int main(void){return 0;}' | clang -arch arm64 -mcpu="$MCPU" -fsyntax-only -x c - 2>/dev/null; then
    fail "clang does not accept -mcpu=$MCPU; update Xcode Command Line Tools, or override explicitly: MINIMONITOR_MCPU=apple-m3 ./build.sh"
fi
if [[ "$MCPU" != "apple-m4" ]]; then
    echo "warning: building with -mcpu=$MCPU instead of apple-m4 (MINIMONITOR_MCPU override)." >&2
fi

# Treat compiler warnings as errors when MINIMONITOR_WERROR=1 (enabled in CI;
# off by default locally so a future macOS SDK deprecation warning does not
# block an urgent rebuild). Baseline flags live in these arrays so they are
# never empty under Bash 3.2 with `set -u`.
WERROR="${MINIMONITOR_WERROR:-0}"
CLANG_FLAGS=(-O3 -arch arm64 -mcpu="$MCPU" -Wall -Wextra -mmacosx-version-min=27.0 -ISources/CMonitor)
SWIFTC_FLAGS=(-O -whole-module-optimization -target arm64-apple-macosx27.0)
case "$WERROR" in
    0) ;;
    1)
        CLANG_FLAGS+=(-Werror)
        SWIFTC_FLAGS+=(-warnings-as-errors)
        ;;
    *) fail "MINIMONITOR_WERROR must be 0 or 1 (got: $WERROR)" ;;
esac

BUILD_TMP=""
STAGE_APP=""
STAGE_BIN=""
BACKUP_APP=""
SWAP_COMPLETE=0
PRESERVE_STAGING=0
LOCK_DIR=".MiniMonitor-build.lock"
LOCK_HELD=0

cleanup() {
    local status=$?
    # Fallback swap only: if the previous bundle was moved aside and the
    # new one never landed, restore it. If restore cannot be proven,
    # preserve the whole staging directory instead of deleting the only
    # copy of the previous bundle.
    if [[ -n "$BUILD_TMP" && -n "$BACKUP_APP" && -d "$BACKUP_APP" && $SWAP_COMPLETE -eq 0 ]]; then
        if [[ ! -e "$APP_DIR" && ! -L "$APP_DIR" ]]; then
            if ! mv "$BACKUP_APP" "$APP_DIR" 2>/dev/null; then
                PRESERVE_STAGING=1
            fi
        else
            PRESERVE_STAGING=1
        fi
    fi
    if [[ $PRESERVE_STAGING -eq 1 ]]; then
        echo "error: previous bundle was NOT restored; it is preserved at:" >&2
        echo "  $PWD/$BUILD_TMP/previous-MiniMonitor.app" >&2
        echo "  Restore manually after checking $APP_DIR: mv \"$PWD/$BUILD_TMP/previous-MiniMonitor.app\" \"$PWD/$APP_DIR\"" >&2
    elif [[ "$BUILD_TMP" == ./.MiniMonitor-build.* && -d "$BUILD_TMP" && ! -L "$BUILD_TMP" ]]; then
        rm -rf "$BUILD_TMP"
    fi
    if [[ $LOCK_HELD -eq 1 && -d "$LOCK_DIR" && ! -L "$LOCK_DIR" ]]; then
        rm -rf "$LOCK_DIR"
    fi
    if [[ $status -ne 0 && $PRESERVE_STAGING -eq 0 ]]; then
        if [[ $SWAP_COMPLETE -eq 1 ]]; then
            echo "error: build failed after installing the new $APP_DIR (exit $status)." >&2
        else
            echo "error: build failed (exit $status); previous $APP_DIR preserved." >&2
        fi
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Portable atomic build lock (mkdir is atomic; macOS has no util-linux
# flock). A stale lock is never stolen automatically: PID reuse makes
# that racy, and the owner file tells Khan exactly what to remove.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    echo "error: another build appears to be running (lock: $LOCK_DIR)." >&2
    cat "$LOCK_DIR/owner" 2>/dev/null >&2 || true
    echo "If no build is running, remove the stale lock: rm -rf $LOCK_DIR" >&2
    exit 1
fi
LOCK_HELD=1
printf 'pid %s started %s\n' "$$" "$(date '+%Y-%m-%d %H:%M:%S %Z')" > "$LOCK_DIR/owner"

BUILD_TMP="$(mktemp -d "./.MiniMonitor-build.XXXXXX")"
STAGE_APP="$BUILD_TMP/MiniMonitor.app"
STAGE_BIN="$STAGE_APP/Contents/MacOS/MiniMonitor"
BACKUP_APP="$BUILD_TMP/previous-MiniMonitor.app"

mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$SKELETON_PLIST" "$STAGE_APP/Contents/Info.plist"
cp "$SKELETON_ICON" "$STAGE_APP/Contents/Resources/AppIcon.icns"
plutil -lint "$STAGE_APP/Contents/Info.plist" >/dev/null
[[ "$(plutil -extract CFBundleExecutable raw -o - "$STAGE_APP/Contents/Info.plist")" == "MiniMonitor" ]] ||
    fail "Info.plist CFBundleExecutable is not MiniMonitor"

# Provenance marker in the staged plist only: short commit, plus
# -dirty for uncommitted work. The template stays clean and the final
# bundle plist is gitignored, so a build never dirties the tree (and
# the marker cannot perpetuate its own -dirty). Absence of git must
# not fail a personal build. Injected before signing.
if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    MARKER="$(git rev-parse --short HEAD 2>/dev/null || true)"
    if [[ -n "$MARKER" && -n "$(git status --porcelain 2>/dev/null)" ]]; then
        MARKER="$MARKER-dirty"
    fi
    if [[ -n "$MARKER" ]]; then
        if plutil -extract MMBuildCommit raw -o - "$STAGE_APP/Contents/Info.plist" >/dev/null 2>&1; then
            plutil -replace MMBuildCommit -string "$MARKER" "$STAGE_APP/Contents/Info.plist"
        else
            plutil -insert MMBuildCommit -string "$MARKER" "$STAGE_APP/Contents/Info.plist"
        fi
    fi
fi

echo "Building MiniMonitor for Mac mini M4 (arm64, macOS 27, -mcpu=$MCPU)..."
# Pure-logic unit tests are fast and platform-independent; fail the build
# early if they regress.
bash tests/run_tests.sh
# Sampler core: plain C, the hot path.
C_OBJS=()
for c_src in "${C_SOURCES[@]}"; do
    obj="$BUILD_TMP/$(basename "${c_src%.c}").o"
    clang "${CLANG_FLAGS[@]}" -c "$c_src" -o "$obj"
    C_OBJS+=("$obj")
done

# App layer: Swift. The Swift runtime ships with macOS, so there is nothing
# extra to bundle. -import-objc-header exposes the C core. The source list
# is explicit so a stray root-level Swift file cannot join the build.
swiftc "${SWIFTC_FLAGS[@]}" \
    -import-objc-header Sources/CMonitor/SystemMonitor.h \
    "${SWIFT_SOURCES[@]}" \
    "${C_OBJS[@]}" \
    -framework AppKit \
    -framework CoreWLAN \
    -framework IOKit \
    -framework CoreFoundation \
    -framework QuartzCore \
    -framework ServiceManagement \
    -framework SystemConfiguration \
    -Xlinker -dead_strip \
    -o "$STAGE_BIN"

[[ -x "$STAGE_BIN" ]] || fail "staged executable missing or not executable: $STAGE_BIN"
strip -x "$STAGE_BIN"
xattr -cr "$STAGE_APP"
# Ad-hoc signing for this personal app. --deep is deprecated for signing
# since macOS 13 and there is no nested code to sign; it remains correct
# for recursive verification below.
codesign --force --sign - "$STAGE_APP"
codesign --verify --deep --strict --verbose=2 "$STAGE_APP"

# Swap the verified staging bundle into place. renamex_np(RENAME_SWAP)
# exchanges the two directory names in one operation on filesystems that
# support it (APFS does); the old bundle lands in staging and is removed
# by cleanup. If the filesystem refuses, fall back to move-aside +
# move-in with restore-on-failure in cleanup above.
cat > "$BUILD_TMP/swap.c" <<'EOF'
#include <stdio.h>
#include <sys/stdio.h>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    if (renamex_np(argv[1], argv[2], RENAME_SWAP) != 0) {
        perror("renamex_np");
        return 1;
    }
    return 0;
}
EOF
clang -O2 -arch arm64 -mmacosx-version-min=27.0 \
    "$BUILD_TMP/swap.c" -o "$BUILD_TMP/swap"

STAGE_SIZE="$(du -h "$STAGE_BIN" | cut -f1 || true)"
if "$BUILD_TMP/swap" "$STAGE_APP" "$APP_DIR"; then
    SWAP_COMPLETE=1
else
    echo "warning: atomic rename swap unavailable; using move-aside fallback." >&2
    mv "$APP_DIR" "$BACKUP_APP"
    if mv "$STAGE_APP" "$APP_DIR"; then
        SWAP_COMPLETE=1
    else
        fail "could not install staged bundle; restoring previous $APP_DIR"
    fi
fi

echo "Done: $APP_DIR/Contents/MacOS/MiniMonitor (${STAGE_SIZE:-size unknown})"
echo "Run with: open $APP_DIR"
