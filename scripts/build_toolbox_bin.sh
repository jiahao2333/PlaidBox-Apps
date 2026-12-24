#!/usr/bin/env bash
# Build PlaidBox Tesla Toolbox C11 Temporary Phone QR LAN-Drop Studio Daemon (`toolbox-paird`)
# Target: x86_64 generic (GLIBC <= 2.34, zero AVX/AVX2, AMD INFOZ & Intel MCU2 compatible)
# Usage: bash scripts/build_toolbox_bin.sh [output_path]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_BIN="${1:-$REPO_ROOT/apps/tesla.toolbox/bin/toolbox-paird}"
mkdir -p "$(dirname "$OUT_BIN")"

CFLAGS=(-O2 -Wall -Wextra -Werror -std=gnu11 -march=x86-64 -mtune=generic -fcf-protection=none)
echo "Building toolbox-paird -> $OUT_BIN..."
gcc "${CFLAGS[@]}" -o "$OUT_BIN" "$REPO_ROOT/src/toolbox_paird.c"
strip --strip-unneeded "$OUT_BIN"
chmod 755 "$OUT_BIN"
ls -lh "$OUT_BIN"
echo "BUILT_TOOLBOX_PAIRD_OK: $OUT_BIN"
