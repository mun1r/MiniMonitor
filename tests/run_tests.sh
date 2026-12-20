#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
TMP_BIN="$(mktemp)"
trap 'rm -f "$TMP_BIN"' EXIT
cc -O2 -Wall -Wextra -Werror -fsanitize=address,undefined CoreHelpers.c tests/test_core.c -lm -o "$TMP_BIN"
"$TMP_BIN"
