#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

for tool in cc mktemp rm mkdir; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "error: required tool not found: $tool" >&2
        exit 1
    }
done
for src in \
    Sources/CMonitor/CoreHelpers.c \
    Sources/CMonitor/CounterState.c \
    Sources/CMonitor/FormatHelpers.c \
    Sources/CMonitor/PowerHelpers.c \
    Sources/CMonitor/SystemMonitor.h \
    Sources/MiniMonitor/Core/PureLogic.swift \
    Sources/MiniMonitor/Core/AlertEngine.swift \
    Sources/MiniMonitor/Core/KeepAwake.swift \
    tests/test_core.c tests/test_pure.swift; do
    [[ -f "$src" ]] || {
        echo "error: required test source missing: $src" >&2
        exit 1
    }
done

WERROR="${MINIMONITOR_WERROR:-0}"
case "$WERROR" in
    0|1) ;;
    *)
        echo "error: MINIMONITOR_WERROR must be 0 or 1 (got: $WERROR)" >&2
        exit 1
        ;;
esac

if [[ "$(uname -s)" == "Darwin" ]]; then
    for src in \
        Sources/CMonitor/SystemMonitorInternal.h \
        Sources/CMonitor/SystemMonitor.c \
        Sources/CMonitor/MonitorPower.c \
        Sources/CMonitor/MonitorDisk.c \
        Sources/CMonitor/MonitorNetwork.c \
        tests/test_smoke_macos.c; do
        [[ -f "$src" ]] || {
            echo "error: required macOS smoke test source missing: $src" >&2
            exit 1
        }
    done
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/minimonitor-tests.XXXXXX")"
cleanup() {
    local status=$?
    if [[ "$TMP_DIR" == */minimonitor-tests.* && -d "$TMP_DIR" && ! -L "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# -fno-sanitize-recover=all makes the first ASan/UBSan finding fatal
# instead of letting UBSan print a report and exit 0. -UNDEBUG plus the
# #error guard in test_core.c keep assert() from becoming a silent no-op.
cc -O2 -g -fno-omit-frame-pointer -Wall -Wextra -Werror -UNDEBUG \
    -fsanitize=address,undefined -fno-sanitize-recover=all \
    -ISources/CMonitor \
    Sources/CMonitor/CoreHelpers.c Sources/CMonitor/CounterState.c \
    Sources/CMonitor/FormatHelpers.c Sources/CMonitor/PowerHelpers.c \
    tests/test_core.c -lm -o "$TMP_DIR/test_core"

ASAN_OPTIONS="${ASAN_OPTIONS:-abort_on_error=1}" \
UBSAN_OPTIONS="${UBSAN_OPTIONS:-halt_on_error=1:print_stacktrace=1}" \
    "$TMP_DIR/test_core"

# macOS C sampler smoke test: compiles and exercises SystemMonitor.c plus
# all Monitor*.c modules (create -> sample -> wake -> reset -> destroy)
# under ASan/UBSan. Skipped with a note on non-macOS hosts.
if [[ "$(uname -s)" == "Darwin" ]]; then
    cc -O2 -g -fno-omit-frame-pointer -Wall -Wextra -Werror -UNDEBUG \
        -mmacosx-version-min=27.0 \
        -fsanitize=address,undefined -fno-sanitize-recover=all \
        -ISources/CMonitor \
        Sources/CMonitor/SystemMonitor.c Sources/CMonitor/MonitorPower.c \
        Sources/CMonitor/MonitorDisk.c Sources/CMonitor/MonitorNetwork.c \
        Sources/CMonitor/CoreHelpers.c Sources/CMonitor/CounterState.c \
        Sources/CMonitor/FormatHelpers.c Sources/CMonitor/PowerHelpers.c \
        tests/test_smoke_macos.c \
        -framework CoreFoundation \
        -framework IOKit \
        -framework SystemConfiguration \
        -lm -o "$TMP_DIR/test_smoke_macos"

    ASAN_OPTIONS="${ASAN_OPTIONS:-abort_on_error=1}" \
    UBSAN_OPTIONS="${UBSAN_OPTIONS:-halt_on_error=1:print_stacktrace=1}" \
        "$TMP_DIR/test_smoke_macos"
else
    echo "note: skipping macOS C sampler smoke test on $(uname -s)"
fi

# Swift pure-logic tests: mandatory where swiftc exists (Khan's Mac,
# where build.sh already requires it), skipped with a note on Linux
# without swiftc so the C tests still run there. On macOS a missing
# swiftc is a hard failure, never a silent skip.
if command -v swiftc >/dev/null 2>&1; then
    SWIFTC_TEST_ARGS=(
        Sources/MiniMonitor/Core/PureLogic.swift
        Sources/MiniMonitor/Core/AlertEngine.swift
        Sources/MiniMonitor/Core/KeepAwake.swift
        tests/test_pure.swift
        -o "$TMP_DIR/test_pure"
    )
    if [[ "$WERROR" == "1" ]]; then
        SWIFTC_TEST_ARGS=(-warnings-as-errors "${SWIFTC_TEST_ARGS[@]}")
    fi
    swiftc "${SWIFTC_TEST_ARGS[@]}"
    "$TMP_DIR/test_pure"
elif [[ "$(uname -s)" == "Darwin" ]]; then
    echo "error: swiftc not found; Swift pure-logic tests must run on macOS" >&2
    exit 1
else
    echo "note: swiftc not found; skipping Swift pure-logic tests (C tests passed)"
fi
