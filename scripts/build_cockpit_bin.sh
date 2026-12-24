#!/usr/bin/env bash
# Build PlaidBox Root Cockpit C11 Companion Daemon (`cockpit-d`)
# Target: x86_64 generic (GLIBC <= 2.34, zero AVX/AVX2, AMD INFOZ & Intel MCU2 compatible)
# Usage: bash scripts/build_cockpit_bin.sh [output_path]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_BIN="${1:-$REPO_ROOT/apps/root.cockpit/bin/cockpit-d}"
mkdir -p "$(dirname "$OUT_BIN")"

CFLAGS=(-O2 -Wall -Wextra -Werror -std=gnu11 -march=x86-64 -mtune=generic -fcf-protection=none)
echo "Building cockpit-d -> $OUT_BIN..."
gcc "${CFLAGS[@]}" -o "$OUT_BIN" "$REPO_ROOT/src/cockpit_daemon.c" -lpthread -lutil
strip --strip-unneeded "$OUT_BIN"
chmod 755 "$OUT_BIN"
ls -lh "$OUT_BIN"
echo "BUILT_COCKPIT_OK: $OUT_BIN"
