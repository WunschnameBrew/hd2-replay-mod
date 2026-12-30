#!/usr/bin/env python3
"""Pure-Python in-game HD2 replay patch_N builder.

Combines:
  1. Seamless tiled GPU bare-terrain heightmap (default 3x3 tiles of 255x255 -> 763x763, 1.78m/vert)
  2. Color-accurate per-tile planet ground textures (default 3x3 x 1024x1024 -> 3072x3072)
  3. All real native HD2 buildings, rocks, props, Helldivers, and enemies from the target .hd2r

Pure Python 3 stdlib, plain ASCII only. Zero external executables / zero required pip deps.
Self-contained; depends only on sibling build_replay_pack.py and unit_filters.py.
"""

import argparse
import array
import hashlib
import math
import os
import struct
import sys
import time
import zlib

try:
    import numpy as np
except ImportError:
    np = None

try:
    from PIL import Image as _PIL_Image
except ImportError:
    _PIL_Image = None

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import build_replay_pack as brp  # noqa: E402

USE_FAST_LIBS = (np is not None)
_TERRAIN_VERT_DTYPE = (
    np.dtype([
        ("x", "<f4"), ("y", "<f4"), ("z", "<f4"), ("n", "<u4"),
        ("u0", "<f2"), ("v0", "<f2"), ("u1", "<f2"), ("v1", "<f2"),
    ])
    if np is not None else None
)

TERRAIN_MESH_UNIT_ID = 0x469668DE0855E413        # core/units/primitives/plane_primitive
BASE_MAT_ID = 0x29DDDE373C760D73                 # matte default material on plane_primitive
MAT_COLOR_MAP_SLOT = 0xE1D19C8F                  # ThinHash("color_map")
MAT_USE_COLOR_MAP_ID = 0x20E8D5E1                # ThinHash("use_color_map")
MAT_BASE_COLOR_ID = 0xCB577B8F                   # ThinHash("base_color")
UNIT_MAT_HASH_OFF = 1256                         # material hash offset in plane_primitive (ml_off=1248 + 8)
TEX_TEMPLATE_ID = 0x49363002B6A4BE07             # legacy ref (unused; header built explicitly)
TEX_TEMPLATE_FALLBACK_ID = 0x3AA72086426BFC3C    # legacy ref (unused; header built explicitly)
BLOAT_STATIC_HASHES = {
    0xABE96764D020CB9A,  # content/art_shared/skydome/planets/isosphere_planet (15 MB skybox)
    0x24C8EAF5C4695696,  # content/fac_helldivers/hellpod/hellpod_lid/hellpod_lid (21 MB lid GG)
}

MAT_TERRAIN_NAME = "custom/hd2_replay_terrain_mat"
TEX_TERRAIN_NAME = "custom/hd2_replay_terrain_color"
MAT_TERRAIN_ID = brp.resource_hash(MAT_TERRAIN_NAME)
TEX_TERRAIN_ID = brp.resource_hash(TEX_TERRAIN_NAME)

SRGB_LUT = [min(255, int(round(((i / 255.0) ** (1.0 / 2.2)) * 255.0))) for i in range(256)]
SRGB_LUT_NP = np.array(SRGB_LUT, dtype=np.uint8) if np is not None else None


def _use_np():
    return USE_FAST_LIBS and (np is not None)


def encode_cartesian_normal(nx, ny, nz):
    """Encode unit normal into Stingray R10G10B10A2_UNORM Cartesian layout (n * 0.5 + 0.5)."""
    length = math.sqrt(nx * nx + ny * ny + nz * nz)
    if length < 1e-8:
        nx, ny, nz = 0.0, 1.0, 0.0
    else:
        nx, ny, nz = nx / length, ny / length, nz / length
    r10 = max(0, min(1023, int(round((nx * 0.5 + 0.5) * 1023.0))))
    g10 = max(0, min(1023, int(round((ny * 0.5 + 0.5) * 1023.0))))
    b10 = max(0, min(1023, int(round((nz * 0.5 + 0.5) * 1023.0))))
    return r10 | (g10 << 10) | (b10 << 20)


def write_png_rgba(path, w, h, rgba):
    """Write RGBA8 bytes to a PNG file (uses Pillow if active, else pure Python zlib)."""
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    if _PIL_Image is not None and USE_FAST_LIBS:
        _PIL_Image.frombytes("RGBA", (w, h), bytes(rgba)).save(path, format="PNG")
        return

    def chunk(tag, payload):
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    stride = w * 4
    raw = bytearray((stride + 1) * h)
    for y in range(h):
        dst = y * (stride + 1)
        raw[dst] = 0
        src = y * stride
        raw[dst + 1:dst + 1 + stride] = rgba[src:src + stride]
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def make_rgba8_texture_header(w, h, num_mips=1, dxgi=29):
    """Build 340B Stingray RGBA8/SRGB texture header (all mips in DataGPU, arraySize=1)."""
    head = struct.pack("<III", 0, 0, 0xFFFFFFFF) + b"\x00" * 180
    if num_mips > 1:
        flags = 0x2100F   # DDSD_CAPS | HEIGHT | WIDTH | PITCH | PIXELFORMAT | MIPMAPCOUNT
        caps = 0x401008   # DDSCAPS_TEXTURE | DDSCAPS_COMPLEX | DDSCAPS_MIPMAP
    else:
        flags = 0x100F
        caps = 0x1000
    dds = b"DDS " + struct.pack("<7I", 124, flags, h, w, w * 4, 0, num_mips) + b"\x00" * 44
    dds += struct.pack("<2I4s5I", 32, 4, b"DX10", 0, 0, 0, 0, 0)
    dds += struct.pack("<5I", caps, 0, 0, 0, 0)
    dds += struct.pack("<5I", dxgi, 3, 0, 1, 0)
    assert len(head) + len(dds) == 340
    return head + dds


def load_depth_dds(path):
    with open(path, "rb") as f:
        hdr = f.read(148)
        if len(hdr) < 148 or hdr[:4] != b"DDS ":
            raise ValueError(f"Not a DDS file: {path}")
        h, w = struct.unpack_from("<II", hdr, 12)
        if hdr[84:88] != b"DX10":
            raise ValueError(f"Expected DX10 header: {path}")
        dxgi = struct.unpack_from("<I", hdr, 128)[0]
        if dxgi != 41:
            raise ValueError(f"Expected R32_FLOAT (41), got {dxgi}: {path}")
        raw = f.read(w * h * 4)
    if len(raw) < w * h * 4:
        raise ValueError(f"Truncated depth DDS: {path}")
    if _use_np():
        return w, h, np.frombuffer(raw, dtype="<f4", count=w * h).reshape(h, w).copy()
    arr = array.array("f")
    arr.frombytes(raw)
    if sys.byteorder != "little":
        arr.byteswap()
    return w, h, arr


def load_rgba_dds(path):
    with open(path, "rb") as f:
        hdr = f.read(148)
        if len(hdr) < 148 or hdr[:4] != b"DDS ":
            raise ValueError(f"Not a DDS file: {path}")
        h, w = struct.unpack_from("<II", hdr, 12)
        if hdr[84:88] != b"DX10":
            raise ValueError(f"Expected DX10 header: {path}")
        dxgi = struct.unpack_from("<I", hdr, 128)[0]
        if dxgi != 28:
            raise ValueError(f"Expected RGBA8 (28), got {dxgi}: {path}")
        raw = f.read(w * h * 4)
    if len(raw) < w * h * 4:
        raise ValueError(f"Truncated RGBA DDS: {path}")
    if _use_np():
        return w, h, np.frombuffer(raw, dtype=np.uint8, count=w * h * 4).reshape(h, w, 4).copy()
    return w, h, raw


def _parse_shot_meta(path, dump_dir, depth_fmt, gb0_fmt, vfov_col):
    shots = {}
    with open(path, "r", encoding="ascii") as f:
        for line in f:
            line = line.strip()
            if not line.startswith("SHOT|"):
                continue
            p = line.split("|")
            if len(p) < 21:
                continue
            name = p[1]
            dp = os.path.join(dump_dir, depth_fmt.format(name=name))
            gp = os.path.join(dump_dir, gb0_fmt.format(name=name))
            if not (os.path.exists(dp) and os.path.exists(gp)):
                continue
            shots[name] = {
                "name": name,
                "ax": float(p[2]), "ay": float(p[3]), "az": float(p[4]),
                "vfov": float(p[vfov_col]),
                "drx": float(p[17]), "dry": float(p[18]), "drz": float(p[19]),
                "bare": int(p[20]),
                "depth_path": dp,
                "gb0_path": gp,
            }
    return shots


def load_latest_terrain_capture(dump_dir):
    cands = []
    tp = os.path.join(dump_dir, "terrain_meta.txt")
    lp = os.path.join(dump_dir, "lidar_meta.txt")
    dp = os.path.join(dump_dir, "depth_meta.txt")
    if os.path.isfile(tp):
        cands.append((os.path.getmtime(tp), "terrain", tp))
    if os.path.isfile(lp):
        cands.append((os.path.getmtime(lp), "lidar", lp))
    if os.path.isfile(dp):
        cands.append((os.path.getmtime(dp), "depth", dp))
    if not cands:
        raise FileNotFoundError(f"No terrain_meta.txt, lidar_meta.txt, or depth_meta.txt in {dump_dir}")
    cands.sort(reverse=True)
    for _, kind, mpath in cands:
        if kind == "terrain":
            shots = _parse_shot_meta(mpath, dump_dir, "terrain_{name}_depth.dds", "terrain_{name}_gb0.dds", 14)
        elif kind == "lidar":
            shots = _parse_shot_meta(mpath, dump_dir, "lidar_{name}_depth.dds", "lidar_{name}_gb0.dds", 14)
        else:
            shots = _parse_shot_meta(mpath, dump_dir, "depth_{name}.dds", "rgb_{name}.dds", 12)
        if not shots:
            continue
        if kind == "terrain":
            bare_shots = sorted((s for s in shots.values() if s["bare"] == 1), key=lambda s: s["az"])
            if bare_shots:
                bare_key = "top_bare" if "top_bare" in shots else bare_shots[-1]["name"]
                height_order = [s["name"] for s in bare_shots]
                color_order = list(height_order)
                if "top_full" in shots and "top_full" not in color_order:
                    color_order.append("top_full")
            elif "top_full" in shots:
                bare_key = "top_full"
                height_order = ["top_full"]
                color_order = ["top_full"]
            else:
                continue
        elif kind == "lidar":
            bare_key = "top_bare" if "top_bare" in shots else ("top_full" if "top_full" in shots else None)
            height_order = [k for k in ("local_top_bare", bare_key) if k and k in shots]
            if bare_key and bare_key not in height_order:
                height_order.append(bare_key)
            color_order = [k for k in ("local_top", "top_full", "top_bare") if k in shots]
        else:
            bare_key = "bare_high" if "bare_high" in shots else ("full_high" if "full_high" in shots else None)
            height_order = [bare_key] if bare_key else []
            color_order = [k for k in ("full_low", "full_high", "bare_high") if k in shots]
        if bare_key and height_order and color_order:
            return kind, mpath, bare_key, height_order, color_order, shots
    raise RuntimeError(f"No usable depth+gbuffer0 DDS shot pairs found in {dump_dir}")


def _bilinear_valid_depth(w, h, vals, fx, fy, az, min_z, max_z):
    x0 = int(math.floor(fx))
    y0 = int(math.floor(fy))
    x1 = x0 + 1 if x0 + 1 < w else w - 1
    y1 = y0 + 1 if y0 + 1 < h else h - 1
    tx = fx - x0
    ty = fy - y0
    is_nd = (np is not None and isinstance(vals, np.ndarray) and vals.ndim == 2)
    dsum = 0.0
    wsum = 0.0
    for xx, yy, wt in (
        (x0, y0, (1.0 - tx) * (1.0 - ty)),
        (x1, y0, tx * (1.0 - ty)),
        (x0, y1, (1.0 - tx) * ty),
        (x1, y1, tx * ty),
    ):
        if wt <= 0.0:
            continue
        d = float(vals[yy, xx]) if is_nd else vals[yy * w + xx]
        if 1.0 < d < 60000.0:
            z = az - d
            if min_z <= z <= max_z:
                dsum += d * wt
                wsum += wt
    return (dsum / wsum) if wsum > 0.0 else None


def sample_topdown_z(shot, w, h, vals, wx, wy, min_z, max_z):
    tan_y = math.tan(shot["vfov"] * 0.5)
    tan_x = tan_y * (w / h)
    ax, ay, az = shot["ax"], shot["ay"], shot["az"]
    d_est = max(1.0, az - shot["drz"])
    for _ in range(5):
        ndc_x = (wx - ax) / (d_est * tan_x)
        ndc_y = (wy - ay) / (d_est * tan_y)
        fx = (ndc_x + 1.0) * 0.5 * w - 0.5
        fy = (1.0 - ndc_y) * 0.5 * h - 0.5
        if fx < 0.0 or fy < 0.0 or fx > w - 1 or fy > h - 1:
            return None
        d_new = _bilinear_valid_depth(w, h, vals, fx, fy, az, min_z, max_z)
        if d_new is None:
            return None
        d_est = d_new
    return az - d_est


