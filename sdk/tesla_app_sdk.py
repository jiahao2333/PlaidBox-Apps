#!/usr/bin/env python3
"""
Tesla INFOZ AppStore v2.0 Developer SDK & Multi-Source Repo Builder (tesla_app_sdk.py)

Zero external pip dependencies (Python 3 stdlib + openssl + tar).
Supports:
  - keygen        Generate ECDSA P-256 maintainer keypair & DER SHA-256 fingerprint
  - init-webapp   Scaffold L1-L4 Pure-Chromium WebApp or Headless StatusBar/Switch Plugin
  - init-service  Scaffold L4 Background Host Service daemon
  - pack          Validate & pack an app directory into <app_id>-<version>.tpkg.tar.gz
  - pack-core     Pack & ECDSA-sign an appstore.core self-update bundle
  - repo-build    Build & ECDSA-sign a static-hosting-ready TeslaRepoIndex v2 repository
"""

import argparse
import base64
import datetime
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import zlib

WEBAPP_ID_RE = re.compile(r"^[a-z][a-z\-]*\.[a-z][a-z\-]*$")
GENERIC_ID_RE = re.compile(r"^[a-z0-9][a-z0-9._\-]{0,31}$")
ASCII_PRINTABLE_RE = re.compile(r"^[\x20-\x7e]{1,40}$")
LEVEL_CAPS = {
    "L1": [],
    "L2": ["net.internet", "vehicle.bridge_9010"],
    "L3": ["net.internet", "vehicle.bridge_9010", "vehicle.dv_read", "fs.usb_media", "fs.persistent_rw"],
    "L4": [
        "net.internet",
        "vehicle.bridge_9010",
        "vehicle.dv_read",
        "fs.usb_media",
        "fs.persistent_rw",
        "host.root_exec",
        "host.companion_service",
    ],
}


def die(msg: str) -> None:
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def run_openssl(args: list[str], stdin_bytes: bytes | None = None) -> bytes:
    res = subprocess.run(
        ["openssl"] + args,
        input=stdin_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if res.returncode != 0:
        die(f"openssl {' '.join(args)} failed: {res.stderr.decode('utf-8', 'replace').strip()}")
    return res.stdout


def pubkey_from_privkey_pem(key_path: str) -> str:
    return run_openssl(["pkey", "-in", key_path, "-pubout"]).decode("utf-8")


def pubkey_der_sha256(pub_pem: str) -> str:
    der = run_openssl(["pkey", "-pubin", "-outform", "DER"], stdin_bytes=pub_pem.encode("utf-8"))
    return hashlib.sha256(der).hexdigest()


def sign_file_b64(key_path: str, file_path: str) -> str:
    sig_raw = run_openssl(["dgst", "-sha256", "-sign", key_path, file_path])
    return base64.b64encode(sig_raw).decode("ascii")


def verify_file_b64(pub_pem: str, file_path: str, sig_b64: str) -> None:
    sig_raw = base64.b64decode(sig_b64.strip())
    with tempfile.TemporaryDirectory() as td:
        pub_p = os.path.join(td, "pub.pem")
        sig_p = os.path.join(td, "sig.bin")
        with open(pub_p, "w", encoding="utf-8") as f:
            f.write(pub_pem)
        with open(sig_p, "wb") as f:
            f.write(sig_raw)
        run_openssl(["dgst", "-sha256", "-verify", pub_p, "-signature", sig_p, file_path])


def _encode_rgba_png(w: int, h: int, pixels_rgba: bytearray) -> bytes:
    raw = bytearray()
    stride = w * 4
    for y in range(h):
        raw.append(0)
        raw.extend(pixels_rgba[y * stride : (y + 1) * stride])

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b"")


