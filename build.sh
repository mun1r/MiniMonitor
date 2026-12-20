#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

# Personal build target: Mac mini M4 (arm64, macOS 15+; the M4 mini cannot
# run anything older). No Intel/macOS 12 compatibility is kept.
APP_DIR="MiniMonitor.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
BIN_PATH="$MACOS_DIR/MiniMonitor"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$MACOS_DIR"

# -mcpu=apple-m4 needs a recent clang (LLVM 19+). Probe instead of assuming,
# and fall back to the newest Apple CPU this toolchain knows.
MCPU="apple-m1"
for cpu in apple-m4 apple-m3 apple-m2; do
    if echo 'int main(void){return 0;}' | clang -arch arm64 -mcpu="$cpu" -fsyntax-only -x c - 2>/dev/null; then
        MCPU="$cpu"
        break
    fi
done

echo "Building MiniMonitor for Mac mini M4 (arm64, macOS 15+, -mcpu=$MCPU)..."
# Pure-logic unit tests are fast and platform-independent; fail the build
# early if they regress.
bash tests/run_tests.sh
# Sampler core: plain C, the hot path.
clang -O3 -mcpu="$MCPU" -Wall -Wextra -mmacosx-version-min=15.0 \
    -c SystemMonitor.c -o "$TMP_DIR/SystemMonitor.o"
clang -O3 -mcpu="$MCPU" -Wall -Wextra -mmacosx-version-min=15.0 \
    -c CoreHelpers.c -o "$TMP_DIR/CoreHelpers.o"

# App layer: Swift. The Swift runtime ships with macOS, so there is nothing
# extra to bundle. -import-objc-header exposes the C core.
swiftc -O -whole-module-optimization \
    -target arm64-apple-macosx15.0 \
    -import-objc-header SystemMonitor.h \
    ./*.swift \
    "$TMP_DIR/SystemMonitor.o" "$TMP_DIR/CoreHelpers.o" \
    -framework AppKit \
    -framework CoreWLAN \
    -framework IOKit \
    -framework CoreFoundation \
    -framework QuartzCore \
    -framework ServiceManagement \
    -framework SystemConfiguration \
    -Xlinker -dead_strip \
    -o "$BIN_PATH"

strip -x "$BIN_PATH"
xattr -cr "$APP_DIR"
codesign --force --deep --sign - "$APP_DIR"

echo "Done: $BIN_PATH ($(du -h "$BIN_PATH" | cut -f1))"
echo "Run with: open $APP_DIR"
