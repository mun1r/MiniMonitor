#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

for tool in cc mktemp rm mkdir; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "error: required tool not found: $tool" >&2
        exit 1
    }
done
for src in CoreHelpers.c tests/test_core.c SystemMonitor.h PureLogic.swift tests/test_pure.swift; do
    [[ -f "$src" ]] || {
        echo "error: required test source missing: $src" >&2
        exit 1
    }
done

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
    CoreHelpers.c tests/test_core.c -lm -o "$TMP_DIR/test_core"

ASAN_OPTIONS="${ASAN_OPTIONS:-abort_on_error=1}" \
UBSAN_OPTIONS="${UBSAN_OPTIONS:-halt_on_error=1:print_stacktrace=1}" \
    "$TMP_DIR/test_core"

# Swift pure-logic tests: mandatory where swiftc exists (Khan's Mac,
# where build.sh already requires it), skipped with a note on Linux
# without swiftc so the C tests still run there. On macOS a missing
# swiftc is a hard failure, never a silent skip.
if command -v swiftc >/dev/null 2>&1; then
    swiftc PureLogic.swift tests/test_pure.swift -o "$TMP_DIR/test_pure"
    "$TMP_DIR/test_pure"
elif [[ "$(uname -s)" == "Darwin" ]]; then
    echo "error: swiftc not found; Swift pure-logic tests must run on macOS" >&2
    exit 1
else
    echo "note: swiftc not found; skipping Swift pure-logic tests (C tests passed)"
fi