def _decode_png_rgba(data: bytes) -> tuple[int, int, bytearray] | None:
    if len(data) < 33 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos = 8
    w = h = bd = ct = 0
    idat = bytearray()
    while pos + 8 <= len(data):
        ln, tag = struct.unpack(">I4s", data[pos : pos + 8])
        chunk = data[pos + 8 : pos + 8 + ln]
        pos += 12 + ln
        if tag == b"IHDR":
            w, h, bd, ct, _, _, _ = struct.unpack(">IIBBBBB", chunk)
        elif tag == b"IDAT":
            idat.extend(chunk)
        elif tag == b"IEND":
            break
    if bd != 8 or ct not in (2, 6) or w <= 0 or h <= 0:
        return None
    bpp = 4 if ct == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    prev = bytearray(stride)
    out = bytearray(w * h * 4)
    off = 0
    for y in range(h):
        flt = raw[off]
        off += 1
        row = bytearray(raw[off : off + stride])
        off += stride
        if flt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                pv = a + b - c
                pa, pb, pc = abs(pv - a), abs(pv - b), abs(pv - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        prev = row
        dst_off = y * w * 4
        if ct == 6:
            out[dst_off : dst_off + w * 4] = row
        else:
            for x in range(w):
                out[dst_off + x * 4] = row[x * 3]
                out[dst_off + x * 4 + 1] = row[x * 3 + 1]
                out[dst_off + x * 4 + 2] = row[x * 3 + 2]
                out[dst_off + x * 4 + 3] = 255
    return w, h, out


def _in_glyph(style: str, u: float, v: float) -> bool:
    """u, v in [0, 1] inside the visible icon body."""
    if style == "appstore":
        # Crisp geometric 'A' with rounded stroke + crossbar + subtle bottom dock bar
        # Left leg: from (0.50, 0.21) to (0.26, 0.77); Right leg: (0.50, 0.21) to (0.74, 0.77)
        if 0.20 <= v <= 0.78:
            t = (v - 0.21) / 0.56
            lx = 0.50 - t * 0.24
            rx = 0.50 + t * 0.24
            if abs(u - lx) <= 0.056 or abs(u - rx) <= 0.056:
                return True
        # Crossbar
        if 0.54 <= v <= 0.635 and 0.34 <= u <= 0.66:
            return True
        # Apex cap rounding
        if ((u - 0.50) ** 2 + (v - 0.22) ** 2) ** 0.5 <= 0.062:
            return True
        return False
    if style == "gauge":
        cx, cy = 0.50, 0.57
        d = ((u - cx) ** 2 + (v - cy) ** 2) ** 0.5
        if 0.25 <= d <= 0.34 and v <= 0.66:
            return True
        if d <= 0.07:
            return True
        if 0.49 <= u <= 0.74 and v <= 0.58 and abs((v - 0.57) + (u - 0.50) * 0.92) <= 0.040:
            return True
        return False
    if style == "terminal":
        # Crisp >_ prompt
        if 0.22 <= u <= 0.48:
            if v <= 0.47 and abs((0.47 - v) - (0.48 - u) * 0.85) <= 0.048 and v >= 0.24:
                return True
            if v >= 0.47 and abs((v - 0.47) - (0.48 - u) * 0.85) <= 0.048 and v <= 0.70:
                return True
        if 0.52 <= u <= 0.79 and 0.62 <= v <= 0.71:
            return True
        return False
    if style == "folder":
        # Sleek folder / sentry cam glyph
        if 0.20 <= u <= 0.80 and 0.33 <= v <= 0.75:
            in_border = (u <= 0.275 or u >= 0.725 or v <= 0.405 or v >= 0.675)
            d_lens = ((u - 0.50) ** 2 + (v - 0.54) ** 2) ** 0.5
            if in_border or (0.065 <= d_lens <= 0.125):
                return True
        if 0.20 <= u <= 0.49 and 0.24 <= v <= 0.36:
            return True
        return False
    cx, cy = u - 0.5, v - 0.5
    d = (cx * cx + cy * cy) ** 0.5
    return (0.21 <= d <= 0.31) or (d <= 0.10)


def write_png(
    path: str,
    w: int,
    h: int,
    color1: tuple[int, int, int],
    color2: tuple[int, int, int],
    style: str = "badge",
    oem_dock_padding: bool = False,
) -> None:
    """
    4x4 supersampled anti-aliased RGBA PNG renderer.
    When oem_dock_padding=True (Tesla INFOZ 160x160 OEM dock/launcher spec):
      draws an 82x82 centered squircle at [39..120, 39..120] (~24.4% transparent safe-zone
      on all 4 sides, corner radius 16px) matching stock Tesla dock icons (icon_bluetooth.png).
    """
    if oem_dock_padding:
        bx0, by0, bw, bh, rad = 39.0, 39.0, 82.0, 82.0, 16.0
        # Scale proportionally if non-160 size requested
        sx, sy = w / 160.0, h / 160.0
        bx0, by0, bw, bh, rad = bx0 * sx, by0 * sy, bw * sx, bh * sy, rad * min(sx, sy)
    else:
        bx0, by0, bw, bh = 0.0, 0.0, float(w), float(h)
        rad = min(w, h) * 0.21

    bx1, by1 = bx0 + bw, by0 + bh
    pixels = bytearray(w * h * 4)
    offsets = (0.125, 0.375, 0.625, 0.875)

    for y in range(h):
        for x in range(w):
            # Quick outer transparent reject
            if x + 1 < bx0 or x > bx1 or y + 1 < by0 or y > by1:
                continue
            r_sum = g_sum = b_sum = a_sum = 0.0
            for oy in offsets:
                py = y + oy
                dy = 0.0
                if py < by0 + rad:
                    dy = (by0 + rad) - py
                elif py > by1 - rad:
                    dy = py - (by1 - rad)
                v = (py - by0) / bh
                for ox in offsets:
                    px = x + ox
                    dx = 0.0
                    if px < bx0 + rad:
                        dx = (bx0 + rad) - px
                    elif px > bx1 - rad:
                        dx = px - (bx1 - rad)
                    if dx * dx + dy * dy > rad * rad:
                        continue
                    u = (px - bx0) / bw
                    if _in_glyph(style, u, v):
                        r_sum += 255.0
                        g_sum += 255.0
                        b_sum += 255.0
                        a_sum += 255.0
                    else:
                        t = (u * 0.35 + v * 0.65)
                        rr = color1[0] * (1.0 - t) + color2[0] * t
                        gg = color1[1] * (1.0 - t) + color2[1] * t
                        bb = color1[2] * (1.0 - t) + color2[2] * t
                        # Subtle top specular lift like stock Tesla dock icons
                        if v < 0.35:
                            lift = (0.35 - v) * 32.0
                            rr = min(255.0, rr + lift)
                            gg = min(255.0, gg + lift)
                            bb = min(255.0, bb + lift)
                        r_sum += rr
                        g_sum += gg
                        b_sum += bb
                        a_sum += 255.0
            if a_sum > 0.0:
                idx = (y * w + x) * 4
                pixels[idx] = int(r_sum / (a_sum / 255.0) + 0.5)
                pixels[idx + 1] = int(g_sum / (a_sum / 255.0) + 0.5)
                pixels[idx + 2] = int(b_sum / (a_sum / 255.0) + 0.5)
                pixels[idx + 3] = int(a_sum / 16.0 + 0.5)

    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "wb") as f:
        f.write(_encode_rgba_png(w, h, pixels))


def normalize_oem_dock_icon(icon_path: str, store_icon_path: str) -> bool:
    """
    If a developer provides a full-bleed PNG (>64% visible bbox) as WebApp icon.png,
    preserve full-bleed copy as store_icon.png and normalize icon.png into Tesla's
    OEM 160x160 dock spec (82x82 centered anti-aliased squircle, 39px transparent padding).
    """
    with open(icon_path, "rb") as f:
        dec = _decode_png_rgba(f.read())
    if dec is None:
        return False
    sw, sh, src = dec
    min_x, min_y, max_x, max_y = sw, sh, -1, -1
    for y in range(sh):
        row_off = y * sw * 4
        for x in range(sw):
            if src[row_off + x * 4 + 3] > 16:
                if x < min_x: min_x = x
                if x > max_x: max_x = x
                if y < min_y: min_y = y
                if y > max_y: max_y = y
    if max_x < 0:
        return False
    vis_w = max_x - min_x + 1
    vis_h = max_y - min_y + 1
    if sw == 160 and sh == 160 and vis_w <= int(sw * 0.64) and vis_h <= int(sh * 0.64):
        return False

    if not os.path.isfile(store_icon_path):
        shutil.copy2(icon_path, store_icon_path)

    dw, dh = 160, 160
    bx0, by0, bw, bh, rad = 39.0, 39.0, 82.0, 82.0, 16.0
    bx1, by1 = bx0 + bw, by0 + bh
    dst = bytearray(dw * dh * 4)
    offsets = (0.25, 0.75)

    for y in range(dh):
        for x in range(dw):
            if x + 1 < bx0 or x > bx1 or y + 1 < by0 or y > by1:
                continue
            r_s = g_s = b_s = a_s = 0.0
            for oy in offsets:
                py = y + oy
                dy = max(0.0, (by0 + rad) - py, py - (by1 - rad))
                v = (py - by0) / bh
                for ox in offsets:
                    px = x + ox
                    dx = max(0.0, (bx0 + rad) - px, px - (bx1 - rad))
                    if dx * dx + dy * dy > rad * rad:
                        continue
                    u = (px - bx0) / bw
                    sx = min(max_x, max(min_x, int(min_x + u * vis_w)))
                    sy = min(max_y, max(min_y, int(min_y + v * vis_h)))
                    si = (sy * sw + sx) * 4
                    sa = src[si + 3]
                    r_s += src[si] * (sa / 255.0)
                    g_s += src[si + 1] * (sa / 255.0)
                    b_s += src[si + 2] * (sa / 255.0)
                    a_s += sa
            if a_s > 0.0:
                di = (y * dw + x) * 4
                dst[di] = min(255, int(r_s / (a_s / 255.0) + 0.5))
                dst[di + 1] = min(255, int(g_s / (a_s / 255.0) + 0.5))
                dst[di + 2] = min(255, int(b_s / (a_s / 255.0) + 0.5))
                dst[di + 3] = min(255, int(a_s / 4.0 + 0.5))

    with open(icon_path, "wb") as f:
        f.write(_encode_rgba_png(dw, dh, dst))
    return True