def _build_bare_height_grid_np(bare_shot, height_entries, grid_n, radius, cx=0.0, cy=0.0):
    drz = bare_shot["drz"]
    max_z = drz + 180.0
    min_z = drz - 250.0
    step = (2.0 * radius) / (grid_n - 1)
    x_coords = np.linspace(cx - radius, cx + radius, grid_n, dtype=np.float64)
    y_coords = np.linspace(cy - radius, cy + radius, grid_n, dtype=np.float64)
    wx2, wy2 = np.meshgrid(x_coords, y_coords, indexing="xy")
    z_best = np.full((grid_n, grid_n), np.inf, dtype=np.float64)

    for shot, dw, dh, dvals in height_entries:
        d2d = dvals if (isinstance(dvals, np.ndarray) and dvals.ndim == 2) else np.asarray(dvals, dtype=np.float32).reshape(dh, dw)
        tan_y = math.tan(shot["vfov"] * 0.5)
        tan_x = tan_y * (dw / dh)
        ax, ay, az = shot["ax"], shot["ay"], shot["az"]
        max_d = max(100.0, az - min_z)
        hx = max_d * tan_x + 15.0
        hy = max_d * tan_y + 15.0
        mask = (wx2 >= ax - hx) & (wx2 <= ax + hx) & (wy2 >= ay - hy) & (wy2 <= ay + hy)
        if not mask.any():
            continue

        wx_m = wx2[mask]
        wy_m = wy2[mask]
        cx_off = 0.5 * dw - 0.5
        cy_off = 0.5 * dh - 0.5
        sx = 0.5 * dw / tan_x
        sy = 0.5 * dh / tan_y
        wm1 = dw - 1
        hm1 = dh - 1
        d_est = np.full(wx_m.shape, max(1.0, az - drz), dtype=np.float64)
        ok = np.ones(wx_m.shape, dtype=bool)

        for _ in range(5):
            idx_ok = np.nonzero(ok)[0]
            if idx_ok.size == 0:
                break
            inv_d = 1.0 / d_est[idx_ok]
            fx = (wx_m[idx_ok] - ax) * sx * inv_d + cx_off
            fy = cy_off - (wy_m[idx_ok] - ay) * sy * inv_d
            inb = (fx >= 0.0) & (fy >= 0.0) & (fx <= wm1) & (fy <= hm1)
            if not inb.all():
                ok[idx_ok[~inb]] = False
            sub = idx_ok[inb]
            if sub.size == 0:
                break
            fx_s = fx[inb]
            fy_s = fy[inb]
            x0 = np.floor(fx_s).astype(np.int32)
            y0 = np.floor(fy_s).astype(np.int32)
            x1 = np.minimum(x0 + 1, wm1)
            y1 = np.minimum(y0 + 1, hm1)
            tx = fx_s - x0
            ty = fy_s - y0
            om_tx = 1.0 - tx
            om_ty = 1.0 - ty

            dsum = np.zeros(sub.size, dtype=np.float64)
            wsum = np.zeros(sub.size, dtype=np.float64)
            for yy, xx, wt in (
                (y0, x0, om_tx * om_ty),
                (y0, x1, tx * om_ty),
                (y1, x0, om_tx * ty),
                (y1, x1, tx * ty),
            ):
                dv = d2d[yy, xx].astype(np.float64)
                zv = az - dv
                v = (wt > 0.0) & (dv > 1.0) & (dv < 60000.0) & (zv >= min_z) & (zv <= max_z)
                if v.any():
                    dsum += np.where(v, dv * wt, 0.0)
                    wsum += np.where(v, wt, 0.0)

            good = wsum > 0.0
            if good.any():
                d_est[sub[good]] = dsum[good] / wsum[good]
            if not good.all():
                ok[sub[~good]] = False

        if ok.any():
            z_sub = np.where(ok, az - d_est, np.inf)
            z_best[mask] = np.minimum(z_best[mask], z_sub)

    valid_mask = np.isfinite(z_best)
    hits = int(valid_mask.sum())
    z_ocean = drz - 60.0
    if hits > 0:
        bins, counts = np.unique(np.rint(z_best[valid_mask] * 2.0).astype(np.int64), return_counts=True)
        oc_mask = (bins * 0.5 < drz - 3.0) & (counts > hits * 0.04)
        if oc_mask.any():
            best_i = int(np.argmax(counts[oc_mask]))
            z_ocean = float(bins[oc_mask][best_i]) * 0.5

    filled = np.where(valid_mask, z_best, z_ocean)
    missing = np.argwhere(~valid_mask)
    repaired = int(len(missing))
    for gy_n, gx_n in missing:
        gy = int(gy_n)
        gx = int(gx_n)
        vals_n = []
        for r in (1, 2, 4, 8, 16):
            for dy in range(-r, r + 1, r):
                yy = gy + dy
                if yy < 0 or yy >= grid_n:
                    continue
                for dx in range(-r, r + 1, r):
                    if dx == 0 and dy == 0:
                        continue
                    xx = gx + dx
                    if xx < 0 or xx >= grid_n:
                        continue
                    if valid_mask[yy, xx]:
                        vals_n.append(float(z_best[yy, xx]))
            if vals_n:
                break
        if vals_n:
            vals_n.sort()
            filled[gy, gx] = vals_n[len(vals_n) // 2]

    return filled.ravel(), z_ocean, step, hits, repaired


def build_bare_height_grid(bare_shot, height_entries, grid_n, radius, cx=0.0, cy=0.0):
    if _use_np():
        return _build_bare_height_grid_np(bare_shot, height_entries, grid_n, radius, cx=cx, cy=cy)
    drz = bare_shot["drz"]
    max_z = drz + 180.0
    min_z = drz - 250.0
    grid = [None] * (grid_n * grid_n)
    step = (2.0 * radius) / (grid_n - 1)
    ox = cx - radius
    oy = cy - radius
    hist_bins = {}
    hits = 0

    # Precompute generous world-XY bounds + projection constants per shot.
    prep = []
    for shot, dw, dh, dvals in height_entries:
        tan_y = math.tan(shot["vfov"] * 0.5)
        tan_x = tan_y * (dw / dh)
        ax, ay, az = shot["ax"], shot["ay"], shot["az"]
        max_d = max(100.0, az - min_z)
        hx = max_d * tan_x + 15.0
        hy = max_d * tan_y + 15.0
        prep.append((
            shot, dw, dh, dvals, ax, ay, az,
            ax - hx, ax + hx, ay - hy, ay + hy,
            0.5 * dw - 0.5, 0.5 * dh - 0.5,
            0.5 * dw / tan_x, 0.5 * dh / tan_y,
            max(1.0, az - drz), dw - 1, dh - 1,
        ))

    for gy in range(grid_n):
        wy = oy + gy * step
        row = gy * grid_n
        row_cands = [p for p in prep if p[9] <= wy <= p[10]]
        for gx in range(grid_n):
            wx = ox + gx * step
            # Evaluate all covering shots and take min-Z to reject perspective cliff occlusion.
            z_best = None
            for shot, dw, dh, dvals, ax, ay, az, x0b, x1b, _, _, cx_off, cy_off, sx, sy, d_init, wm1, hm1 in row_cands:
                if not (x0b <= wx <= x1b):
                    continue
                d_est = d_init
                ok = True
                for _ in range(5):
                    inv_d = 1.0 / d_est
                    fx = (wx - ax) * sx * inv_d + cx_off
                    fy = cy_off - (wy - ay) * sy * inv_d
                    if fx < 0.0 or fy < 0.0 or fx > wm1 or fy > hm1:
                        ok = False
                        break
                    d_new = _bilinear_valid_depth(dw, dh, dvals, fx, fy, az, min_z, max_z)
                    if d_new is None:
                        ok = False
                        break
                    d_est = d_new
                if ok:
                    z_cand = az - d_est
                    if z_best is None or z_cand < z_best:
                        z_best = z_cand
            if z_best is not None:
                grid[row + gx] = z_best
                hits += 1
                b = int(round(z_best * 2.0))
                hist_bins[b] = hist_bins.get(b, 0) + 1

    z_ocean = drz - 60.0
    if hits > 0:
        best_b, best_c = None, 0
        for b, c in hist_bins.items():
            bz = b * 0.5
            if bz < drz - 3.0 and c > best_c:
                best_b, best_c = b, c
        if best_b is not None and best_c > hits * 0.04:
            z_ocean = best_b * 0.5

    # Ring-median hole repair so corners/edges stay watertight.
    filled = list(grid)
    repaired = 0
    for gy in range(grid_n):
        row = gy * grid_n
        for gx in range(grid_n):
            if grid[row + gx] is not None:
                continue
            repaired += 1
            vals_n = []
            for r in (1, 2, 4, 8, 16):
                for dy in range(-r, r + 1, r):
                    yy = gy + dy
                    if yy < 0 or yy >= grid_n:
                        continue
                    r2 = yy * grid_n
                    for dx in range(-r, r + 1, r):
                        if dx == 0 and dy == 0:
                            continue
                        xx = gx + dx
                        if xx < 0 or xx >= grid_n:
                            continue
                        v = grid[r2 + xx]
                        if v is not None:
                            vals_n.append(v)
                if vals_n:
                    break
            if vals_n:
                vals_n.sort()
                filled[row + gx] = vals_n[len(vals_n) // 2]
            else:
                filled[row + gx] = z_ocean

    return filled, z_ocean, step, hits, repaired


def apply_terrain_inset(z_grid, grid_n, step, z_ocean=None, z_offset=-0.18, slope_inset=0.35):
    """Lower terrain slightly and inset steep slopes so real 3D rocks stay cleanly in front."""
    if _use_np():
        z2 = np.asarray(z_grid, dtype=np.float64).reshape(grid_n, grid_n)
        if z_offset == 0.0 and slope_inset == 0.0:
            return z2.ravel().copy()
        extra = 0.0
        if slope_inset > 0.0:
            inv_step = 1.0 / step
            inv_2step = 0.5 / step
            dzdx = np.empty_like(z2)
            dzdx[:, 0] = (z2[:, 1] - z2[:, 0]) * inv_step
            dzdx[:, -1] = (z2[:, -1] - z2[:, -2]) * inv_step
            if grid_n > 2:
                dzdx[:, 1:-1] = (z2[:, 2:] - z2[:, :-2]) * inv_2step
            dzdy = np.empty_like(z2)
            dzdy[0, :] = (z2[1, :] - z2[0, :]) * inv_step
            dzdy[-1, :] = (z2[-1, :] - z2[-2, :]) * inv_step
            if grid_n > 2:
                dzdy[1:-1, :] = (z2[2:, :] - z2[:-2, :]) * inv_2step
            grad = np.hypot(dzdx, dzdy)
            extra = np.where(grad > 0.5, np.minimum(0.9, (grad - 0.5) * slope_inset), 0.0)
        out = z2 + z_offset - extra
        if z_ocean is not None:
            out = np.where(z2 <= z_ocean + 0.30, z2, out)
        return out.ravel()

    if z_offset == 0.0 and slope_inset == 0.0:
        return list(z_grid)
    out = list(z_grid)
    gm1 = grid_n - 1
    inv_step = 1.0 / step
    inv_2step = 0.5 / step
    z_oc_thresh = (z_ocean + 0.30) if z_ocean is not None else None

    for gy in range(grid_n):
        row = gy * grid_n
        y_prev = (gy - 1 if gy > 0 else 0) * grid_n
        y_next = (gy + 1 if gy < gm1 else gm1) * grid_n
        inv_dy = inv_step if (gy == 0 or gy == gm1) else inv_2step
        for gx in range(grid_n):
            idx = row + gx
            zc = z_grid[idx]
            if z_oc_thresh is not None and zc <= z_oc_thresh:
                continue
            extra = 0.0
            if slope_inset > 0.0:
                x_prev = gx - 1 if gx > 0 else 0
                x_next = gx + 1 if gx < gm1 else gm1
                inv_dx = inv_step if (gx == 0 or gx == gm1) else inv_2step
                dzdx = (z_grid[row + x_next] - z_grid[row + x_prev]) * inv_dx
                dzdy = (z_grid[y_next + gx] - z_grid[y_prev + gx]) * inv_dy
                grad = math.hypot(dzdx, dzdy)
                if grad > 0.5:
                    extra = min(0.9, (grad - 0.5) * slope_inset)
            out[idx] = zc + z_offset - extra
    return out


def sample_grid_bilinear(grid, grid_n, radius, wx, wy):
    span = 2.0 * radius
    fx = ((wx + radius) / span) * (grid_n - 1)
    fy = ((wy + radius) / span) * (grid_n - 1)
    gm1 = grid_n - 1
    x0 = max(0, min(gm1, int(fx)))
    y0 = max(0, min(gm1, int(fy)))
    x1 = x0 + 1 if x0 < gm1 else gm1
    y1 = y0 + 1 if y0 < gm1 else gm1
    tx = max(0.0, min(1.0, fx - x0))
    ty = max(0.0, min(1.0, fy - y0))
    r0 = y0 * grid_n
    r1 = y1 * grid_n
    a = grid[r0 + x0] + (grid[r0 + x1] - grid[r0 + x0]) * tx
    b = grid[r1 + x0] + (grid[r1 + x1] - grid[r1 + x0]) * tx
    return a + (b - a) * ty


def _downsample_rgba_2x2(src, cur_w, cur_h):
    """2x2 box downsample on linear RGBA8 bytes."""
    nw = max(1, cur_w >> 1)
    nh = max(1, cur_h >> 1)
    if cur_w == 1 or cur_h == 1:
        return bytearray(src[:nw * nh * 4]), nw, nh
    dst = bytearray(nw * nh * 4)
    row_stride = cur_w * 4
    out_i = 0
    for y in range(nh):
        r0 = (y * 2) * row_stride
        r1 = r0 + row_stride
        for x in range(nw):
            p00 = r0 + x * 8
            p10 = p00 + 4
            p01 = r1 + x * 8
            p11 = p01 + 4
            dst[out_i] = (src[p00] + src[p10] + src[p01] + src[p11] + 2) >> 2
            dst[out_i + 1] = (src[p00 + 1] + src[p10 + 1] + src[p01 + 1] + src[p11 + 1] + 2) >> 2
            dst[out_i + 2] = (src[p00 + 2] + src[p10 + 2] + src[p01 + 2] + src[p11 + 2] + 2) >> 2
            dst[out_i + 3] = (src[p00 + 3] + src[p10 + 3] + src[p01 + 3] + src[p11 + 3] + 2) >> 2
            out_i += 4
    return dst, nw, nh


def _build_terrain_rgba_bounds_np(
    tex_size, x_min, x_max, y_min, y_max, radius, z_grid, grid_n, color_entries,
    z_ocean=None, color_space="linear", use_mips=False, cx=0.0, cy=0.0
):
    z2 = np.asarray(z_grid, dtype=np.float64).reshape(grid_n, grid_n)
    inv_span_x = (x_max - x_min) / (tex_size - 1)
    inv_span_y = (y_max - y_min) / (tex_size - 1)
    gm1 = grid_n - 1
    grid_scale = gm1 / (2.0 * radius)
    ox = cx - radius
    oy = cy - radius

    wx_1d = x_min + np.arange(tex_size, dtype=np.float64) * inv_span_x
    wy_1d = y_max - np.arange(tex_size, dtype=np.float64) * inv_span_y

    fx_g = (wx_1d - ox) * grid_scale
    gx0 = np.clip(np.floor(fx_g).astype(np.int32), 0, gm1)
    gx1 = np.minimum(gx0 + 1, gm1)
    gtx = np.clip(fx_g - gx0, 0.0, 1.0)[None, :]

    fy_g = (wy_1d - oy) * grid_scale
    gy0 = np.clip(np.floor(fy_g).astype(np.int32), 0, gm1)
    gy1 = np.minimum(gy0 + 1, gm1)
    gty = np.clip(fy_g - gy0, 0.0, 1.0)[:, None]

    za = z2[gy0[:, None], gx0[None, :]] + (z2[gy0[:, None], gx1[None, :]] - z2[gy0[:, None], gx0[None, :]]) * gtx
    zb = z2[gy1[:, None], gx0[None, :]] + (z2[gy1[:, None], gx1[None, :]] - z2[gy1[:, None], gx0[None, :]]) * gtx
    wz_all = (za + (zb - za) * gty).ravel()
    wx_all = np.broadcast_to(wx_1d[None, :], (tex_size, tex_size)).ravel()
    wy_all = np.broadcast_to(wy_1d[:, None], (tex_size, tex_size)).ravel()

    prep_entries = []
    for shot, w, h, tan_x, tan_y, depth, gb0 in color_entries:
        ax, ay, az = shot["ax"], shot["ay"], shot["az"]
        max_d = max(100.0, az - (shot["drz"] - 250.0))
        hx = max_d * tan_x + 25.0
        hy = max_d * tan_y + 25.0
        if ax + hx < x_min or ax - hx > x_max or ay + hy < y_min or ay - hy > y_max:
            continue
        d2d = depth if (isinstance(depth, np.ndarray) and depth.ndim == 2) else np.asarray(depth, dtype=np.float32).reshape(h, w)
        gb3d = gb0 if (isinstance(gb0, np.ndarray) and gb0.ndim == 3) else np.frombuffer(gb0, dtype=np.uint8).reshape(h, w, 4)
        prep_entries.append((
            ax, ay, az,
            w - 1, h - 1,
            0.5 * w - 0.5, 0.5 * h - 0.5,
            0.5 * w / tan_x, 0.5 * h / tan_y,
            d2d, gb3d,
        ))

    n_pix = tex_size * tex_size
    rgb = np.empty((n_pix, 3), dtype=np.uint8)
    rgb[:, 0] = 15
    rgb[:, 1] = 16
    rgb[:, 2] = 19
    found = np.zeros(n_pix, dtype=bool)

    for gate in (3.0, 15.0):
        neg_gate = -gate
        if found.all():
            break
        for ax, ay, az, wm1, hm1, cx_off, cy_off, sx, sy, d2d, gb3d in prep_entries:
            rem = np.nonzero(~found)[0]
            if rem.size == 0:
                break
            d = az - wz_all[rem]
            d_ok = d > 1.0
            if not d_ok.any():
                continue
            sub = rem[d_ok]
            d = d[d_ok]
            inv_d = 1.0 / d
            fx = (wx_all[sub] - ax) * sx * inv_d + cx_off
            fy = cy_off - (wy_all[sub] - ay) * sy * inv_d
            inb = (fx >= -0.5) & (fx <= wm1 + 0.5) & (fy >= -0.5) & (fy <= hm1 + 0.5)
            if not inb.any():
                continue
            sub = sub[inb]
            fx = fx[inb]
            fy = fy[inb]
            d = d[inb]

            x0 = np.clip(np.floor(fx).astype(np.int32), 0, wm1)
            y0 = np.clip(np.floor(fy).astype(np.int32), 0, hm1)
            x1 = np.minimum(x0 + 1, wm1)
            y1 = np.minimum(y0 + 1, hm1)
            uf = np.clip(fx - x0, 0.0, 1.0)
            vf = np.clip(fy - y0, 0.0, 1.0)
            om_u = 1.0 - uf
            om_v = 1.0 - vf

            t10 = (x1 != x0)
            t01 = (y1 != y0)
            r_acc = np.zeros(sub.size, dtype=np.float64)
            g_acc = np.zeros(sub.size, dtype=np.float64)
            b_acc = np.zeros(sub.size, dtype=np.float64)
            wsum = np.zeros(sub.size, dtype=np.float64)

            for yy, xx, wt in (
                (y0, x0, om_u * om_v),
                (y0, x1, np.where(t10, uf * om_v, 0.0)),
                (y1, x0, np.where(t01, om_u * vf, 0.0)),
                (y1, x1, np.where(t10 & t01, uf * vf, 0.0)),
            ):
                dh = d2d[yy, xx].astype(np.float64)
                diff = dh - d
                v = (wt > 0.0) & (dh > 1.0) & (dh < 60000.0) & (diff > neg_gate) & (diff < gate)
                if v.any():
                    w_v = np.where(v, wt, 0.0)
                    px = gb3d[yy, xx]
                    r_acc += px[:, 2] * w_v
                    g_acc += px[:, 1] * w_v
                    b_acc += px[:, 0] * w_v
                    wsum += w_v

            hit = wsum > 0.0
            if hit.any():
                inv_w = 1.0 / wsum[hit]
                hs = sub[hit]
                rgb[hs, 0] = np.clip(np.floor(r_acc[hit] * inv_w + 0.5), 0, 255).astype(np.uint8)
                rgb[hs, 1] = np.clip(np.floor(g_acc[hit] * inv_w + 0.5), 0, 255).astype(np.uint8)
                rgb[hs, 2] = np.clip(np.floor(b_acc[hit] * inv_w + 0.5), 0, 255).astype(np.uint8)
                found[hs] = True

    if z_ocean is not None:
        oc = wz_all <= (z_ocean + 0.30)
        if oc.any():
            rgb[oc, 0] = (rgb[oc, 0].astype(np.float64) * 0.30 + 4.0 * 0.70).astype(np.uint8)
            rgb[oc, 1] = (rgb[oc, 1].astype(np.float64) * 0.30 + 7.0 * 0.70).astype(np.uint8)
            rgb[oc, 2] = (rgb[oc, 2].astype(np.float64) * 0.30 + 10.0 * 0.70).astype(np.uint8)

    top_rgba = np.empty((tex_size, tex_size, 4), dtype=np.uint8)
    top_rgba[..., :3] = rgb.reshape(tex_size, tex_size, 3)
    top_rgba[..., 3] = 255
    preview_srgb = SRGB_LUT_NP[top_rgba].tobytes()

    if color_space == "linear":
        dxgi = 28
        encode_srgb = False
    elif color_space == "raw_srgb28":
        dxgi = 28
        encode_srgb = True
    else:
        dxgi = 29
        encode_srgb = True

    num_mips = (int(math.log2(tex_size)) + 1) if use_mips else 1
    gpu_mips = bytearray()
    cur_arr = top_rgba
    for level in range(num_mips):
        if encode_srgb:
            if level == 0:
                gpu_mips.extend(preview_srgb)
            else:
                gpu_mips.extend(SRGB_LUT_NP[cur_arr].tobytes())
        else:
            gpu_mips.extend(cur_arr.tobytes())
        if level + 1 < num_mips:
            ch, cw = cur_arr.shape[:2]
            if cw == 1 or ch == 1:
                nw = max(1, cw >> 1)
                nh = max(1, ch >> 1)
                cur_arr = cur_arr[:nh, :nw]
            else:
                cur_arr = (
                    (
                        cur_arr[0::2, 0::2].astype(np.uint16)
                        + cur_arr[0::2, 1::2]
                        + cur_arr[1::2, 0::2]
                        + cur_arr[1::2, 1::2]
                        + 2
                    ) >> 2
                ).astype(np.uint8)

    return bytes(gpu_mips), num_mips, dxgi, preview_srgb


def build_terrain_rgba_bounds(
    tex_size, x_min, x_max, y_min, y_max, radius, z_grid, grid_n, color_entries,
    z_ocean=None, color_space="linear", use_mips=False, cx=0.0, cy=0.0
):
    """Sample gbuffer0 linear BGRA into RGBA8 buffer for world rectangle [x_min..x_max, y_min..y_max].

    Row 0 = North (wy = y_max, v=0); Row tex_size-1 = South (wy = y_min, v=1).
    """
    if _use_np():
        return _build_terrain_rgba_bounds_np(
            tex_size, x_min, x_max, y_min, y_max, radius, z_grid, grid_n, color_entries,
            z_ocean=z_ocean, color_space=color_space, use_mips=use_mips, cx=cx, cy=cy,
        )
    top_linear = bytearray(tex_size * tex_size * 4)
    inv_span_x = (x_max - x_min) / (tex_size - 1)
    inv_span_y = (y_max - y_min) / (tex_size - 1)
    gm1 = grid_n - 1
    grid_scale = gm1 / (2.0 * radius)
    ox = cx - radius
    oy = cy - radius

    prep_entries = []
    for shot, w, h, tan_x, tan_y, depth, gb0 in color_entries:
        ax, ay, az = shot["ax"], shot["ay"], shot["az"]
        max_d = max(100.0, az - (shot["drz"] - 250.0))
        hx = max_d * tan_x + 25.0
        hy = max_d * tan_y + 25.0
        if ax + hx < x_min or ax - hx > x_max or ay + hy < y_min or ay - hy > y_max:
            continue
        prep_entries.append((
            ax, ay, az,
            w, h, w - 1, h - 1,
            0.5 * w - 0.5, 0.5 * h - 0.5,
            0.5 * w / tan_x, 0.5 * h / tan_y,
            depth, gb0,
        ))

    z_oc_thresh = (z_ocean + 0.30) if z_ocean is not None else None
    oi = 0
    for ty in range(tex_size):
        wy = y_max - ty * inv_span_y
        fy_g = (wy - oy) * grid_scale
        gy0 = int(fy_g)
        if gy0 < 0:
            gy0 = 0
        elif gy0 > gm1:
            gy0 = gm1
        gy1 = gy0 + 1 if gy0 < gm1 else gm1
        gty = fy_g - gy0
        if gty < 0.0:
            gty = 0.0
        elif gty > 1.0:
            gty = 1.0
        r0 = gy0 * grid_n
        r1 = gy1 * grid_n

        for tx in range(tex_size):
            wx = x_min + tx * inv_span_x
            fx_g = (wx - ox) * grid_scale
            gx0 = int(fx_g)
            if gx0 < 0:
                gx0 = 0
            elif gx0 > gm1:
                gx0 = gm1
            gx1 = gx0 + 1 if gx0 < gm1 else gm1
            gtx = fx_g - gx0
            if gtx < 0.0:
                gtx = 0.0
            elif gtx > 1.0:
                gtx = 1.0
            za = z_grid[r0 + gx0] + (z_grid[r0 + gx1] - z_grid[r0 + gx0]) * gtx
            zb = z_grid[r1 + gx0] + (z_grid[r1 + gx1] - z_grid[r1 + gx0]) * gtx
            wz = za + (zb - za) * gty

            # Fallback dark rock/soil tone in linear space (~sRGB 70,72,78).
            r_lin, g_lin, b_lin = 15, 16, 19
            found_color = False
            for gate in (3.0, 15.0):
                neg_gate = -gate
                for ax, ay, az, w, h, wm1, hm1, cx_off, cy_off, sx, sy, depth, gb0 in prep_entries:
                    d = az - wz
                    if d <= 1.0:
                        continue
                    inv_d = 1.0 / d
                    fx = (wx - ax) * sx * inv_d + cx_off
                    fy = cy_off - (wy - ay) * sy * inv_d
                    if -0.5 <= fx <= wm1 + 0.5 and -0.5 <= fy <= hm1 + 0.5:
                        x0 = int(fx)
                        if x0 < 0:
                            x0 = 0
                        elif x0 > wm1:
                            x0 = wm1
                        y0 = int(fy)
                        if y0 < 0:
                            y0 = 0
                        elif y0 > hm1:
                            y0 = hm1
                        x1 = x0 + 1 if x0 < wm1 else wm1
                        y1 = y0 + 1 if y0 < hm1 else hm1
                        uf = fx - x0
                        if uf < 0.0:
                            uf = 0.0
                        elif uf > 1.0:
                            uf = 1.0
                        vf = fy - y0
                        if vf < 0.0:
                            vf = 0.0
                        elif vf > 1.0:
                            vf = 1.0
                        om_u = 1.0 - uf
                        om_v = 1.0 - vf

                        r_acc = 0.0
                        g_acc = 0.0
                        b_acc = 0.0
                        wsum = 0.0

                        idx = y0 * w + x0
                        wt = om_u * om_v
                        if wt > 0.0:
                            dh = depth[idx]
                            if 1.0 < dh < 60000.0 and neg_gate < (dh - d) < gate:
                                ci = idx * 4
                                r_acc += gb0[ci + 2] * wt
                                g_acc += gb0[ci + 1] * wt
                                b_acc += gb0[ci] * wt
                                wsum += wt

                        if x1 != x0:
                            idx10 = y0 * w + x1
                            wt = uf * om_v
                            if wt > 0.0:
                                dh = depth[idx10]
                                if 1.0 < dh < 60000.0 and neg_gate < (dh - d) < gate:
                                    ci = idx10 * 4
                                    r_acc += gb0[ci + 2] * wt
                                    g_acc += gb0[ci + 1] * wt
                                    b_acc += gb0[ci] * wt
                                    wsum += wt

                        if y1 != y0:
                            idx01 = y1 * w + x0
                            wt = om_u * vf
                            if wt > 0.0:
                                dh = depth[idx01]
                                if 1.0 < dh < 60000.0 and neg_gate < (dh - d) < gate:
                                    ci = idx01 * 4
                                    r_acc += gb0[ci + 2] * wt
                                    g_acc += gb0[ci + 1] * wt
                                    b_acc += gb0[ci] * wt
                                    wsum += wt

                        if x1 != x0 and y1 != y0:
                            idx11 = y1 * w + x1
                            wt = uf * vf
                            if wt > 0.0:
                                dh = depth[idx11]
                                if 1.0 < dh < 60000.0 and neg_gate < (dh - d) < gate:
                                    ci = idx11 * 4
                                    r_acc += gb0[ci + 2] * wt
                                    g_acc += gb0[ci + 1] * wt
                                    b_acc += gb0[ci] * wt
                                    wsum += wt

                        if wsum > 0.0:
                            inv_w = 1.0 / wsum
                            r_lin = int(r_acc * inv_w + 0.5)
                            g_lin = int(g_acc * inv_w + 0.5)
                            b_lin = int(b_acc * inv_w + 0.5)
                            found_color = True
                            break
                if found_color:
                    break

            if z_oc_thresh is not None and wz <= z_oc_thresh:
                r_lin = int(r_lin * 0.30 + 4 * 0.70)
                g_lin = int(g_lin * 0.30 + 7 * 0.70)
                b_lin = int(b_lin * 0.30 + 10 * 0.70)

            top_linear[oi] = r_lin
            top_linear[oi + 1] = g_lin
            top_linear[oi + 2] = b_lin
            top_linear[oi + 3] = 255
            oi += 4

    lut = SRGB_LUT
    preview_srgb = bytes(map(lut.__getitem__, top_linear))

    if color_space == "linear":
        dxgi = 28
        encode_srgb = False
    elif color_space == "raw_srgb28":
        dxgi = 28
        encode_srgb = True
    else:
        dxgi = 29
        encode_srgb = True

    num_mips = (int(math.log2(tex_size)) + 1) if use_mips else 1
    gpu_mips = bytearray()
    cur_buf = top_linear
    cur_w = tex_size
    cur_h = tex_size
    for level in range(num_mips):
        if encode_srgb:
            if level == 0:
                gpu_mips.extend(preview_srgb)
            else:
                gpu_mips.extend(map(lut.__getitem__, cur_buf))
        else:
            gpu_mips.extend(cur_buf)
        if level + 1 < num_mips:
            cur_buf, cur_w, cur_h = _downsample_rgba_2x2(cur_buf, cur_w, cur_h)

    return bytes(gpu_mips), num_mips, dxgi, preview_srgb


def patch_plane_primitive(dd, vbuf, ibuf, min_x, min_y, min_z, max_x, max_y, max_z, max_r2, nv, ni):
    """Patch core/units/primitives/plane_primitive (469668de0855e413) with custom buffers."""
    vsz = len(vbuf)
    io_off = brp.align_up(vsz, 16)
    isz = len(ibuf)
    g_data = bytes(vbuf) + (b"\x00" * (io_off - vsz)) + bytes(ibuf)

    base_u = dd.read_res(TERRAIN_MESH_UNIT_ID, brp.TYPE_UNIT, 0)
    if len(base_u) != 1280:
        raise RuntimeError(f"Unexpected plane_primitive size: {len(base_u)} (expected 1280)")
    ba = bytearray(base_u)
    struct.pack_into("<2I", ba, 976, nv, 24)
    struct.pack_into("<I", ba, 1016, ni)
    struct.pack_into("<4I", ba, 1040, 0, vsz, io_off, isz)
    struct.pack_into("<6f", ba, 1092, min_x, min_y, min_z, max_x, max_y, max_z)
    struct.pack_into("<f", ba, 1116, math.sqrt(max_r2))
    struct.pack_into("<6I", ba, 1216, 0, 0, nv, 0, ni, 0)
    return (bytes(ba), b"", g_data)


def build_terrain_rgba(tex_size, radius, z_grid, grid_n, color_entries, z_ocean=None, color_space="linear", use_mips=False):
    return build_terrain_rgba_bounds(
        tex_size, -radius, radius, -radius, radius, radius,
        z_grid, grid_n, color_entries, z_ocean=z_ocean,
        color_space=color_space, use_mips=use_mips,
    )


def _build_cloned_terrain_material(base_mat, tex_id):
    """Clone BASE_MAT_ID binding color_map -> tex_id with use_color_map=1.0 and white base_color."""
    mba = bytearray(base_mat)
    nt = struct.unpack_from("<I", mba, 64)[0]
    ns = struct.unpack_from("<I", mba, 104)[0]
    tex_keys_off = 136
    tex_vals_off = tex_keys_off + nt * 4
    set_off = tex_vals_off + nt * 8
    data_off = set_off + ns * 20
    if data_off > len(mba):
        raise RuntimeError(f"Unexpected base material layout: nt={nt} ns={ns} len={len(mba)}")

    found_cmap = False
    for i in range(nt):
        tk = struct.unpack_from("<I", mba, tex_keys_off + i * 4)[0]
        if tk == MAT_COLOR_MAP_SLOT:
            struct.pack_into("<Q", mba, tex_vals_off + i * 8, tex_id)
            found_cmap = True
            break
    if not found_cmap:
        raise RuntimeError("Missing color_map slot (0xe1d19c8f) in base material")

    found_use_cmap = False
    found_base_color = False
    for i in range(ns):
        _, _, sid, soff, _ = struct.unpack_from("<5I", mba, set_off + i * 20)
        if sid == MAT_USE_COLOR_MAP_ID and data_off + soff + 4 <= len(mba):
            struct.pack_into("<f", mba, data_off + soff, 1.0)
            found_use_cmap = True
        elif sid == MAT_BASE_COLOR_ID and data_off + soff + 12 <= len(mba):
            struct.pack_into("<3f", mba, data_off + soff, 1.0, 1.0, 1.0)
            found_base_color = True
    if not (found_use_cmap and found_base_color):
        raise RuntimeError(
            f"Missing material settings in {BASE_MAT_ID:016x}: "
            f"use_color_map={found_use_cmap} base_color={found_base_color}"
        )
    return (bytes(mba), b"", b"")


def compute_full_grid_normals(z_grid, full_n, radius, drx, dry, drz, cx=0.0, cy=0.0):
    """Compute diver-relative positions and smooth packed normals on the full heightmap."""
    step = (2.0 * radius) / (full_n - 1)
    ox = cx - radius
    oy = cy - radius

    if _use_np():
        z2 = np.asarray(z_grid, dtype=np.float64).reshape(full_n, full_n)
        x_coords = np.linspace(cx - radius, cx + radius, full_n, dtype=np.float64)
        y_coords = np.linspace(cy - radius, cy + radius, full_n, dtype=np.float64)
        wx = (x_coords[None, :] - drx)
        wy = (y_coords[:, None] - dry)
        wz = z2 - drz
        min_wz = float(wz.min())
        max_wz = float(wz.max())

        pos = np.empty((full_n, full_n, 3), dtype=np.float64)
        pos[..., 0] = wx
        pos[..., 1] = wz
        pos[..., 2] = -wy

        p00 = pos[:-1, :-1]
        p10 = pos[:-1, 1:]
        p01 = pos[1:, :-1]
        p11 = pos[1:, 1:]
        fn1 = np.cross(p10 - p00, p11 - p00)
        fn2 = np.cross(p11 - p00, p01 - p00)

        nrms = np.zeros_like(pos)
        nrms[:-1, :-1] += fn1 + fn2
        nrms[:-1, 1:] += fn1
        nrms[1:, 1:] += fn1 + fn2
        nrms[1:, :-1] += fn2

        lengths = np.linalg.norm(nrms, axis=-1, keepdims=True)
        bad = (lengths < 1e-8)[..., 0]
        safe_len = np.where(lengths < 1e-8, 1.0, lengths)
        unit_n = nrms / safe_len
        if bad.any():
            unit_n[bad, 0] = 0.0
            unit_n[bad, 1] = 1.0
            unit_n[bad, 2] = 0.0

        r10 = np.clip(np.rint((unit_n[..., 0] * 0.5 + 0.5) * 1023.0), 0, 1023).astype(np.uint32)
        g10 = np.clip(np.rint((unit_n[..., 1] * 0.5 + 0.5) * 1023.0), 0, 1023).astype(np.uint32)
        b10 = np.clip(np.rint((unit_n[..., 2] * 0.5 + 0.5) * 1023.0), 0, 1023).astype(np.uint32)
        packed = r10 | (g10 << 10) | (b10 << 20)
        return pos, packed, step, min_wz, max_wz

    nv = full_n * full_n
    positions = [None] * nv
    min_wz = 1e18
    max_wz = -1e18
    for iy in range(full_n):
        wy = (oy + iy * step) - dry
        row = iy * full_n
        for ix in range(full_n):
            wx = (ox + ix * step) - drx
            wz = z_grid[row + ix] - drz
            if wz < min_wz:
                min_wz = wz
            if wz > max_wz:
                max_wz = wz
            # Inverse of plane_primitive JointList [[1,0,0],[0,0,1],[0,-1,0]]: (wx, wy, wz) -> (wx, wz, -wy)
            positions[row + ix] = (wx, wz, -wy)

    nrms = [[0.0, 0.0, 0.0] for _ in range(nv)]
    for iy in range(full_n - 1):
        r0 = iy * full_n
        r1 = r0 + full_n
        for ix in range(full_n - 1):
            v00 = r0 + ix
            v10 = v00 + 1
            v01 = r1 + ix
            v11 = v01 + 1

            p00, p10, p11, p01 = positions[v00], positions[v10], positions[v11], positions[v01]
            ux, uy, uz = p10[0] - p00[0], p10[1] - p00[1], p10[2] - p00[2]
            vx, vy, vz = p11[0] - p00[0], p11[1] - p00[1], p11[2] - p00[2]
            fx = uy * vz - uz * vy
            fy = uz * vx - ux * vz
            fz = ux * vy - uy * vx
            for vi in (v00, v10, v11):
                acc = nrms[vi]
                acc[0] += fx
                acc[1] += fy
                acc[2] += fz

            ux, uy, uz = p11[0] - p00[0], p11[1] - p00[1], p11[2] - p00[2]
            vx, vy, vz = p01[0] - p00[0], p01[1] - p00[1], p01[2] - p00[2]
            fx = uy * vz - uz * vy
            fy = uz * vx - ux * vz
            fz = ux * vy - uy * vx
            for vi in (v00, v11, v01):
                acc = nrms[vi]
                acc[0] += fx
                acc[1] += fy
                acc[2] += fz

    packed_nrms = [encode_cartesian_normal(n[0], n[1], n[2]) for n in nrms]
    return positions, packed_nrms, step, min_wz, max_wz


def build_tile_index_buffer(tile_grid):
    """Build shared u16 CCW triangle index buffer for a tile_grid x tile_grid patch."""
    ni = (tile_grid - 1) * (tile_grid - 1) * 6
    if _use_np():
        gy = np.arange(tile_grid - 1, dtype=np.uint16)[:, None] * tile_grid
        gx = np.arange(tile_grid - 1, dtype=np.uint16)[None, :]
        v00 = (gy + gx).ravel()
        v10 = v00 + 1
        v01 = v00 + tile_grid
        v11 = v01 + 1
        tris = np.stack((v00, v10, v11, v00, v11, v01), axis=1).astype("<u2")
        return tris.tobytes(), ni
    ibuf = bytearray(ni * 2)
    io_pos = 0
    for iy in range(tile_grid - 1):
        r0 = iy * tile_grid
        r1 = r0 + tile_grid
        for ix in range(tile_grid - 1):
            v00 = r0 + ix
            v10 = v00 + 1
            v01 = r1 + ix
            v11 = v01 + 1
            struct.pack_into("<6H", ibuf, io_pos, v00, v10, v11, v00, v11, v01)
            io_pos += 12
    return ibuf, ni


def build_custom_terrain_tiles(
    dd, bare_shot, mesh_z_grid, tiles, tile_grid, radius, tile_tex_size, color_entries,
    source_tag, z_ocean=None, color_space="linear", use_mips=False, color_z_grid=None,
    cx=0.0, cy=0.0
):
    """Build seamless tiles x tiles terrain units, materials, and textures."""
    if color_z_grid is None:
        color_z_grid = mesh_z_grid
    drx, dry, drz = bare_shot["drx"], bare_shot["dry"], bare_shot["drz"]
    full_n = tiles * (tile_grid - 1) + 1
    ox = cx - radius
    oy = cy - radius
    positions, packed_nrms, step, min_wz, max_wz = compute_full_grid_normals(
        mesh_z_grid, full_n, radius, drx, dry, drz, cx=cx, cy=cy
    )

    ibuf, tile_ni = build_tile_index_buffer(tile_grid)
    tile_nv = tile_grid * tile_grid
    base_mat = dd.read_res(BASE_MAT_ID, brp.TYPE_MATERIAL, 0)

    overrides = {}
    tile_unit_ids = []
    total_mesh_gpu = 0
    total_tex_gpu = 0
    num_mips = 1
    dxgi = 28
    preview_srgb = bytearray(tiles * tile_tex_size * tiles * tile_tex_size * 4) if (tiles > 1 and not _use_np()) else None
    preview_arr = np.empty((tiles * tile_tex_size, tiles * tile_tex_size, 4), dtype=np.uint8) if (tiles > 1 and _use_np()) else None
    single_preview = None
    use_np_mesh = _use_np() and isinstance(positions, np.ndarray)
    if use_np_mesh:
        u_1d = (np.arange(tile_grid, dtype=np.float64) / (tile_grid - 1)).astype("<f2")[None, :]
        v_1d = (1.0 - np.arange(tile_grid, dtype=np.float64) / (tile_grid - 1)).astype("<f2")[:, None]
        u_2d = np.broadcast_to(u_1d, (tile_grid, tile_grid))
        v_2d = np.broadcast_to(v_1d, (tile_grid, tile_grid))

    for ty in range(tiles):
        iy0 = ty * (tile_grid - 1)
        y_min = oy + iy0 * step
        y_max = oy + (iy0 + tile_grid - 1) * step
        for tx in range(tiles):
            ix0 = tx * (tile_grid - 1)
            x_min = ox + ix0 * step
            x_max = ox + (ix0 + tile_grid - 1) * step

            if tiles == 1:
                uid = TERRAIN_MESH_UNIT_ID
                mid = MAT_TERRAIN_ID
                tid = TEX_TERRAIN_ID
            else:
                uid = brp.resource_hash(f"custom/hd2_replay_terrain_tile_{ty}_{tx}")
                mid = brp.resource_hash(f"custom/hd2_replay_terrain_mat_{ty}_{tx}")
                tid = brp.resource_hash(f"custom/hd2_replay_terrain_tex_{ty}_{tx}")

            if use_np_mesh:
                p_tile = positions[iy0:iy0 + tile_grid, ix0:ix0 + tile_grid]
                n_tile = packed_nrms[iy0:iy0 + tile_grid, ix0:ix0 + tile_grid]
                min_x = float(p_tile[..., 0].min())
                max_x = float(p_tile[..., 0].max())
                min_y = float(p_tile[..., 1].min())
                max_y = float(p_tile[..., 1].max())
                min_z = float(p_tile[..., 2].min())
                max_z = float(p_tile[..., 2].max())
                max_r2 = float((p_tile * p_tile).sum(axis=-1).max())
                varr = np.empty((tile_grid, tile_grid), dtype=_TERRAIN_VERT_DTYPE)
                varr["x"] = p_tile[..., 0].astype("<f4")
                varr["y"] = p_tile[..., 1].astype("<f4")
                varr["z"] = p_tile[..., 2].astype("<f4")
                varr["n"] = n_tile.astype("<u4")
                varr["u0"] = u_2d
                varr["v0"] = v_2d
                varr["u1"] = u_2d
                varr["v1"] = v_2d
                vbuf = varr.tobytes()
            else:
                vbuf = bytearray(tile_nv * 24)
                min_x = min_y = min_z = 1e18
                max_x = max_y = max_z = -1e18
                max_r2 = 0.0
                vo_pos = 0
                for ly in range(tile_grid):
                    v = 1.0 - (ly / (tile_grid - 1))
                    row = (iy0 + ly) * full_n
                    for lx in range(tile_grid):
                        fi = row + (ix0 + lx)
                        wx, wy, wz = positions[fi]
                        pn = packed_nrms[fi]
                        u = lx / (tile_grid - 1)
                        struct.pack_into("<3fI4e", vbuf, vo_pos, wx, wy, wz, pn, u, v, u, v)
                        vo_pos += 24
                        if wx < min_x: min_x = wx
                        if wx > max_x: max_x = wx
                        if wy < min_y: min_y = wy
                        if wy > max_y: max_y = wy
                        if wz < min_z: min_z = wz
                        if wz > max_z: max_z = wz
                        r2 = wx * wx + wy * wy + wz * wz
                        if r2 > max_r2: max_r2 = r2

            unit_main, unit_stream, unit_gpu = patch_plane_primitive(
                dd, vbuf, ibuf, min_x, min_y, min_z, max_x, max_y, max_z, max_r2, tile_nv, tile_ni
            )
            uba = bytearray(unit_main)
            old_mat = struct.unpack_from("<Q", uba, UNIT_MAT_HASH_OFF)[0]
            if old_mat != BASE_MAT_ID:
                raise RuntimeError(f"Unexpected plane_primitive material at {UNIT_MAT_HASH_OFF}: {old_mat:016x}")
            struct.pack_into("<Q", uba, UNIT_MAT_HASH_OFF, mid)
            overrides[(uid, brp.TYPE_UNIT)] = (bytes(uba), unit_stream, unit_gpu)
            overrides[(mid, brp.TYPE_MATERIAL)] = _build_cloned_terrain_material(base_mat, tid)

            tex_gpu, num_mips, dxgi, tile_prev = build_terrain_rgba_bounds(
                tile_tex_size, x_min, x_max, y_min, y_max, radius,
                color_z_grid, full_n, color_entries,
                z_ocean=z_ocean, color_space=color_space, use_mips=use_mips, cx=cx, cy=cy,
            )
            overrides[(tid, brp.TYPE_TEXTURE)] = (
                make_rgba8_texture_header(tile_tex_size, tile_tex_size, num_mips=num_mips, dxgi=dxgi),
                b"",
                tex_gpu,
            )

            tile_unit_ids.append(uid)
            total_mesh_gpu += len(unit_gpu)
            total_tex_gpu += len(tex_gpu)

            if tiles == 1:
                single_preview = tile_prev
            elif preview_arr is not None:
                py_base = (tiles - 1 - ty) * tile_tex_size
                px_base = tx * tile_tex_size
                preview_arr[py_base:py_base + tile_tex_size, px_base:px_base + tile_tex_size] = (
                    np.frombuffer(tile_prev, dtype=np.uint8).reshape(tile_tex_size, tile_tex_size, 4)
                )
            else:
                full_tex_w = tiles * tile_tex_size
                py_base = (tiles - 1 - ty) * tile_tex_size
                px_base = tx * tile_tex_size
                t_stride = tile_tex_size * 4
                for py in range(tile_tex_size):
                    src_off = py * t_stride
                    dst_off = ((py_base + py) * full_tex_w + px_base) * 4
                    preview_srgb[dst_off:dst_off + t_stride] = tile_prev[src_off:src_off + t_stride]

    meta = {
        "ref_x": drx, "ref_y": dry, "ref_z": drz,
        "ox": ox, "oy": oy, "step": step,
        "nx": full_n, "ny": full_n,
        "min_z": min_wz + drz, "max_z": max_wz + drz,
        "nv": tile_nv * tiles * tiles, "ni": tile_ni * tiles * tiles,
        "tiles": tiles, "tile_grid": tile_grid, "tile_tex_size": tile_tex_size,
        "tile_unit_ids": tile_unit_ids, "source": source_tag,
        "mesh_gpu": total_mesh_gpu, "tex_gpu": total_tex_gpu,
        "mips": num_mips, "dxgi": dxgi,
    }
    if tiles == 1:
        prev_out = single_preview
    elif preview_arr is not None:
        prev_out = preview_arr.tobytes()
    else:
        prev_out = bytes(preview_srgb)
    return overrides, meta, prev_out


def pick_replay_file(dump_dir, explicit_path):
    if explicit_path:
        if not os.path.isfile(explicit_path):
            raise FileNotFoundError(explicit_path)
        return explicit_path
    ptr = os.path.join(dump_dir, "latest_replay.txt")
    if os.path.isfile(ptr):
        with open(ptr, "r", encoding="utf-8", errors="replace") as f:
            nm = f.readline().strip()
        cand = os.path.join(dump_dir, nm)
        if nm and os.path.isfile(cand) and os.path.getsize(cand) > 1024:
            return cand
    replays = [
        (os.path.getmtime(os.path.join(dump_dir, fn)), os.path.join(dump_dir, fn))
        for fn in os.listdir(dump_dir)
        if fn.endswith(".hd2r") and os.path.getsize(os.path.join(dump_dir, fn)) > 1024
    ]
    if not replays:
        raise FileNotFoundError(f"No non-empty .hd2r replay found in {dump_dir}")
    replays.sort(reverse=True)
    return replays[0][1]


def _parse_replay_hashes_detail(replay_path, bounds=None):
    """Collect spawn unit hashes, proximity-prioritized static hashes, and instance counts.

    Accepts either a raw .hd2r recording or a compact .hd2i sidecar index.
    When bounds=(x0, x1, y0, y1) is set, static props outside that box are ignored.
    """
    spawns, raw_statics = [], []
    seen_sp = set()
    anchor_uid = None
    anchor_xy = None
    fallback_xy = None

    with open(replay_path, "rb", buffering=4 * 1024 * 1024) as f:
        for line in f:
            if line.startswith(b"SPAWN|"):
                p = line.rstrip(b"\r\n").split(b"|")
                if len(p) >= 6 and p[5] == b"1" and anchor_uid is None:
                    anchor_uid = p[2]
                if len(p) >= 4 and len(p[3]) == 16:
                    try:
                        h = int(p[3], 16)
                        if h not in seen_sp:
                            seen_sp.add(h)
                            spawns.append(h)
                    except ValueError:
                        pass
            elif line.startswith(b"ATTACH|"):
                p = line.rstrip(b"\r\n").split(b"|")
                if len(p) >= 3 and len(p[2]) == 16:
                    try:
                        h = int(p[2], 16)
                        if h not in seen_sp:
                            seen_sp.add(h)
                            spawns.append(h)
                    except ValueError:
                        pass
            elif line.startswith(b"STATIC|"):
                for item in line[7:].split(b";"):
                    parts = item.split(b",", 4)
                    if len(parts) >= 3 and len(parts[0]) == 16:
                        try:
                            h = int(parts[0], 16)
                            if h not in seen_sp:
                                raw_statics.append((h, float(parts[1]), float(parts[2])))
                        except ValueError:
                            pass
            elif line.startswith(b"ANCHOR|"):
                p = line.rstrip(b"\r\n").split(b"|")
                if len(p) >= 4:
                    try:
                        anchor_xy = (float(p[2]), float(p[3]))
                    except ValueError:
                        pass
            elif anchor_xy is None and line.startswith(b"T|"):
                bar = line.find(b"|", 2)
                if bar != -1:
                    for item in line[bar + 1:].split(b";"):
                        u_parts = item.split(b",", 4)
                        if len(u_parts) >= 3:
                            try:
                                ux, uy = float(u_parts[1]), float(u_parts[2])
                                if fallback_xy is None:
                                    fallback_xy = (ux, uy)
                                if anchor_uid is None or u_parts[0] == anchor_uid:
                                    anchor_xy = (ux, uy)
                                    break
                            except ValueError:
                                pass

    if anchor_xy is None:
        anchor_xy = fallback_xy

    # Rank statics closest to the match anchor first so detail around combat survives VRAM caps.
    stats = {}
    for h, sx, sy in raw_statics:
        if h in seen_sp:
            continue
        if bounds is not None and (sx < bounds[0] or sx > bounds[1] or sy < bounds[2] or sy > bounds[3]):
            continue
        if anchor_xy is not None:
            dx = sx - anchor_xy[0]
            dy = sy - anchor_xy[1]
            d2 = dx * dx + dy * dy
        else:
            d2 = 0.0
        cur = stats.get(h)
        if cur is None:
            stats[h] = [d2, 1]
        else:
            if d2 < cur[0]:
                cur[0] = d2
            cur[1] += 1

    if anchor_xy is not None:
        # Prioritize repeated environment assets (rocks/cliffs/buildings) first, then closest rare props.
        statics = [
            h for h, _ in sorted(
                stats.items(),
                key=lambda kv: (0 if kv[1][1] >= 3 else 1, -kv[1][1] if kv[1][1] >= 3 else kv[1][0]),
            )
        ]
    else:
        statics = [h for h, _ in sorted(stats.items(), key=lambda kv: -kv[1][1])]
    counts = {h: cur[1] for h, cur in stats.items()}
    return spawns, statics, counts


def parse_replay_hashes(replay_path, bounds=None):
    """Collect spawn unit hashes and proximity-prioritized static prop hashes."""
    spawns, statics, _ = _parse_replay_hashes_detail(replay_path, bounds=bounds)
    return spawns, statics


def write_replay_stream_index(replay_path):
    """Build compact .hd2i sidecar index (metadata + T| byte offsets) for streaming playback."""
    idx_path = os.path.splitext(replay_path)[0] + ".hd2i"
    tmp_path = idx_path + ".tmp"
    meta_prefixes = (b"INIT|", b"RIG|", b"SPAWN|", b"ATTACH|", b"END|", b"STATIC|", b"STOP|")
    anchor_uid = None
    anchor_xyz = None
    fallback_xyz = None
    tick_count = 0
    max_t = 0.0

    with open(replay_path, "rb", buffering=4 * 1024 * 1024) as fin, open(tmp_path, "wb", buffering=1024 * 1024) as fout:
        while True:
            off = fin.tell()
            raw = fin.readline()
            if not raw:
                break
            if raw.startswith(b"T|"):
                bar = raw.find(b"|", 2)
                if bar != -1:
                    t_bytes = raw[2:bar]
                    try:
                        t_val = float(t_bytes)
                        if t_val > max_t:
                            max_t = t_val
                    except ValueError:
                        continue
                    stripped = raw.rstrip(b"\r\n")
                    fout.write(b"IDX|" + t_bytes + f"|{off}|{len(stripped)}\n".encode("ascii"))
                    tick_count += 1
                    if anchor_xyz is None:
                        for item in stripped[bar + 1:].split(b";"):
                            parts = item.split(b",", 4)
                            if len(parts) >= 4:
                                try:
                                    ux = float(parts[1])
                                    uy = float(parts[2])
                                    uz = float(parts[3])
                                    uid_b = parts[0]
                                    if fallback_xyz is None:
                                        fallback_xyz = (uid_b, ux, uy, uz)
                                    if anchor_uid is None or uid_b == anchor_uid:
                                        anchor_xyz = (uid_b, ux, uy, uz)
                                        break
                                except ValueError:
                                    pass
            elif raw.startswith(meta_prefixes):
                stripped = raw.rstrip(b"\r\n")
                if raw.startswith(b"SPAWN|") and anchor_uid is None:
                    p = stripped.split(b"|")
                    if len(p) >= 6 and p[5] == b"1":
                        anchor_uid = p[2]
                fout.write(stripped + b"\n")

        anc = anchor_xyz or fallback_xyz
        if anc is not None:
            uid_s = anc[0].decode("ascii", "replace")
            fout.write(f"ANCHOR|{uid_s}|{anc[1]:.3f}|{anc[2]:.3f}|{anc[3]:.3f}\n".encode("ascii"))

    os.replace(tmp_path, idx_path)
    return idx_path, tick_count, max_t


def compute_played_bounds(idx_path, replay_path, max_radius, margin=140.0, min_radius=160.0):
    """Find played XY bounding square from sampled ground diver positions in .hd2i/.hd2r."""
    diver_ids = set()
    offsets = []
    with open(idx_path, "rb", buffering=1024 * 1024) as f:
        for line in f:
            if line.startswith(b"SPAWN|"):
                parts = line.rstrip(b"\r\n").split(b"|")
                if len(parts) >= 6 and (parts[3] == b"4d1c334d294dfa97" or parts[5] == b"1"):
                    try:
                        diver_ids.add(int(parts[2]))
                    except ValueError:
                        pass
            elif line.startswith(b"IDX|"):
                parts = line.rstrip(b"\r\n").split(b"|")
                if len(parts) >= 4:
                    try:
                        offsets.append((int(parts[2]), int(parts[3])))
                    except ValueError:
                        pass
    if not offsets:
        return 0.0, 0.0, max_radius, 0

    step_i = max(1, len(offsets) // 120)
    sampled = offsets[::step_i]
    d_min_x = d_min_y = a_min_x = a_min_y = 1e18
    d_max_x = d_max_y = a_max_x = a_max_y = -1e18
    d_found = a_found = 0
    xy_lim = max(750.0, max_radius * 1.1)
    with open(replay_path, "rb", buffering=1024 * 1024) as rf:
        for off, ln in sampled:
            rf.seek(off)
            raw = rf.read(ln).decode("ascii", "replace")
            if not raw.startswith("T|"):
                continue
            b1 = raw.find("|", 2)
            if b1 == -1:
                continue
            payload = raw[b1 + 1:].strip()
            if not payload:
                continue
            for ublk in payload.split(";"):
                c1 = ublk.find(",")
                c2 = ublk.find(",", c1 + 1) if c1 != -1 else -1
                c3 = ublk.find(",", c2 + 1) if c2 != -1 else -1
                c4 = ublk.find(",", c3 + 1) if c3 != -1 else -1
                if c4 == -1:
                    continue
                try:
                    uid = int(ublk[:c1])
                    ux = float(ublk[c1 + 1:c2])
                    uy = float(ublk[c2 + 1:c3])
                    uz = float(ublk[c3 + 1:c4])
                except ValueError:
                    continue
                # Skip orbital Hellpod/Destroyer staging coordinates (z > 180m).
                if -xy_lim <= ux <= xy_lim and -xy_lim <= uy <= xy_lim and -120.0 <= uz <= 180.0:
                    if ux < a_min_x: a_min_x = ux
                    if ux > a_max_x: a_max_x = ux
                    if uy < a_min_y: a_min_y = uy
                    if uy > a_max_y: a_max_y = uy
                    a_found += 1
                    if uid in diver_ids:
                        if ux < d_min_x: d_min_x = ux
                        if ux > d_max_x: d_max_x = ux
                        if uy < d_min_y: d_min_y = uy
                        if uy > d_max_y: d_max_y = uy
                        d_found += 1

    if d_found > 0:
        min_x, max_x, min_y, max_y, m = d_min_x, d_max_x, d_min_y, d_max_y, margin
    elif a_found > 0:
        min_x, max_x, min_y, max_y, m = a_min_x, a_max_x, a_min_y, a_max_y, 90.0
    else:
        return 0.0, 0.0, max_radius, 0

    cx = 0.5 * (min_x + max_x)
    cy = 0.5 * (min_y + max_y)
    half_span = 0.5 * max(max_x - min_x, max_y - min_y)
    r = min(max_radius, max(min_radius, half_span + m))
    lim = max(0.0, max_radius - r)
    cx = max(-lim, min(lim, cx))
    cy = max(-lim, min(lim, cy))
    return cx, cy, r, len(sampled)


def ensure_replay_stream_index(replay_path, force=False):
    """Reuse an up-to-date .hd2i sidecar index if valid, otherwise build it in one pass."""
    idx_path = os.path.splitext(replay_path)[0] + ".hd2i"
    if (
        not force
        and os.path.isfile(idx_path)
        and os.path.getsize(idx_path) > 0
        and os.path.getmtime(idx_path) >= os.path.getmtime(replay_path)
    ):
        tick_count = 0
        max_t = 0.0
        with open(idx_path, "rb", buffering=1024 * 1024) as f:
            for line in f:
                if line.startswith(b"IDX|"):
                    bar2 = line.find(b"|", 4)
                    if bar2 != -1:
                        try:
                            t_val = float(line[4:bar2])
                            if t_val > max_t:
                                max_t = t_val
                            tick_count += 1
                        except ValueError:
                            pass
        if tick_count > 0:
            return idx_path, tick_count, max_t, True
    idx_path, tick_count, max_t = write_replay_stream_index(replay_path)
    return idx_path, tick_count, max_t, False


def collect_unit_anim_deps(dd, target_sm_units):
    """Collect animation/state-machine/bones/RPR deps from complete boot packages only."""
    anim_deps = set()
    unit_best_pkg = {}  # uid -> (len_entries, entries)
    need_set = set(target_sm_units.keys())

    boot_pkgs = sorted(nid for (nid, tid) in dd.boot_files if tid == brp.TYPE_PACKAGE)
    for pid in boot_pkgs:
        if pid in brp.SHIP_RESIDENT_PACKAGE_IDS:
            continue
        raw = dd.read_res(pid, brp.TYPE_PACKAGE, 0)
        entries = brp.parse_package_manifest(raw)
        if not entries:
            continue
        n_ent = len(entries)
        cand_uids = [nid for (tid, nid) in entries if tid == brp.TYPE_UNIT and nid in need_set]
        if not cand_uids:
            continue
        pkg_sms = {nid for (tid, nid) in entries if tid == brp.TYPE_STATE_MACHINE}
        matched = [
            uid for uid in cand_uids
            if target_sm_units[uid] in pkg_sms
            or (target_sm_units[uid], brp.TYPE_STATE_MACHINE) in dd.boot_files
        ]
        if not matched:
            continue
        # Only check completeness if this package could improve at least one matched unit.
        if not any((uid not in unit_best_pkg or n_ent < unit_best_pkg[uid][0]) for uid in matched):
            continue
        complete = True
        for tid, nid in entries:
            if tid in brp.ALLOWED_PACKAGE_TYPES and (nid, tid) not in dd.best_loc:
                complete = False
                break
        if not complete:
            continue
        for uid in matched:
            prev = unit_best_pkg.get(uid)
            if prev is None or n_ent < prev[0]:
                unit_best_pkg[uid] = (n_ent, entries)

    anim_types = (brp.TYPE_STATE_MACHINE, brp.TYPE_ANIMATION, brp.TYPE_BONES)
    rpr_types = (brp.TYPE_STATE_MACHINE, brp.TYPE_BONES)
    pkg_hits = len(unit_best_pkg)
    seen_entries = set()
    for _, entries in unit_best_pkg.values():
        key_id = id(entries)
        if key_id in seen_entries:
            continue
        seen_entries.add(key_id)
        for tid, nid in entries:
            if tid in anim_types:
                k = (nid, tid)
                if k in dd.best_loc and k not in dd.boot_files:
                    anim_deps.add(k)
                if tid in rpr_types:
                    rk = (nid, brp.TYPE_RPR)
                    if rk in dd.best_loc and rk not in dd.boot_files:
                        anim_deps.add(rk)
    return anim_deps, pkg_hits


def build_hkik_replay_clones(dd, selected, zero_sm_units):
    """Clone HKIK units under custom hashes with StateMachine=0 so vanilla units stay intact."""
    clone_overrides = {}
    aliases = []
    companion_types = (brp.TYPE_RPR, brp.TYPE_PHYSICS, brp.TYPE_RAGDOLL)
    for uid in sorted(zero_sm_units):
        if (uid, brp.TYPE_UNIT) not in selected:
            continue
        clone_uid = brp.resource_hash(f"custom/hd2_replay_unit_{uid:016x}")
        m_data = dd.read_res(uid, brp.TYPE_UNIT, 0)
        if len(m_data) >= 40:
            ba = bytearray(m_data)
            ba[32:40] = b"\x00" * 8
            m_data = bytes(ba)
        s_data = dd.read_res(uid, brp.TYPE_UNIT, 1)
        g_data = dd.read_res(uid, brp.TYPE_UNIT, 2)
        clone_overrides[(clone_uid, brp.TYPE_UNIT)] = (m_data, s_data, g_data)
        for ctid in companion_types:
            if (uid, ctid) in dd.best_loc:
                clone_overrides[(clone_uid, ctid)] = (
                    dd.read_res(uid, ctid, 0),
                    dd.read_res(uid, ctid, 1),
                    dd.read_res(uid, ctid, 2),
                )
        selected.discard((uid, brp.TYPE_UNIT))
        aliases.append((uid, clone_uid))
    return clone_overrides, aliases


def write_patch_triad_safe(dd, selected_keys, out_base, zero_sm_units=None, overrides=None):
    """Write patch_1 triad keeping zero-size stream/gpu offsets strictly in bounds."""
    by_type = {}
    for nid, tid in selected_keys:
        by_type.setdefault(tid, []).append(nid)

    sorted_types = sorted(by_type.keys())
    ordered_files = []
    for tid in sorted_types:
        by_type[tid].sort()
        for nid in by_type[tid]:
            ordered_files.append((nid, tid))

    nt = len(sorted_types)
    nf = len(ordered_files)
    header_and_tables_len = 72 + nt * 32 + nf * 80

    os.makedirs(os.path.dirname(out_base), exist_ok=True)
    main_tmp = out_base + ".tmp"
    stream_path = out_base + ".stream"
    gpu_path = out_base + ".gpu_resources"

    rows = bytearray()
    main_cursor = brp.align_up(header_and_tables_len, 16)
    stream_written = 0
    gpu_written = 0
    mbo_cursor = 0
    gbo_cursor = 0

    with open(main_tmp, "wb") as fm, open(stream_path, "wb") as fs, open(gpu_path, "wb") as fg:
        fm.write(b"\x00" * main_cursor)
        for idx, (nid, tid) in enumerate(ordered_files):
            ov = overrides.get((nid, tid)) if overrides else None
            if ov is not None:
                m_data, s_data, g_data = ov
            else:
                m_data = dd.read_res(nid, tid, 0)
                if tid == brp.TYPE_UNIT and zero_sm_units and nid in zero_sm_units and len(m_data) >= 40:
                    ba = bytearray(m_data)
                    ba[32:40] = b"\x00" * 8
                    m_data = bytes(ba)
                s_data = dd.read_res(nid, tid, 1)
                g_data = dd.read_res(nid, tid, 2)

            sm, ss, sg = len(m_data), len(s_data), len(g_data)

            om = brp.align_up(main_cursor, 16)
            if om > main_cursor:
                fm.write(b"\x00" * (om - main_cursor))
                main_cursor = om
            if sm > 0:
                fm.write(m_data)
                main_cursor += sm

            if ss > 0:
                os_val = brp.align_up(stream_written, 16)
                if os_val > stream_written:
                    fs.write(b"\x00" * (os_val - stream_written))
                fs.write(s_data)
                stream_written = os_val + ss
            else:
                os_val = stream_written

            if sg > 0:
                og_val = brp.align_up(gpu_written, 64)
                if og_val > gpu_written:
                    fg.write(b"\x00" * (og_val - gpu_written))
                fg.write(g_data)
                gpu_written = og_val + sg
            else:
                og_val = gpu_written

            mbo = mbo_cursor
            mbo_cursor += brp.align_up(sm, 256)
            gbo = gbo_cursor
            gbo_cursor += brp.align_up(sg, 256)

            rows.extend(struct.pack(
                "<7Q6I",
                nid, tid, om, os_val, og_val, mbo, gbo,
                sm, ss, sg, 16, 64, idx,
            ))

        type_table = bytearray()
        for tid in sorted_types:
            type_table.extend(struct.pack("<IIQIIII", 0, 0, tid, len(by_type[tid]), 0, 16, 64))

        hdr = struct.pack(
            "<III20sQQ24s",
            brp.MAGIC_ARCHIVE, nt, nf, brp.PATCH_HEADER_UNK00,
            mbo_cursor, gbo_cursor, b"\x00" * 24,
        )
        fm.seek(0)
        fm.write(hdr)
        fm.write(type_table)
        fm.write(rows)

    os.replace(main_tmp, out_base)
    return nt, nf, main_cursor, stream_written, gpu_written, mbo_cursor, gbo_cursor


def audit_patch_triad(out_base):
    """Verify magic=0xF0000011 and zero out-of-bounds offsets across patch_N triad."""
    stream_path = out_base + ".stream"
    gpu_path = out_base + ".gpu_resources"
    main_sz = os.path.getsize(out_base)
    stream_sz = os.path.getsize(stream_path)
    gpu_sz = os.path.getsize(gpu_path)

    with open(out_base, "rb") as fm:
        hdr = fm.read(72)
        if len(hdr) < 72:
            raise RuntimeError(f"Audit FAIL: truncated patch header ({len(hdr)}B)")
        magic, nt, nf = struct.unpack_from("<III", hdr, 0)
        if magic != brp.MAGIC_ARCHIVE:
            raise RuntimeError(f"Audit FAIL: bad magic {magic:#010x}")
        fm.seek(72 + nt * 32)
        rows = fm.read(nf * 80)
        if len(rows) < nf * 80:
            raise RuntimeError(f"Audit FAIL: truncated file table ({len(rows)}/{nf * 80}B)")

    oob = 0
    for i in range(nf):
        nid, tid, om, os_val, og_val, _, _, sm, ss, sg, _, _, _ = struct.unpack_from("<7Q6I", rows, i * 80)
        if om + sm > main_sz or os_val + ss > stream_sz or og_val + sg > gpu_sz:
            oob += 1
            if oob <= 5:
                print(
                    f"    [OOB] {nid:016x}.{tid:016x} "
                    f"m={om}+{sm}/{main_sz} s={os_val}+{ss}/{stream_sz} g={og_val}+{sg}/{gpu_sz}"
                )
    if oob > 0:
        raise RuntimeError(f"Audit FAIL: {oob} out-of-bounds archive entries in {out_base}")
    return magic, nt, nf, oob, main_sz, stream_sz, gpu_sz


class _TeeStream:
    def __init__(self, stream, log_file):
        self._stream = stream
        self._log = log_file

    def write(self, data):
        self._stream.write(data)
        if self._log is not None:
            self._log.write(data)

    def flush(self):
        self._stream.flush()
        if self._log is not None:
            self._log.flush()


def _thin_hash(s):
    return (brp.resource_hash(s) >> 32) & 0xFFFFFFFF


def _load_thinhash_lookup(target_keys):
    """Resolve 32-bit ThinHash keys for common shader parameter names."""
    found = {}
    if not target_keys:
        return found
    for common in (
        "color_map", "use_color_map", "base_color", "normal_map", "use_normal_map",
        "roughness", "metallic", "uv_scale", "uv_offset", "texture_tile",
        "emissive", "emissive_intensity", "opacity", "specular", "ao_map",
        "material_lut", "detail_normal_1", "ground_albedo", "ground_nar",
    ):
        th = _thin_hash(common)
        if th in target_keys:
            found[th] = common
    return found


def _load_hash64_lookup(target_ids):
    """Optional 64-bit resource name lookup hook (returns empty map in standalone builds)."""
    return {}


def audit_replay_gpu(dd, resolver, spawns, statics, static_counts):
    """Analyze GPU memory, shared GeometryGroups, exact duplicate blobs, and top hogs."""
    all_units = [(u, "SPAWN") for u in spawns] + [(u, "STATIC") for u in statics]
    unit_deps = {}
    ref_counts = {}
    all_res = set()
    for u, _ in all_units:
        deps = resolver.deps_for_unit(u)
        unit_deps[u] = deps
        all_res |= deps
        for k in deps:
            ref_counts[k] = ref_counts.get(k, 0) + 1

    type_gpu = {"texture": 0, "geometry_group": 0, "unit": 0, "other": 0}
    dup_buckets = {"mesh": {}, "texture": {}}
    for k in all_res:
        loc = dd.best_loc.get(k)
        if not loc:
            continue
        sg = loc[6]
        nid, tid = k
        if tid == brp.TYPE_TEXTURE:
            type_gpu["texture"] += sg
            if sg > 0:
                digest = hashlib.sha256(dd.read_res(nid, tid, 2)).hexdigest()
                dup_buckets["texture"].setdefault((sg, digest), []).append(k)
        elif tid == brp.TYPE_GEOMETRY_GROUP:
            type_gpu["geometry_group"] += sg
            if sg > 0:
                digest = hashlib.sha256(dd.read_res(nid, tid, 2)).hexdigest()
                dup_buckets["mesh"].setdefault((sg, digest), []).append(k)
        elif tid == brp.TYPE_UNIT:
            type_gpu["unit"] += sg
            if sg > 0:
                digest = hashlib.sha256(dd.read_res(nid, tid, 2)).hexdigest()
                dup_buckets["mesh"].setdefault((sg, digest), []).append(k)
        else:
            type_gpu["other"] += sg

    total_gpu = sum(type_gpu.values())
    print(f"[*] Match GPU audit (excluding terrain): total={total_gpu/1048576:.2f} MB "
          f"(tex={type_gpu['texture']/1048576:.2f} MB, gg={type_gpu['geometry_group']/1048576:.2f} MB, "
          f"unit={type_gpu['unit']/1048576:.2f} MB, other={type_gpu['other']/1048576:.2f} MB)")

    gg_groups = {}
    unit_gg = {}
    for u, _ in all_units:
        ub = dd.read_res(u, brp.TYPE_UNIT, 0)
        gg_id = struct.unpack_from("<Q", ub, 16)[0] if len(ub) >= 24 else 0
        unit_gg[u] = gg_id
        if gg_id:
            gg_groups.setdefault(gg_id, []).append(u)
    shared_gg = [(gg, us) for gg, us in gg_groups.items() if len(us) >= 2]
    shared_gg.sort(key=lambda kv: (dd.best_loc.get((kv[0], brp.TYPE_GEOMETRY_GROUP), (0,)*7)[6], len(kv[1])), reverse=True)
    print(f"[*] Shared GeometryGroups (2+ units): {len(shared_gg)}")
    for gg, us in shared_gg[:10]:
        loc = dd.best_loc.get((gg, brp.TYPE_GEOMETRY_GROUP))
        sg = loc[6] if loc else 0
        print(f"    gg={gg:016x} units={len(us)} gpu={sg/1048576:.2f} MB")

    for cat in ("mesh", "texture"):
        dups = [(sg, dg, ks) for (sg, dg), ks in dup_buckets[cat].items() if len(ks) > 1]
        dups.sort(key=lambda x: (len(x[2]) - 1) * x[0], reverse=True)
        wasted = sum((len(ks) - 1) * sg for sg, _, ks in dups)
        print(f"[*] Exact duplicate {cat} GPU payloads: {len(dups)} groups, wasted={wasted/1048576:.2f} MB")
        for sg, _, ks in dups[:10]:
            ids = ", ".join(f"{nid:016x}" for nid, _ in ks[:4])
            more = f" +{len(ks)-4}" if len(ks) > 4 else ""
            print(f"    x{len(ks)} each={sg/1024:.1f}KB waste={(len(ks)-1)*sg/1048576:.2f}MB [{ids}{more}]")

    names = _load_hash64_lookup({u for u, _ in all_units})
    hogs = []
    rare_excl = 0
    rare_cnt = 0
    common_excl = 0
    common_cnt = 0
    for u, kind in all_units:
        deps = unit_deps[u]
        _, _, tot_g = brp.sum_sizes(dd, deps)
        excl_g = 0
        for k in deps:
            if ref_counts.get(k, 0) == 1:
                loc = dd.best_loc.get(k)
                if loc:
                    excl_g += loc[6]
        cnt = static_counts.get(u, 1) if kind == "STATIC" else 1
        if kind == "STATIC":
            if cnt <= 2:
                rare_excl += excl_g
                rare_cnt += 1
            else:
                common_excl += excl_g
                common_cnt += 1
        hogs.append((excl_g, tot_g, u, kind, cnt, unit_gg.get(u, 0), names.get(u, "?")))

    hogs.sort(key=lambda x: (x[0], x[1]), reverse=True)
    print(f"[*] Static exclusivity split: count<=2 ({rare_cnt} units) excl={rare_excl/1048576:.2f} MB | "
          f"count>=3 ({common_cnt} units) excl={common_excl/1048576:.2f} MB")
    print("[*] Top 25 GPU hogs (excl = unique to this unit only):")
    for idx, (eg, tg, u, kind, cnt, gg, nm) in enumerate(hogs[:25], 1):
        print(f"    #{idx:02d} {u:016x} {kind:6s} x{cnt:<3d} excl={eg/1048576:6.2f}MB tot={tg/1048576:6.2f}MB gg={gg:016x} {nm}")


def _dump_texture_prefix(label, tb):
    if len(tb) < 192:
        print(f"    [texhdr] {label}: len={len(tb)} (<192)")
        return
    unk0 = tb[:12].hex()
    secs = []
    for i in range(15):
        off, sz, w, h = struct.unpack_from("<IIHH", tb, 12 + i * 12)
        if sz > 0 or w > 0 or h > 0:
            secs.append((i, off, sz, w, h))
    print(f"    [texhdr] {label}: len={len(tb)} unk0={unk0} sections={secs}")


def inspect_material_slots(dd, mat_id):
    """Print texture slots, resolved ThinHash names, settings, and vanilla mip prefix."""
    chains = []
    keys = set()
    cur = mat_id
    seen = set()
    while cur and cur not in seen and len(chains) < 8:
        seen.add(cur)
        mb = dd.read_res(cur, brp.TYPE_MATERIAL, 0)
        if len(mb) < 136:
            chains.append((cur, mb, 0, 0, 0))
            break
        bm = struct.unpack_from("<Q", mb, 24)[0]
        nt = struct.unpack_from("<I", mb, 64)[0]
        ns = struct.unpack_from("<I", mb, 104)[0]
        tex_keys_off = 136
        tex_vals_off = tex_keys_off + nt * 4
        set_off = tex_vals_off + nt * 8
        data_off = set_off + ns * 20
        chains.append((cur, mb, bm, nt, ns))
        if data_off <= len(mb):
            for i in range(nt):
                keys.add(struct.unpack_from("<I", mb, tex_keys_off + i * 4)[0])
            for i in range(ns):
                _, _, sid, _, _ = struct.unpack_from("<5I", mb, set_off + i * 20)
                keys.add(sid)
        cur = bm

    names = _load_thinhash_lookup(keys)
    for depth, (mid, mb, bm, nt, ns) in enumerate(chains):
        if len(mb) < 136:
            print(f"[mat {depth}] {mid:016x}: missing or short ({len(mb)}B)")
            continue
        tex_keys_off = 136
        tex_vals_off = tex_keys_off + nt * 4
        set_off = tex_vals_off + nt * 8
        data_off = set_off + ns * 20
        print(f"[mat {depth}] {mid:016x} len={len(mb)} base={bm:016x} nt={nt} ns={ns}")
        if data_off > len(mb):
            print(f"    unexpected layout (data_off={data_off} > len={len(mb)})")
            continue
        for i in range(nt):
            tk = struct.unpack_from("<I", mb, tex_keys_off + i * 4)[0]
            th = struct.unpack_from("<Q", mb, tex_vals_off + i * 8)[0]
            nm = names.get(tk, "?")
            tinfo = "unmounted"
            tb = dd.read_res(th, brp.TYPE_TEXTURE, 0) if th else b""
            if len(tb) >= 340 and tb[192:196] == b"DDS ":
                th_h, th_w = struct.unpack_from("<II", tb, 204)
                mips = struct.unpack_from("<I", tb, 220)[0]
                if tb[276:280] == b"DX10":
                    dxgi = struct.unpack_from("<I", tb, 320)[0]
                    tinfo = f"{th_w}x{th_h} mips={mips} dxgi={dxgi}"
                else:
                    tinfo = f"{th_w}x{th_h} mips={mips}"
            elif tb:
                tinfo = f"{len(tb)}B"
            print(f"    tex[{i}] key=0x{tk:08x} ({nm}) -> {th:016x} ({tinfo})")
        for i in range(ns):
            stype, scount, sid, soff, sstride = struct.unpack_from("<5I", mb, set_off + i * 20)
            nm = names.get(sid, "?")
            vals = None
            fcnt = scount if scount > 0 else 1
            if stype in (0, 1, 2, 3):
                nfloats = (stype + 1) * fcnt
                if data_off + soff + nfloats * 4 <= len(mb) and nfloats <= 16:
                    vals = struct.unpack_from(f"<{nfloats}f", mb, data_off + soff)
            print(f"    set[{i}] key=0x{sid:08x} ({nm}) type={stype} cnt={scount} off={soff} stride={sstride} vals={vals}")

    # Inspect a 4x4 mipmapped texture and a >=256px Stream=0 multi-mip texture prefix.
    tb_small = dd.read_res(0x01E3747D9C4356FE, brp.TYPE_TEXTURE, 0)
    if tb_small:
        _dump_texture_prefix("01e3747d9c4356fe (4x4)", tb_small)
    for (nid, tid), (_, _, _, _, sm, ss, sg) in dd.best_loc.items():
        if tid != brp.TYPE_TEXTURE or ss != 0 or sg <= 0 or sm < 340:
            continue
        tb = dd.read_res(nid, brp.TYPE_TEXTURE, 0)
        if len(tb) >= 340 and tb[192:196] == b"DDS " and tb[276:280] == b"DX10":
            th_h, th_w = struct.unpack_from("<II", tb, 204)
            mips = struct.unpack_from("<I", tb, 220)[0]
            dxgi = struct.unpack_from("<I", tb, 320)[0]
            if th_w >= 256 and mips > 1 and dxgi in (28, 29, 98, 99):
                _dump_texture_prefix(f"{nid:016x} ({th_w}x{th_h} mips={mips} dxgi={dxgi})", tb)
                break


def main():
    default_dump = brp.dump_dir_path()
    ap = argparse.ArgumentParser(description="Build in-game HD2 patch_N with tiled GPU terrain + real match assets")
    ap.add_argument("--game-data", default=None)
    ap.add_argument("--dump-dir", default=default_dump)
    ap.add_argument("--replay", default=None)
    ap.add_argument("--radius", type=float, default=680.0)
    ap.add_argument("--no-auto-bounds", action="store_true", help="Use full fixed --radius centered at (0,0) instead of auto-shrinking to played area")
    ap.add_argument("--grid", type=int, default=255, help="Per-tile vertex grid size (2..255)")
    ap.add_argument("--tiles", type=int, default=3, help="Terrain tile grid NxN (1..4, default 3 -> 763x763)")
    ap.add_argument("--tile-tex-size", type=int, default=1024, help="Texture size per tile (256..2048, default 1024)")
    ap.add_argument("--tex-size", type=int, default=None, help="Alias for --tile-tex-size")
    ap.add_argument("--color-space", choices=("linear", "srgb", "raw_srgb28"), default="linear")
    ap.add_argument("--mips", action="store_true", help="Enable mipmap chain generation (experimental)")
    ap.add_argument("--z-offset", type=float, default=-0.18, help="Vertical terrain inset in meters (default -0.18)")
    ap.add_argument("--slope-inset", type=float, default=0.35, help="Extra steep-cliff inset factor (default 0.35)")
    ap.add_argument("--patch-index", type=int, default=None, help="Target patch_N index (default: 2 for --terrain-only, else 1)")
    ap.add_argument("--terrain-only", action="store_true", help="Pack only terrain mesh/material/texture into patch_2 (fast iteration)")
    ap.add_argument("--inspect-material", action="store_true", help="Print BASE_MAT_ID texture/setting slots + mip prefix")
    ap.add_argument("--audit-gpu", action="store_true", help="Analyze duplicate meshes/textures and top GPU hogs without writing patch_N")
    ap.add_argument("--max-gpu-mb", type=float, default=1000.0, help="Boot DataGPU budget in MB (default 1000.0)")
    ap.add_argument("--index-only", action="store_true", help="Only build the .hd2i stream index (no patch_N rebuild)")
    ap.add_argument("--add-enemies", action="store_true")
    ap.add_argument("--preview-png", default=None)
    ap.add_argument("--no-fast", action="store_true", help="Disable numpy/Pillow acceleration and use pure-Python fallback")
    args = ap.parse_args()

    global USE_FAST_LIBS
    if args.no_fast:
        USE_FAST_LIBS = False

    t_build_start = time.perf_counter()

    tile_tex_size = args.tex_size if args.tex_size is not None else args.tile_tex_size
    if not (2 <= args.grid <= 255):
        raise ValueError("--grid must be 2..255 (u16 index limit)")
    if not (1 <= args.tiles <= 4):
        raise ValueError("--tiles must be 1..4")
    if tile_tex_size not in (256, 512, 1024, 2048):
        raise ValueError("--tile-tex-size must be 256, 512, 1024, or 2048")

    patch_idx = args.patch_index if args.patch_index is not None else (2 if args.terrain_only else 1)
    if patch_idx < 0:
        raise ValueError("--patch-index must be >= 0")

    os.makedirs(args.dump_dir, exist_ok=True)
    log_path = os.path.join(args.dump_dir, "build_replay_log.txt")
    orig_stdout = sys.stdout
    log_f = open(log_path, "w", encoding="ascii", errors="replace")
    sys.stdout = _TeeStream(orig_stdout, log_f)
    try:
        np_ver = getattr(np, "__version__", "no") if USE_FAST_LIBS and np is not None else "off"
        pil_ver = getattr(_PIL_Image, "__version__", "ok") if USE_FAST_LIBS and _PIL_Image is not None else "off"
        lz4_state = "on" if brp.HAS_LZ4 else "off (tip: pip install lz4)"
        print(f"[+] Accelerators: numpy={np_ver} Pillow={pil_ver} lz4={lz4_state}")

        if args.index_only:
            replay_path = pick_replay_file(args.dump_dir, args.replay)
            print(f"[+] Replay:  {replay_path} ({os.path.getsize(replay_path)/1048576:.2f} MB)")
            idx_path, n_ticks, idx_max_t = write_replay_stream_index(replay_path)
            print(f"[+] Wrote {idx_path} ({os.path.getsize(idx_path)/1024:.1f} KB, ticks={n_ticks}, max_t={idx_max_t:.2f}s)")
            print(f"    Log    = {log_path}")
            return

        data_dir = brp.find_game_data_dir(args.game_data)
        if args.inspect_material and not args.terrain_only and args.replay is None:
            dd = brp.HD2DataDir(data_dir)
            try:
                dd.build_or_load_index()
                inspect_material_slots(dd, BASE_MAT_ID)
            finally:
                dd.close()
            return

        replay_path = None if (args.terrain_only and not args.audit_gpu) else pick_replay_file(args.dump_dir, args.replay)
        idx_info = None
        if replay_path:
            print(f"[+] Replay:  {replay_path} ({os.path.getsize(replay_path)/1048576:.2f} MB)")
            idx_path, n_ticks, idx_max_t, idx_reused = ensure_replay_stream_index(replay_path)
            idx_info = (idx_path, n_ticks, idx_max_t, idx_reused)
            idx_tag = "reused" if idx_reused else "indexed"
            print(f"[+] Index:   {idx_path} ({os.path.getsize(idx_path)/1024:.1f} KB, ticks={n_ticks}, max_t={idx_max_t:.2f}s, {idx_tag})")

        if args.audit_gpu:
            dd = brp.HD2DataDir(data_dir)
            try:
                dd.build_or_load_index()
                resolver = brp.DependencyResolver(dd)
                skip_units = brp.collect_ship_resident_units(dd) | brp.GIZMO_UNIT_HASHES
                raw_spawns, raw_statics, static_counts = _parse_replay_hashes_detail(idx_info[0])
                spawns = [u for u in raw_spawns if u not in skip_units]
                statics = [u for u in raw_statics if u not in skip_units and u not in BLOAT_STATIC_HASHES]
                print(f"[*] Match units: spawns={len(raw_spawns)}->{len(spawns)} statics={len(raw_statics)}->{len(statics)}")
                audit_replay_gpu(dd, resolver, spawns, statics, static_counts)
            finally:
                dd.close()
            print(f"    Log    = {log_path}")
            return

        t_terrain0 = time.perf_counter()
        kind, mpath, bare_key, height_order, color_order, shots = load_latest_terrain_capture(args.dump_dir)
        print(f"[+] Terrain: {mpath} ({kind}, bare='{bare_key}', heights={height_order}, color={color_order})")

        bare_shot = shots[bare_key]
        height_entries = []
        for hk in height_order:
            hs = shots[hk]
            hw, hh, hvals = load_depth_dds(hs["depth_path"])
            height_entries.append((hs, hw, hh, hvals))

        full_n = args.tiles * (args.grid - 1) + 1
        tcx, tcy, tradius = 0.0, 0.0, args.radius
        if idx_info is not None and not args.no_auto_bounds:
            tcx, tcy, tradius, n_samp = compute_played_bounds(idx_info[0], replay_path, args.radius)
            if n_samp > 0 and tradius < args.radius:
                gain = args.radius / tradius
                print(f"[*] Played bounds: center=({tcx:.1f}, {tcy:.1f}) radius={tradius:.1f}m "
                      f"(vs {args.radius:.0f}m fixed -> {gain:.2f}x sharper, {n_samp} ticks sampled)")
        raw_z_grid, z_ocean, step, hits, repaired = build_bare_height_grid(
            bare_shot, height_entries, full_n, tradius, cx=tcx, cy=tcy
        )
        mesh_z_grid = apply_terrain_inset(
            raw_z_grid, full_n, step, z_ocean=z_ocean,
            z_offset=args.z_offset, slope_inset=args.slope_inset,
        )
        print(f"[*] Heightmap: {full_n}x{full_n} ({args.tiles}x{args.tiles} tiles of {args.grid}x{args.grid}) "
              f"step={step:.3f}m hits={hits}/{full_n*full_n} repaired={repaired} ocean_z={z_ocean:.2f} "
              f"inset=(z_offset={args.z_offset:+.2f}m, slope_inset={args.slope_inset:.2f})")

        color_entries = []
        for ck in color_order:
            cs = shots[ck]
            dw, dh, dvals = load_depth_dds(cs["depth_path"])
            gw, gh, gb0 = load_rgba_dds(cs["gb0_path"])
            if dw != gw or dh != gh:
                continue
            tan_y = math.tan(cs["vfov"] * 0.5)
            tan_x = tan_y * (dw / dh)
            color_entries.append((cs, dw, dh, tan_x, tan_y, dvals, gb0))

        if patch_idx > 0:
            prev_patch = os.path.join(data_dir, f"9ba626afa44a3aa3.patch_{patch_idx - 1}")
            if not os.path.isfile(prev_patch):
                print(f"[!] WARNING: patch_{patch_idx - 1} not found in {data_dir}; "
                      "Stingray stops loading patch_N at the first missing number.")

        out_base = os.path.join(data_dir, f"9ba626afa44a3aa3.patch_{patch_idx}")
        dd = brp.HD2DataDir(data_dir)
        try:
            dd.build_or_load_index()
            if args.inspect_material:
                inspect_material_slots(dd, BASE_MAT_ID)

            resolver = brp.DependencyResolver(dd)
            ship_units = brp.collect_ship_resident_units(dd)
            skip_units = ship_units | brp.GIZMO_UNIT_HASHES

            overrides, tmeta, preview_srgb = build_custom_terrain_tiles(
                dd, bare_shot, mesh_z_grid, args.tiles, args.grid, tradius, tile_tex_size,
                color_entries, f"{kind}_{bare_key}", z_ocean=z_ocean,
                color_space=args.color_space, use_mips=args.mips, color_z_grid=raw_z_grid,
                cx=tcx, cy=tcy,
            )
            if args.preview_png:
                pw = args.tiles * tile_tex_size
                write_png_rgba(args.preview_png, pw, pw, preview_srgb)
                print(f"[+] Wrote preview PNG: {args.preview_png} ({pw}x{pw})")
            print(f"[*] Textured terrain: {args.tiles}x{args.tiles} tiles nv={tmeta['nv']} ni={tmeta['ni']} "
                  f"mesh_gpu={tmeta['mesh_gpu']/1024:.1f}KB tex={tile_tex_size}x{tile_tex_size}x{tmeta['mips']}mips/tile "
                  f"({args.tiles*tile_tex_size}x{args.tiles*tile_tex_size} eff) dxgi={tmeta['dxgi']} "
                  f"tex_gpu={tmeta['tex_gpu']/1048576:.2f}MB z=[{tmeta['min_z']:.2f}, {tmeta['max_z']:.2f}] "
                  f"({time.perf_counter() - t_terrain0:.2f}s)")

            # Include vanilla plane_primitive deps (base material 125d585889a0cfba + default PBR maps).
            selected = set(resolver.deps_for_unit(TERRAIN_MESH_UNIT_ID))

            spawn_pkg_hits = 0
            added_statics = 0
            statics = []
            added_enemies = 0
            hkik_cache = {}
            zero_sm_units = set()
            unit_aliases = []

            if not args.terrain_only:
                static_bounds = (
                    (tcx - tradius - 5.0, tcx + tradius + 5.0, tcy - tradius - 5.0, tcy + tradius + 5.0)
                    if tradius < args.radius else None
                )
                raw_spawns, raw_statics = parse_replay_hashes(idx_info[0], bounds=static_bounds)
                spawns = [u for u in raw_spawns if u not in skip_units]
                statics = [u for u in raw_statics if u not in skip_units and u not in BLOAT_STATIC_HASHES]
                print(f"[*] Match units: spawns={len(raw_spawns)}->{len(spawns)} statics={len(raw_statics)}->{len(statics)}")

                target_sm_units = {}
                for u in spawns:
                    selected |= resolver.deps_for_unit(u)
                    if brp.unit_has_hkik(dd, u, hkik_cache):
                        continue
                    ub = dd.read_res(u, brp.TYPE_UNIT, 0)
                    if len(ub) >= 40:
                        sm_id = struct.unpack_from("<Q", ub, 32)[0]
                        if sm_id:
                            target_sm_units[u] = sm_id

                if target_sm_units:
                    anim_deps, spawn_pkg_hits = collect_unit_anim_deps(dd, target_sm_units)
                    selected |= anim_deps

                max_gpu_bytes = int(args.max_gpu_mb * 1024 * 1024)
                cur_m, cur_s, cur_g = brp.sum_sizes(dd, selected)
                cur_g += tmeta["mesh_gpu"] + tmeta["tex_gpu"]
                for u in statics:
                    deps = resolver.deps_for_unit(u)
                    delta = deps - selected
                    if not delta:
                        added_statics += 1
                        continue
                    dm, ds, dg = brp.sum_sizes(dd, delta)
                    if cur_g + dg <= max_gpu_bytes:
                        selected |= delta
                        cur_m += dm
                        cur_s += ds
                        cur_g += dg
                        added_statics += 1

                if len(statics) > 0 and added_statics < len(statics):
                    print(
                        f"[!] WARNING: GPU cap --max-gpu-mb={args.max_gpu_mb:.0f} MB skipped "
                        f"{len(statics) - added_statics}/{len(statics)} static asset types "
                        f"(used {cur_g/1048576:.1f} MB). Pass a higher --max-gpu-mb if needed."
                    )

                if args.add_enemies:
                    enemy_closures, _ = brp.collect_official_enemy_closures(dd, resolver, skip_units)
                    per_pkg = []
                    for pname, pid, pkg_units, deps in enemy_closures:
                        _, _, ug = brp.sum_sizes(dd, deps)
                        per_pkg.append((ug, deps))
                    per_pkg.sort(key=lambda x: x[0])
                    for _, deps in per_pkg:
                        delta = deps - selected
                        if not delta:
                            added_enemies += 1
                            continue
                        dm, ds, dg = brp.sum_sizes(dd, delta)
                        if cur_g + dg <= max_gpu_bytes:
                            selected |= delta
                            cur_m += dm
                            cur_s += ds
                            cur_g += dg
                            added_enemies += 1

                zero_sm_units = {
                    nid for (nid, tid) in selected
                    if tid == brp.TYPE_UNIT and brp.unit_has_hkik(dd, nid, hkik_cache)
                }
                # Verify/prune vanilla closures BEFORE cloning HKIK units under replay hashes.
                selected, pruned = brp.prune_or_verify_complete(dd, selected, zero_sm_units=zero_sm_units)
                for p_uid, p_reason in pruned:
                    print(f"    [prune] {p_uid:016x}: {p_reason}")

                hkik_overrides, unit_aliases = build_hkik_replay_clones(dd, selected, zero_sm_units)
                overrides.update(hkik_overrides)

            selected |= set(overrides.keys())

            print(f"[+] Packing {len(selected)} resources into patch_{patch_idx} "
                  f"(terrain_only={args.terrain_only}, spawn_pkgs={spawn_pkg_hits}, "
                  f"statics={added_statics}/{len(statics)}, enemies={added_enemies}, hkik_clones={len(unit_aliases)})...")
            nt, nf, main_sz, stream_sz, gpu_sz, ams, ags = write_patch_triad_safe(
                dd, selected, out_base, zero_sm_units=None, overrides=overrides
            )
            magic, a_nt, a_nf, oob, _, _, _ = audit_patch_triad(out_base)
            print(f"[+] Wrote {out_base}")
            print(f"[+] Audit PASS: magic={magic:#010x} types={a_nt} files={a_nf} OOB={oob}")
            if not args.terrain_only and patch_idx == 1:
                removed_p2 = 0
                p2_base = os.path.join(data_dir, "9ba626afa44a3aa3.patch_2")
                for ext in ("", ".stream", ".gpu_resources"):
                    p2_file = p2_base + ext
                    if os.path.isfile(p2_file):
                        try:
                            os.remove(p2_file)
                            removed_p2 += 1
                        except OSError as exc:
                            print(f"[!] WARNING: could not remove stale {p2_file}: {exc}")
                if removed_p2 > 0:
                    print(f"[+] Removed stale patch_2 override ({removed_p2} file(s)) so patch_1 terrain stays active")
            print(f"    Main   = {main_sz/1048576:.2f} MB (boot RAM ams={ams/1048576:.2f} MB)")
            print(f"    GPU    = {gpu_sz/1048576:.2f} MB (boot GPU ags={ags/1048576:.2f} MB)")
            print(f"    Stream = {stream_sz/1048576:.2f} MB")
            print(f"    Log    = {log_path}")

            meta_path = os.path.join(args.dump_dir, "replay_terrain_meta.txt")
            with open(meta_path, "w", encoding="ascii") as mf:
                mf.write(
                    f"META|{tmeta['ref_x']:.3f}|{tmeta['ref_y']:.3f}|{tmeta['ref_z']:.3f}|"
                    f"{tmeta['ox']:.3f}|{tmeta['oy']:.3f}|{tmeta['step']:.3f}|"
                    f"{tmeta['nx']}|{tmeta['ny']}|"
                    f"{tmeta['min_z']:.3f}|{tmeta['max_z']:.3f}|"
                    f"{tmeta['nv']}|{tmeta['ni']}|{tmeta['source']}\n"
                )
                for uid in tmeta["tile_unit_ids"]:
                    mf.write(f"TILE|{uid:016x}|0.000|0.000|0.000\n")
            print(f"[+] Wrote {meta_path}")

            if not args.terrain_only:
                alias_path = os.path.join(args.dump_dir, "replay_unit_aliases.txt")
                with open(alias_path, "w", encoding="ascii") as af:
                    for orig_uid, clone_uid in unit_aliases:
                        af.write(f"ALIAS|{orig_uid:016x}|{clone_uid:016x}\n")
                print(f"[+] Wrote {alias_path} ({len(unit_aliases)} HKIK replay clones)")
            print(f"[+] Done in {time.perf_counter() - t_build_start:.2f}s")
        finally:
            dd.close()
    finally:
        sys.stdout = orig_stdout
        log_f.close()


if __name__ == "__main__":
    main()
