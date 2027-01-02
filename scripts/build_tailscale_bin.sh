#!/usr/bin/env bash
# Build official Tailscale single combined static multicall binary (tailscaled + tailscale CLI)
# Target: Linux x86_64 generic (GOAMD64=v1, CGO_ENABLED=0, zero glibc, zero AVX2)
# Usage: bash scripts/build_tailscale_bin.sh [output_path]
set -euo pipefail

OUT_BIN="${1:-apps/tailscale.vpn/bin/tailscaled}"
TS_TAG="${TS_TAG:-v1.106.7}"
OUT_ABS="$(mkdir -p "$(dirname "$OUT_BIN")" && cd "$(dirname "$OUT_BIN")" && pwd)/$(basename "$OUT_BIN")"

if [ -x "$OUT_ABS" ] && [ "${FORCE_REBUILD:-0}" != "1" ]; then
    echo "Tailscale binary already present: $OUT_ABS ($(ls -lh "$OUT_ABS" | awk '{print $5}'))"
    exit 0
fi

TMP_DIR="$(mktemp -d /tmp/ts-build.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Cloning tailscale/tailscale ${TS_TAG}..."
git clone --depth 1 --branch "$TS_TAG" https://github.com/tailscale/tailscale.git "$TMP_DIR/src"

cd "$TMP_DIR/src"
VER_SHORT="${TS_TAG#v}"
VER_LONG="${VER_SHORT}-plaidbox"

echo "Cross-compiling combined multicall tailscaled (linux/amd64, CGO_ENABLED=0, GOAMD64=v1)..."
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOAMD64=v1 \
    go build -trimpath \
    -tags "ts_include_cli,ts_omit_aws,ts_omit_bird,ts_omit_tap,ts_omit_kube,ts_omit_completion,ts_omit_drive,ts_omit_systray,ts_omit_webclient" \
    -ldflags="-w -s -X tailscale.com/version.longStamp=${VER_LONG} -X tailscale.com/version.shortStamp=${VER_SHORT}" \
    -o "$OUT_ABS" \
    ./cmd/tailscaled

chmod 755 "$OUT_ABS"
ls -lh "$OUT_ABS"
echo "BUILT_TAILSCALE_OK: $OUT_ABS"