def validate_elf_x86_64(path: str) -> None:
    with open(path, "rb") as f:
        hdr = f.read(20)
    if len(hdr) >= 20 and hdr[:4] == b"\x7fELF":
        e_class = hdr[4]
        e_machine = struct.unpack("<H", hdr[18:20])[0]
        if e_class != 2 or e_machine != 62:
            die(f"ELF binary {path} is not x86_64 (class={e_class}, e_machine={e_machine}); Tesla INFOZ requires ELF64 EM_X86_64")


def cmd_keygen(args: argparse.Namespace) -> None:
    os.makedirs(args.out_dir, exist_ok=True)
    key_path = os.path.join(args.out_dir, f"{args.name}.key")
    pub_path = os.path.join(args.out_dir, f"{args.name}.pub")
    if os.path.exists(key_path) and not args.force:
        die(f"Key already exists: {key_path} (pass --force to overwrite)")
    run_openssl(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key_path])
    os.chmod(key_path, 0o600)
    pub_pem = pubkey_from_privkey_pem(key_path)
    with open(pub_path, "w", encoding="utf-8") as f:
        f.write(pub_pem)
    fp = pubkey_der_sha256(pub_pem)
    print(f"Generated ECDSA P-256 keypair:")
    print(f"  Private key : {key_path} (KEEP SECRET ON DEV HOST)")
    print(f"  Public key  : {pub_path}")
    print(f"  SHA-256 FP  : {fp}")


def cmd_init_webapp(args: argparse.Namespace) -> None:
    app_id = args.app_id
    if not WEBAPP_ID_RE.match(app_id):
        die(f"Invalid WebApp app_id '{app_id}': must match ^[a-z][a-z\\-]*\\.[a-z][a-z\\-]*$ (exact 2 segments, lowercase letters & hyphens only, NO digits/underscores)")
    title_ascii = args.title_ascii or app_id.split(".")[1].replace("-", " ").title()
    if not ASCII_PRINTABLE_RE.match(title_ascii):
        die(f"launcher title '{title_ascii}' must be pure printable ASCII (Qt4 parses webapp.json title as Latin-1)")
    level = args.level.upper()
    if level not in LEVEL_CAPS:
        die(f"Invalid --level {level}; choose L1, L2, L3, or L4")

    raw_surfs = [s.strip().lower() for s in getattr(args, "surfaces", "dock").split(",") if s.strip()]
    valid_surfs = {"dock", "statusbar", "switch"}
    surfaces = []
    for s in raw_surfs:
        if s not in valid_surfs:
            die(f"Invalid surface '{s}'; allowed: dock, statusbar, switch")
        if s not in surfaces:
            surfaces.append(s)
    if not surfaces:
        surfaces = ["dock"]
    has_dock = "dock" in surfaces

    pkg_dir = os.path.join(args.out_dir, app_id)
    os.makedirs(pkg_dir, exist_ok=True)
    if has_dock:
        os.makedirs(os.path.join(pkg_dir, "http"), exist_ok=True)

    caps = list(LEVEL_CAPS[level])
    if args.allow_in_drive:
        caps.append("drive.allow_in_drive")
    net_mode = "offline" if level == "L1" else "internet"
    sandbox_base = "chromium-nointernet" if level == "L1" else "chromium"
    http_prof = "chromium-webapp-http-nointernet" if level == "L1" else "chromium-webapp-http"
    adpt_prof = "chromium-webapp-adapter-nointernet" if level == "L1" else "chromium-webapp-adapter"

    tpkg = {
        "schema": "tesla-tpkg/v2",
        "app_id": app_id,
        "name": args.name_zh or title_ascii,
        "launcher_title_ascii": title_ascii,
        "summary": args.summary or f"Tesla INFOZ 自定义组件 ({'+'.join(surfaces)} · {level} 权限)",
        "category": args.category,
        "type": "webapp",
        "surfaces": surfaces,
        "version": args.version,
        "glyph": (args.name_zh or title_ascii)[:2].upper(),
        "color": "linear-gradient(135deg,#2563eb,#06b6d4)",
        "permission_level": level,
        "permissions": caps,
        "runtime": {
            "allow_in_drive": bool(args.allow_in_drive),
            "network_mode": net_mode,
            "allowed_domains": [],
            "cgroup_memory_mb": 512,
        },
        "compatibility": {
            "platforms": ["infoz", "ice"],
            "fw_min": "2024.14",
            "fw_max": "",
            "min_chromium": 110 if has_dock else 0,
            "vehicles": ["3", "y", "s", "x", "ct"],
            "orientations": ["landscape", "portrait"],
        },
        "changelog": "初始版本",
    }
    if "switch" in surfaces:
        tpkg["switch_meta"] = {
            "title": args.name_zh or title_ascii,
            "subtitle_on": "已开启运行中",
            "subtitle_off": "已关闭",
            "default_enabled": True,
        }
    with open(os.path.join(pkg_dir, "tpkg.json"), "w", encoding="utf-8") as f:
        json.dump(tpkg, f, ensure_ascii=False, indent=2)
        f.write("\n")

    st_icon = "terminal" if level == "L4" else "badge"
    write_png(os.path.join(pkg_dir, "store_icon.png"), 160, 160, (37, 99, 235), (6, 182, 212), style=st_icon, oem_dock_padding=False)
    if has_dock:
        write_png(os.path.join(pkg_dir, "icon.png"), 160, 160, (37, 99, 235), (6, 182, 212), style=st_icon, oem_dock_padding=True)
    else:
        shutil.copy2(os.path.join(pkg_dir, "store_icon.png"), os.path.join(pkg_dir, "icon.png"))

    if has_dock:
        webapp_json = {
            app_id: {
                "title": title_ascii,
                "url": "http://127.0.0.1:49508/",
                "platforms": ["ice", "infoz", "krk2e"],
                "useBrowserDeepLink": False,
                "allowedUrls": [
                    "^http[s]*://localhost:49508/.*",
                    "^http[s]*://127\\.0\\.0\\.1:49508/.*",
                    "^http[s]*://localhost:29941/.*",
                    "^http[s]*://127\\.0\\.0\\.1:29941/.*",
                ],
                "showLoading": False,
                "iconImage": "./icon.png",
                "buttonImage": "",
                "showInLauncher": True,
                "appIconIsVisibleExpression": "{true}",
                "allowInDrive": bool(args.allow_in_drive),
                "canMaximizeAppWindow": True,
                "showAppWindowTopBar": True,
                "appWindowDefaultOpensToMaximized": False,
                "appWindowDefaultOpensToWindowed": True,
                "isBackgroundMainlyDark": True,
                "appWindowBackgroundColorDefinition": "#0b101b #0b101b #0b101b",
                "verticalOffsetForTopAppWindowBar": 60,
                "allowedWithBaseConnectivity": True,
                "zoom": {"default": 0.0},
            }
        }
        with open(os.path.join(pkg_dir, "webapp.json"), "w", encoding="utf-8") as f:
            json.dump(webapp_json, f, indent=4)
            f.write("\n")

        config_sh = f"""#!/bin/bash

export CHROMIUM_CONFIG_INSTANCE_ID="{app_id}"
export CHROMIUM_CONFIG_X11_WINDOW_NAME="WebApp.{app_id}"
export CHROMIUM_CONFIG_SHOW_ADDRESS_BAR="false"
export CHROMIUM_CONFIG_STARTING_URL="http://127.0.0.1:49508/"
export CHROMIUM_CONFIG_EXTENSIONS=("scrollbar" "text-selection")
export CHROMIUM_CONFIG_LOCAL_HTTP_DIRECTORY="/usr/tesla/UI/assets/web-apps/{app_id}/http"
export CHROMIUM_CONFIG_REQUIRES_WEBSOCKET="true"
export CHROMIUM_CONFIG_DEBUG_LOGS_ENABLED="true"
export CHROMIUM_CONFIG_START_WITH_CLEAN_CACHE="true"
export CHROMIUM_CONFIG_ALLOW_BASE_CONNECTIVITY="true"
export CHROMIUM_CONFIG_SANDBOX_PROFILE="{sandbox_base}"
export CHROMIUM_CONFIG_HTTP_SANDBOX_PROFILE="{http_prof}"
export CHROMIUM_CONFIG_ADAPTER_SANDBOX_PROFILE="{adpt_prof}"
"""
        with open(os.path.join(pkg_dir, "config"), "w", encoding="utf-8") as f:
            f.write(config_sh)

        ws_json = {
            "allowed": [
                "AppFinishedLoading",
                "debugLog",
                "debugWarning",
                "debugError",
                "VehicleInfo",
                "DayModeChanged",
                "LanguageChanged",
                "TextSizeChanged",
                "VehicleShiftStateChanged",
                "TemperatureUnitChanged",
                "ChargerDetected",
                "TurnSignalChanged",
                "SteerWheelLeftScrolled",
            ]
        }
        with open(os.path.join(pkg_dir, "websocket.json"), "w", encoding="utf-8") as f:
            json.dump(ws_json, f, indent=4)
            f.write("\n")

        html = f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>{tpkg['name']}</title>
<script src="./appstore-bridge.js"></script>
<style>
  body {{ margin:0; padding:24px; background:#0b101b; color:#eef2ff; font-family:"Noto Sans CJK SC","PingFang SC",sans-serif; }}
  .card {{ background:rgba(255,255,255,0.05); border:1px solid rgba(255,255,255,0.12); border-radius:18px; padding:20px; margin-bottom:16px; }}
  button {{ background:#3b82f6; color:#fff; border:none; border-radius:12px; padding:12px 18px; font-size:15px; font-weight:700; cursor:pointer; margin-right:8px; }}
  pre {{ background:#060911; border-radius:12px; padding:14px; overflow:auto; font-size:13px; color:#93c5fd; }}
</style>
</head>
<body>
  <div class="card">
    <h2>{tpkg['name']} <small style="opacity:.7">({app_id} · {level})</small></h2>
    <p>已接入 TeslaAppStoreBridge 宿主特权桥接与原厂 :9010 车辆 WebSocket。</p>
    <button onclick="runInfo()">查询系统信息</button>
    <button onclick="runDv()">读取车辆 DataValue</button>
    <button onclick="runRoot()">执行 Root 诊断 (需 L4)</button>
  </div>
  <pre id="out">就绪...</pre>
<script>
const out = document.getElementById('out');
function show(v) {{ out.textContent = typeof v === 'string' ? v : JSON.stringify(v, null, 2); }}
async function runInfo() {{ show(await window.TeslaAppStoreBridge.getSystemInfo()); }}
async function runDv() {{ show(await window.TeslaAppStoreBridge.readDataValues(['VAPI_gear','GUI_locale','VAPI_countryCode'])); }}
async function runRoot() {{ show(await window.TeslaAppStoreBridge.execHost('id && uname -a')); }}
</script>
</body>
</html>
"""
        with open(os.path.join(pkg_dir, "http", "index.html"), "w", encoding="utf-8") as f:
            f.write(html)

    if level == "L4" or not has_dock:
        os.makedirs(os.path.join(pkg_dir, "backend"), exist_ok=True)
        helper_p = os.path.join(pkg_dir, "backend", "helper.sh")
        with open(helper_p, "w", encoding="utf-8") as f:
            f.write("#!/bin/bash\nset -euo pipefail\necho \"[helper] uid=$(id -u) host=$(hostname) time=$(date -Iseconds) args=$*\"\n")
        os.chmod(helper_p, 0o755)

        os.makedirs(os.path.join(pkg_dir, "service"), exist_ok=True)
        svc_p = os.path.join(pkg_dir, "service", "run")
        with open(svc_p, "w", encoding="utf-8") as f:
            f.write(
                f"#!/bin/bash\n"
                f"SVC_DIR=\"/run/appstore/services/{app_id}\"\n"
                f"mkdir -p \"$SVC_DIR\"\n"
                f"while true; do\n"
                f"  printf '{{\"app_id\":\"{app_id}\",\"pid\":%d,\"uid\":%d,\"ts\":%d}}\\n' \"$$\" \"$(id -u)\" \"$(date +%s)\" > \"$SVC_DIR/heartbeat.json\"\n"
                f"  sleep 5\n"
                f"done\n"
            )
        os.chmod(svc_p, 0o755)

    print(f"Scaffolded App ({level}, surfaces={','.join(surfaces)}) at: {pkg_dir}")


def cmd_init_service(args: argparse.Namespace) -> None:
    app_id = args.app_id
    if not GENERIC_ID_RE.match(app_id):
        die(f"Invalid service app_id '{app_id}'")
    pkg_dir = os.path.join(args.out_dir, app_id)
    os.makedirs(os.path.join(pkg_dir, "service"), exist_ok=True)
    tpkg = {
        "schema": "tesla-tpkg/v2",
        "app_id": app_id,
        "name": args.name_zh or app_id,
        "launcher_title_ascii": app_id,
        "summary": args.summary or "L4 宿主机后台常驻守护服务",
        "category": "tools",
        "type": "service",
        "version": args.version,
        "glyph": "SV",
        "color": "linear-gradient(135deg,#f59e0b,#dc2626)",
        "permission_level": "L4",
        "permissions": ["host.root_exec", "host.companion_service", "net.internet", "fs.persistent_rw"],
        "runtime": {"allow_in_drive": True, "network_mode": "host", "cgroup_memory_mb": 256},
        "changelog": "初始后台服务版本",
    }
    with open(os.path.join(pkg_dir, "tpkg.json"), "w", encoding="utf-8") as f:
        json.dump(tpkg, f, ensure_ascii=False, indent=2)
        f.write("\n")
    write_png(os.path.join(pkg_dir, "icon.png"), 256, 256, (245, 158, 11), (220, 38, 38), style="terminal")
    svc_p = os.path.join(pkg_dir, "service", "run")
    with open(svc_p, "w", encoding="utf-8") as f:
        f.write(
            f"#!/bin/bash\n"
            f"SVC_DIR=\"/run/appstore/services/{app_id}\"\n"
            f"mkdir -p \"$SVC_DIR\"\n"
            f"while true; do\n"
            f"  printf '{{\"service\":\"{app_id}\",\"uid\":%d,\"ts\":%d}}\\n' \"$(id -u)\" \"$(date +%s)\" > \"$SVC_DIR/heartbeat.json\"\n"
            f"  sleep 10\n"
            f"done\n"
        )
    os.chmod(svc_p, 0o755)
    print(f"Scaffolded L4 Background Service at: {pkg_dir}")


def cmd_pack(args: argparse.Namespace) -> None:
    src_dir = os.path.abspath(args.src_dir)
    if not os.path.isdir(src_dir):
        die(f"Directory not found: {src_dir}")
    tpkg_path = os.path.join(src_dir, "tpkg.json")
    if not os.path.isfile(tpkg_path):
        die(f"Missing tpkg.json in {src_dir}")
    with open(tpkg_path, "r", encoding="utf-8") as f:
        meta = json.load(f)

    app_id = meta.get("app_id", "")
    app_type = meta.get("type", "")
    version = meta.get("version", "")
    if not app_id or not version:
        die("tpkg.json must contain non-empty 'app_id' and 'version'")
    min_store_ver = str(meta.get("min_store_version", "") or "").strip()
    if min_store_ver and not re.match(r"^[0-9]+(\.[0-9]+){1,3}(-[A-Za-z0-9._-]+)?$", min_store_ver):
        die(f"Invalid min_store_version in tpkg.json: '{min_store_ver}' (expected semver like '2.7.0')")
    if os.path.basename(src_dir) != app_id:
        die(f"Source directory basename '{os.path.basename(src_dir)}' must match tpkg.json app_id '{app_id}'")

    surfaces = meta.get("surfaces", ["dock"])
    if not isinstance(surfaces, list) or not surfaces or any(s not in ("dock", "statusbar", "switch") for s in surfaces):
        die(f"Invalid surfaces in tpkg.json: {surfaces} (must be non-empty subset of ['dock','statusbar','switch'])")
    has_dock = "dock" in surfaces

    if app_type in ("webapp", "plugin"):
        if not WEBAPP_ID_RE.match(app_id):
            die(f"App app_id '{app_id}' violates ^WebApp.[a-z-]+.[a-z-]+$ rule")
        if has_dock:
            wj_path = os.path.join(src_dir, "webapp.json")
            if not os.path.isfile(wj_path) or not os.path.isfile(os.path.join(src_dir, "config")):
                die("Dock-enabled package must contain webapp.json and config")
            with open(wj_path, "r", encoding="utf-8") as f:
                wj = json.load(f)
            if app_id not in wj:
                die(f"webapp.json top-level key must be '{app_id}'")
            title = wj[app_id].get("title", "")
            if not ASCII_PRINTABLE_RE.match(title):
                die(f"webapp.json title '{title}' must be pure ASCII (Qt4 Latin-1 constraint)")
            icon_p = os.path.join(src_dir, "icon.png")
            store_icon_p = os.path.join(src_dir, "store_icon.png")
            if os.path.isfile(icon_p):
                if normalize_oem_dock_icon(icon_p, store_icon_p):
                    print(f"  [icon] Normalized full-bleed icon.png -> 160x160 Tesla OEM dock safe-zone (82x82 inner squircle)")
        else:
            if not os.path.isfile(os.path.join(src_dir, "backend", "helper.sh")) and not os.path.isfile(os.path.join(src_dir, "service", "run")):
                die("Headless (non-dock) package must contain backend/helper.sh and/or service/run")
    elif app_type == "native":
        die("PlaidBox v2.2+ has retired Native X11 game-slot packages. Please package as type='webapp' (L1-L4) or type='service'.")
    elif app_type == "service":
        if not GENERIC_ID_RE.match(app_id):
            die(f"Invalid service app_id '{app_id}'")
        if not os.path.isfile(os.path.join(src_dir, "service", "run")):
            die("Service package missing service/run")
    else:
        die(f"Unsupported type '{app_type}' (expected webapp or service)")

    compat = meta.get("compatibility", {})
    plats = compat.get("platforms", ["infoz", "ice"])
    allow_cpuid_avx2 = bool(compat.get("cpuid_dispatched_elf", False))
    objdump_bin = shutil.which("objdump")
    avx_re = re.compile(r"\b(vmov|vpxor|vpadd|vpmov|vzeroupper|tzcnt|lzcnt|shlx|shrx|sarx|mulx)\b")
    for sub in ("bin", "backend", "service"):
        sd = os.path.join(src_dir, sub)
        if os.path.isdir(sd):
            for fn in os.listdir(sd):
                fp = os.path.join(sd, fn)
                if os.path.isfile(fp):
                    validate_elf_x86_64(fp)
                    with open(fp, "rb") as ef:
                        hdr = ef.read(4)
                    if hdr == b"\x7fELF" and objdump_bin:
                        try:
                            dis = subprocess.check_output([objdump_bin, "-d", fp], text=True, stderr=subprocess.DEVNULL)
                            if avx_re.search(dis) and "ice" in plats and not allow_cpuid_avx2:
                                die(f"Auxiliary ELF '{fp}' uses AVX2/BMI instructions (SIGILL on Intel Atom 'ice') while compatibility.platforms includes 'ice'! Recompile with -march=x86-64 or restrict platforms to ['infoz'].")
                        except Exception:
                            pass

    os.makedirs(args.out_dir, exist_ok=True)
    out_file = os.path.join(args.out_dir, f"{app_id}-{version}.tpkg.tar.gz")
    sig_fp = ""
    with tempfile.TemporaryDirectory() as td:
        stage_app = os.path.join(td, app_id)
        shutil.copytree(src_dir, stage_app, symlinks=False)
        for stale in ("tpkg.manifest.json", "tpkg.manifest.json.sig", "tpkg.pub"):
            sp = os.path.join(stage_app, stale)
            if os.path.exists(sp):
                os.remove(sp)
        if getattr(args, "sign_key", ""):
            pub_pem = pubkey_from_privkey_pem(args.sign_key)
            sig_fp = pubkey_der_sha256(pub_pem)
            files_sha = {}
            for dp, _, fns in os.walk(stage_app):
                for fn in sorted(fns):
                    full = os.path.join(dp, fn)
                    rel = os.path.relpath(full, stage_app).replace("\\", "/")
                    files_sha[rel] = sha256_file(full)
            man = {
                "schema": "tesla-tpkg-sig/v1",
                "app_id": app_id,
                "version": version,
                "pubkey_sha256": sig_fp,
                "signed_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "files_sha256": files_sha,
            }
            man_path = os.path.join(stage_app, "tpkg.manifest.json")
            with open(man_path, "w", encoding="utf-8") as mf:
                json.dump(man, mf, ensure_ascii=False, indent=2, sort_keys=True)
                mf.write("\n")
            pub_path = os.path.join(stage_app, "tpkg.pub")
            with open(pub_path, "w", encoding="ascii") as pf:
                pf.write(pub_pem)
            sig_b64 = sign_file_b64(args.sign_key, man_path)
            with open(os.path.join(stage_app, "tpkg.manifest.json.sig"), "w", encoding="ascii") as sf:
                sf.write(sig_b64 + "\n")
            verify_file_b64(pub_pem, man_path, sig_b64)
        with tarfile.open(out_file, "w:gz") as tf:
            tf.add(stage_app, arcname=app_id)
    digest = sha256_file(out_file)
    sz = os.path.getsize(out_file)
    print(f"Packed: {out_file}")
    print(f"  app_id     : {app_id} ({app_type} v{version}, {meta.get('permission_level', 'L1')})")
    print(f"  size_bytes : {sz}")
    print(f"  sha256     : {digest}")
    if sig_fp:
        print(f"  signed_fp  : {sig_fp} (embedded offline ECDSA P-256 sig OK)")


def cmd_pack_core(args: argparse.Namespace) -> None:
    rel_dir = os.path.abspath(args.release_dir)
    if not os.path.isdir(rel_dir):
        die(f"Release dir not found: {rel_dir}")
    for req in ("bin/appstore-ctl.sh", "bin/appstore-daemon", "webapps/appstore.hub/http/index.html"):
        if not os.path.isfile(os.path.join(rel_dir, req)):
            die(f"Missing required core release file: {req}")
    validate_elf_x86_64(os.path.join(rel_dir, "bin", "appstore-daemon"))

    os.makedirs(args.out_dir, exist_ok=True)
    out_file = os.path.join(args.out_dir, f"appstore.core-{args.version}.tpkg.tar.gz")
    with tempfile.TemporaryDirectory() as td:
        stage_root = os.path.join(td, "appstore.core")
        dest_rel = os.path.join(stage_root, "release")
        shutil.copytree(rel_dir, dest_rel)

        # Build file digest map for tamper-proof core verification
        files_sha = {}
        for r, _, fns in os.walk(dest_rel):
            for fn in sorted(fns):
                full = os.path.join(r, fn)
                rel = os.path.relpath(full, dest_rel).replace("\\", "/")
                files_sha[rel] = sha256_file(full)

        manifest = {
            "schema": "tesla-appstore-core/v2",
            "app_id": "appstore.core",
            "version": args.version,
            "built_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "notes": args.notes or f"AppStore v{args.version} 热自升级包",
            "files_sha256": files_sha,
        }
        man_path = os.path.join(stage_root, "release.manifest.json")
        with open(man_path, "w", encoding="utf-8") as f:
            json.dump(manifest, f, ensure_ascii=False, indent=2, sort_keys=True)
            f.write("\n")

        if args.sign_key:
            sig_b64 = sign_file_b64(args.sign_key, man_path)
            with open(os.path.join(stage_root, "release.manifest.json.sig"), "w", encoding="ascii") as f:
                f.write(sig_b64 + "\n")
            pub_pem = pubkey_from_privkey_pem(args.sign_key)
            verify_file_b64(pub_pem, man_path, sig_b64)

        with tarfile.open(out_file, "w:gz") as tf:
            tf.add(stage_root, arcname="appstore.core")

    print(f"Packed core self-update: {out_file}")
    print(f"  version    : {args.version}")
    print(f"  size_bytes : {os.path.getsize(out_file)}")
    print(f"  sha256     : {sha256_file(out_file)}")


def parse_semver_key(ver_str: str) -> tuple:
    s = str(ver_str or "0.0.0").strip().lstrip("vV")
    parts = s.split("-", 1)
    core = parts[0]
    pre = parts[1] if len(parts) > 1 else ""
    nums = []
    for tok in core.split("."):
        try:
            nums.append(int(tok))
        except ValueError:
            nums.append(0)
    while len(nums) < 4:
        nums.append(0)
    return (nums[0], nums[1], nums[2], nums[3], 1 if pre == "" else 0, pre)


def cmd_repo_build(args: argparse.Namespace) -> None:
    pkg_files: list[str] = []
    for p in args.pkgs:
        if os.path.isdir(p):
            for fn in sorted(os.listdir(p)):
                if fn.endswith(".tpkg.tar.gz") and not fn.startswith("appstore.core-"):
                    pkg_files.append(os.path.join(p, fn))
        elif os.path.isfile(p):
            pkg_files.append(p)
        else:
            die(f"Package path not found: {p}")

    out_dir = os.path.abspath(args.out_dir)
    pkgs_out = os.path.join(out_dir, "pkgs")
    icons_out = os.path.join(out_dir, "icons")
    os.makedirs(pkgs_out, exist_ok=True)
    os.makedirs(icons_out, exist_ok=True)
    base_url = args.base_url.rstrip("/")

    raw_items: dict[tuple[str, str], tuple[dict, bytes | None]] = {}
    for pf in pkg_files:
        bn = os.path.basename(pf)
        dst_pkg = os.path.join(pkgs_out, bn)
        if os.path.abspath(pf) != os.path.abspath(dst_pkg):
            shutil.copy2(pf, dst_pkg)
        digest = sha256_file(dst_pkg)
        sz = os.path.getsize(dst_pkg)

        with tarfile.open(dst_pkg, "r:gz") as tf:
            tpkg_member = None
            store_icon_member = None
            icon_member = None
            for m in tf.getmembers():
                parts = m.name.strip("./").split("/")
                if len(parts) == 2 and parts[1] == "tpkg.json":
                    tpkg_member = m
                if len(parts) == 2 and parts[1] == "store_icon.png":
                    store_icon_member = m
                elif len(parts) == 2 and parts[1] == "icon.png":
                    icon_member = m
                elif len(parts) == 3 and parts[1] == "art" and parts[2].endswith("_logo.png") and not parts[2].endswith("_arcade_logo.png"):
                    if icon_member is None:
                        icon_member = m
            if tpkg_member is None:
                die(f"Package {bn} missing <app_id>/tpkg.json")
            meta = json.loads(tf.extractfile(tpkg_member).read().decode("utf-8"))
            app_id = meta["app_id"]
            chosen_icon = store_icon_member or icon_member
            icon_bytes = tf.extractfile(chosen_icon).read() if chosen_icon is not None else None
            icon_url = f"{base_url}/icons/{app_id}.png" if icon_bytes is not None else ""

        entry = {
            "app_id": app_id,
            "name": meta.get("name", app_id),
            "launcher_title_ascii": meta.get("launcher_title_ascii", app_id),
            "summary": meta.get("summary", ""),
            "category": meta.get("category", "tools"),
            "type": meta.get("type", "webapp"),
            "surfaces": meta.get("surfaces", ["dock"]),
            "switch_meta": meta.get("switch_meta", {}),
            "version": meta.get("version", "1.0.0"),
            "glyph": meta.get("glyph", app_id[:2].upper()),
            "color": meta.get("color", "linear-gradient(135deg,#3b82f6,#06b6d4)"),
            "icon_url": icon_url,
            "package_url": f"{base_url}/pkgs/{bn}",
            "sha256": digest,
            "size_bytes": sz,
            "min_os_arch": "x86_64",
            "max_glibc": "2.34",
            "min_store_version": str(meta.get("min_store_version", "") or "").strip(),
            "permission_level": meta.get("permission_level", "L1"),
            "permissions": meta.get("permissions", []),
            "runtime": meta.get("runtime", {"allow_in_drive": False, "network_mode": "offline", "cgroup_memory_mb": 512}),
            "compatibility": meta.get(
                "compatibility",
                {
                    "platforms": ["infoz", "ice"],
                    "fw_min": "",
                    "fw_max": "",
                    "min_chromium": 0,
                    "vehicles": ["3", "y", "s", "x", "ct"],
                    "orientations": ["landscape", "portrait"],
                },
            ),
            "changelog": meta.get("changelog", ""),
        }
        if entry["type"] == "native":
            print(f"  [skip] Skipping retired native X11 package: {bn}")
            continue
        raw_items[(app_id, entry["version"])] = (entry, icon_bytes)

    # Sort packages by (app_id ASC, semver DESC); write icon only from highest version per app_id
    ordered = sorted(raw_items.values(), key=lambda x: (x[0]["app_id"], tuple(-v if isinstance(v, int) else v for v in parse_semver_key(x[0]["version"])[:5]), x[0]["version"]))
    # Accurate per-app_id descending SemVer sort
    by_app: dict[str, list[tuple[dict, bytes | None]]] = {}
    for item in raw_items.values():
        by_app.setdefault(item[0]["app_id"], []).append(item)
    packages = []
    for aid in sorted(by_app.keys()):
        vers = sorted(by_app[aid], key=lambda x: parse_semver_key(x[0]["version"]), reverse=True)
        icon_written = False
        for ent, ibytes in vers:
            if ibytes is not None and not icon_written:
                icon_dst = os.path.join(icons_out, f"{aid}.png")
                with open(icon_dst, "wb") as icf:
                    icf.write(ibytes)
                icon_written = True
            if icon_written and not ent["icon_url"]:
                ent["icon_url"] = f"{base_url}/icons/{aid}.png"
            packages.append(ent)
    _ = ordered

    repo_meta = {
        "id": args.repo_id,
        "name": args.repo_name,
        "maintainer": args.maintainer or "Community Maintainer",
        "homepage": base_url,
        "updated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    pub_pem = ""
    if args.sign_key:
        pub_pem = pubkey_from_privkey_pem(args.sign_key)
        repo_meta["pubkey_ecdsa_p256_pem"] = pub_pem
        repo_meta["pubkey_sha256"] = pubkey_der_sha256(pub_pem)

    index_obj: dict = {
        "schema": "tesla-appstore-index/v2",
        "repo": repo_meta,
        "packages": packages,
    }

    if getattr(args, "hero_config", ""):
        hp = os.path.abspath(args.hero_config)
        if not os.path.isfile(hp):
            die(f"Hero config file not found: {hp}")
        with open(hp, "r", encoding="utf-8") as hf:
            hero_obj = json.load(hf)
        if not isinstance(hero_obj, dict) or not isinstance(hero_obj.get("banners", []), list):
            die("hero-config JSON must be an object containing a 'banners' array")
        index_obj["hero"] = hero_obj

    if args.self_update_pkg:
        sup = os.path.abspath(args.self_update_pkg)
        if not os.path.isfile(sup):
            die(f"Self-update package not found: {sup}")
        sbn = os.path.basename(sup)
        dst_sup = os.path.join(pkgs_out, sbn)
        if sup != os.path.abspath(dst_sup):
            shutil.copy2(sup, dst_sup)
        su_obj: dict = {
            "version": args.self_update_version or "2.0.1",
            "package_url": f"{base_url}/pkgs/{sbn}",
            "sha256": sha256_file(dst_sup),
            "size_bytes": os.path.getsize(dst_sup),
            "notes": args.self_update_notes or "AppStore v2 热自升级",
            "force": bool(getattr(args, "self_update_force", False)),
            "min_required_version": str(getattr(args, "self_update_min_version", "") or "").strip(),
        }
        if getattr(args, "self_update_force_title", ""):
            su_obj["force_title"] = args.self_update_force_title
        if getattr(args, "self_update_force_msg", ""):
            su_obj["force_message"] = args.self_update_force_msg
        index_obj["self_update"] = su_obj

    index_path = os.path.join(out_dir, "index.json")
    with open(index_path, "w", encoding="utf-8") as f:
        json.dump(index_obj, f, ensure_ascii=False, indent=2)
        f.write("\n")

    sig_path = os.path.join(out_dir, "index.json.sig")
    if args.sign_key:
        sig_b64 = sign_file_b64(args.sign_key, index_path)
        with open(sig_path, "w", encoding="ascii") as f:
            f.write(sig_b64 + "\n")
        verify_file_b64(pub_pem, index_path, sig_b64)
        print(f"Built SIGNED TeslaRepoIndex v2 at: {out_dir}")
        print(f"  index.json  : {index_path} ({len(packages)} packages)")
        print(f"  signature   : {sig_path} (verified OK)")
        print(f"  pubkey fp   : {repo_meta['pubkey_sha256']}")
    else:
        if os.path.exists(sig_path):
            os.remove(sig_path)
        print(f"Built UNSIGNED TeslaRepoIndex v2 at: {out_dir} ({len(packages)} packages)")


def cmd_repo_report(args: argparse.Namespace) -> None:
    report_repos = []
    md_lines = [
        "# PlaidBox 开源软件源兼容性审计报告（自动生成）",
        "",
        f"> 生成时间：`{datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d %H:%M:%SZ')}` · 架构标准：**纯 Chromium WebApp (`L1~L4`) + Host Bridge / Top StatusBar API**",
        "",
    ]

    for idx_path in args.indexes:
        if not os.path.isfile(idx_path):
            die(f"Index file not found: {idx_path}")
        with open(idx_path, "r", encoding="utf-8") as f:
            doc = json.load(f)
        repo = doc.get("repo", {})
        pkgs = doc.get("packages", [])
        fp = repo.get("pubkey_sha256", "")
        signed_str = f"ECDSA P-256 已签名 (`{fp[:14]}...`)" if fp else "未签名（车机默认降权至 L1）"

        ver_counts: dict[str, int] = {}
        for p in pkgs:
            aid = p.get("app_id", "")
            ver_counts[aid] = ver_counts.get(aid, 0) + 1
        unique_apps = len(ver_counts)

        md_lines.append(f"## 软件源：{repo.get('name', repo.get('id', 'unknown'))} (`{repo.get('id', '')}`)")
        md_lines.append("")
        md_lines.append(f"- **签名状态**：{signed_str}")
        md_lines.append(f"- **应用与版本**：`{unique_apps}` 款应用 / `{len(pkgs)}` 个发行版本包")
        md_lines.append("")
        md_lines.append("| 应用 ID | 名称 / 版本 | 形态 (`surfaces`) | 权限 | 处理器平台 (`infoz` AMD / `ice` Intel) | 固件版本范围 | 最低 Chromium | 车型 / 横竖屏 | 审计结论 |")
        md_lines.append("| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |")

        repo_entries = []
        for p in pkgs:
            c = p.get("compatibility", {})
            surfs = p.get("surfaces", ["dock"])
            surf_map = {"dock": "Dock", "statusbar": "顶栏", "switch": "开关"}
            surf_str = " + ".join(surf_map.get(x, x) for x in surfs)
            if "dock" not in surfs:
                surf_str += " *(免刷新)*"
            plats = c.get("platforms", ["infoz", "ice"])
            fw_min = c.get("fw_min", "")
            fw_max = c.get("fw_max", "")
            min_ch = c.get("min_chromium", 0)
            vehs = c.get("vehicles", ["3", "y", "s", "x", "ct"])
            oris = c.get("orientations", ["landscape", "portrait"])

            plat_str = "AMD + Intel 通用" if ("infoz" in plats and "ice" in plats) else ("仅 AMD (`infoz`)" if plats == ["infoz"] else "/".join(plats))
            if fw_min and fw_max:
                fw_str = f"`{fw_min}` ~ `{fw_max}`"
            elif fw_min:
                fw_str = f"`>= {fw_min}`"
            elif fw_max:
                fw_str = f"`<= {fw_max}`"
            else:
                fw_str = "全固件通用"

            ch_str = f"`>= {min_ch}`" if min_ch else "不限"
            ori_str = "横/竖屏" if ("landscape" in oris and "portrait" in oris) else ("仅横屏" if oris == ["landscape"] else "仅竖屏")
            veh_str = f"{','.join(v.upper() for v in vehs)} ({ori_str})"

            notes = []
            vcnt = ver_counts.get(p.get("app_id", ""), 1)
            if vcnt > 1:
                notes.append(f"同源多版本分流（共 {vcnt} 版，车机按画像自动优选）")
            if p.get("type") == "native":
                notes.append("ERROR: 含已废弃原生 X11 包")
            if "ice" not in plats:
                notes.append("Intel MCU2 将自动回退兼容版或触发提示")
            if oris == ["landscape"]:
                notes.append("老款竖屏 S/X 需提示或匹配兼容版")
            msv = str(p.get("min_store_version", "") or "").strip()
            if msv:
                notes.append(f"要求 PlaidBox >= v{msv}")
            if not fw_min:
                notes.append("建议补充 fw_min 标定")
            audit_str = "；".join(notes) if notes else "通过（全平台纯 Chromium 规范）"

            md_lines.append(
                f"| `{p.get('app_id')}` | {p.get('name')} `v{p.get('version')}` | {surf_str} | `{p.get('permission_level', 'L1')}` | {plat_str} | {fw_str} | {ch_str} | {veh_str} | {audit_str} |"
            )
            repo_entries.append({
                "app_id": p.get("app_id"),
                "version": p.get("version"),
                "type": p.get("type"),
                "surfaces": surfs,
                "permission_level": p.get("permission_level"),
                "min_store_version": msv,
                "compatibility": c,
                "audit_notes": notes,
            })

        md_lines.append("")
        report_repos.append({"repo": repo, "packages": repo_entries})

    md_text = "\n".join(md_lines) + "\n"
    if args.out_md:
        os.makedirs(os.path.dirname(os.path.abspath(args.out_md)), exist_ok=True)
        with open(args.out_md, "w", encoding="utf-8") as f:
            f.write(md_text)
        print(f"Wrote Markdown compatibility report: {args.out_md}")
    else:
        print(md_text)

    if args.out_json:
        os.makedirs(os.path.dirname(os.path.abspath(args.out_json)), exist_ok=True)
        with open(args.out_json, "w", encoding="utf-8") as f:
            json.dump({"schema": "plaidbox-compat-report/v1", "repos": report_repos}, f, ensure_ascii=False, indent=2)
            f.write("\n")
        print(f"Wrote JSON compatibility report: {args.out_json}")


def main() -> None:
    p = argparse.ArgumentParser(description="Tesla INFOZ AppStore v2 Developer SDK & Repo Builder")
    sub = p.add_subparsers(dest="cmd", required=True)

    s_kg = sub.add_parser("keygen", help="Generate ECDSA P-256 maintainer signing keypair")
    s_kg.add_argument("-o", "--out-dir", required=True)
    s_kg.add_argument("--name", default="repo")
    s_kg.add_argument("--force", action="store_true")
    s_kg.set_defaults(func=cmd_keygen)

    s_iw = sub.add_parser("init-webapp", help="Scaffold a WebApp or L4 Hybrid WebApp")
    s_iw.add_argument("app_id", help="WebApp ID matching <vendor>.<app> (a-z and hyphens only)")
    s_iw.add_argument("-o", "--out-dir", default=".")
    s_iw.add_argument("--title-ascii", default="")
    s_iw.add_argument("--name-zh", default="")
    s_iw.add_argument("--summary", default="")
    s_iw.add_argument("--category", default="tools")
    s_iw.add_argument("--version", default="1.0.0")
    s_iw.add_argument("--level", default="L4", choices=["L1", "L2", "L3", "L4"])
    s_iw.add_argument("--surfaces", default="dock", help="Comma-separated surfaces: dock,statusbar,switch")
    s_iw.add_argument("--allow-in-drive", action="store_true")
    s_iw.set_defaults(func=cmd_init_webapp)

    s_is = sub.add_parser("init-service", help="Scaffold an L4 background host daemon service")
    s_is.add_argument("app_id")
    s_is.add_argument("-o", "--out-dir", default=".")
    s_is.add_argument("--name-zh", default="")
    s_is.add_argument("--summary", default="")
    s_is.add_argument("--version", default="1.0.0")
    s_is.set_defaults(func=cmd_init_service)

    s_pk = sub.add_parser("pack", help="Validate & pack an app directory into .tpkg.tar.gz")
    s_pk.add_argument("src_dir")
    s_pk.add_argument("-o", "--out-dir", required=True)
    s_pk.add_argument("--sign-key", default="", help="Optional ECDSA P-256 private key PEM to embed offline package signature")
    s_pk.set_defaults(func=cmd_pack)

    s_pc = sub.add_parser("pack-core", help="Pack & sign an appstore.core self-update bundle")
    s_pc.add_argument("release_dir")
    s_pc.add_argument("--version", required=True)
    s_pc.add_argument("--sign-key", default="")
    s_pc.add_argument("--notes", default="")
    s_pc.add_argument("-o", "--out-dir", required=True)
    s_pc.set_defaults(func=cmd_pack_core)

    s_rb = sub.add_parser("repo-build", help="Build & sign a static-hosting-ready v2 software repository")
    s_rb.add_argument("pkgs", nargs="+", help="Directory containing .tpkg.tar.gz files or explicit file paths")
    s_rb.add_argument("-o", "--out-dir", required=True)
    s_rb.add_argument("--repo-id", required=True)
    s_rb.add_argument("--repo-name", required=True)
    s_rb.add_argument("--base-url", required=True)
    s_rb.add_argument("--maintainer", default="Community Maintainer")
    s_rb.add_argument("--sign-key", default="")
    s_rb.add_argument("--self-update-pkg", default="")
    s_rb.add_argument("--self-update-version", default="")
    s_rb.add_argument("--self-update-notes", default="")
    s_rb.add_argument("--self-update-min-version", default="")
    s_rb.add_argument("--self-update-force", action="store_true")
    s_rb.add_argument("--self-update-force-title", default="")
    s_rb.add_argument("--self-update-force-msg", default="")
    s_rb.add_argument("--hero-config", default="")
    s_rb.set_defaults(func=cmd_repo_build)

    s_rr = sub.add_parser("repo-report", help="Generate Markdown/JSON compatibility audit report for index.json repos")
    s_rr.add_argument("indexes", nargs="+", help="Path(s) to index.json files")
    s_rr.add_argument("-o", "--out-md", default="", help="Output Markdown report path")
    s_rr.add_argument("--json", dest="out_json", default="", help="Optional JSON report path")
    s_rr.set_defaults(func=cmd_repo_report)

    args = p.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
