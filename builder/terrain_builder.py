#!/usr/bin/env python3
"""GPU depth/albedo terrain mesh and DX10 texture builder for HD2ReplayMod."""

import array
import math
import os
import struct
import sys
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
if HERE not in sys.path:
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

MAT_TERRAIN_NAME = "custom/hd2_replay_terrain_mat"
TEX_TERRAIN_NAME = "custom/hd2_replay_terrain_color"
MAT_TERRAIN_ID = brp.resource_hash(MAT_TERRAIN_NAME)
TEX_TERRAIN_ID = brp.resource_hash(TEX_TERRAIN_NAME)

SRGB_LUT = [min(255, int(round(((i / 255.0) ** (1.0 / 2.2)) * 255.0))) for i in range(256)]
SRGB_LUT_NP = np.array(SRGB_LUT, dtype=np.uint8) if np is not None else None


def set_fast_libs(enabled):
    """Enable or disable numpy/Pillow fast paths at runtime."""
    global USE_FAST_LIBS
    USE_FAST_LIBS = bool(enabled) and (np is not None)


def _use_np():
    return USE_FAST_LIBS and (np is not None)


def encode_cartesian_normal(nx, ny, nz):
    """Encode unit normal into Stingray R10G10B10A2_UNORM Cartesian layout (n * 0.5 + 0.5)."""
    # Encode Cartesian R10G10B10A2_UNORM normals (n * 0.5 + 0.5). Do not use octahedral packing.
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


def make_texture_header(w, h, num_mips=1, dxgi=29):
    """Build 340B Stingray DX10 texture header (DataGPU resident, arraySize=1)."""
    # Build a 340-byte DX10 DDS header with arraySize=1. Do not clone vanilla arraySize=2 headers.
    head = struct.pack("<III", 0, 0, 0xFFFFFFFF) + b"\x00" * 180
    is_bc = dxgi in (71, 72)
    flags = (0x21000 if num_mips > 1 else 0x1000) | (0x7 if is_bc else 0xF)
    caps = 0x401008 if num_mips > 1 else 0x1000
    pitch = 0 if is_bc else w * 4
    dds = b"DDS " + struct.pack("<7I", 124, flags, h, w, pitch, 0, num_mips) + b"\x00" * 44
    dds += struct.pack("<2I4s5I", 32, 4, b"DX10", 0, 0, 0, 0, 0)
    dds += struct.pack("<5I", caps, 0, 0, 0, 0)
    dds += struct.pack("<5I", dxgi, 3, 0, 1, 0)
    assert len(head) + len(dds) == 340
    return head + dds


def make_rgba8_texture_header(w, h, num_mips=1, dxgi=29):
    """Backward-compatible wrapper for make_texture_header."""
    return make_texture_header(w, h, num_mips=num_mips, dxgi=dxgi)


def _resolve_terrain_tex_format(color_space, tex_format):
    """Return (dxgi, encode_srgb) for supported terrain color spaces and formats."""
    if tex_format not in ("bc1", "rgba8"):
        raise ValueError(f"Unsupported terrain texture format: {tex_format}")
    encode_srgb = color_space != "linear"
    if tex_format == "bc1":
        dxgi = 72 if color_space == "srgb" else 71
    else:
        dxgi = 29 if color_space == "srgb" else 28
    return dxgi, encode_srgb


def _encode_bc1_np(rgba, w, h):
    """Vectorized opaque 4-color BC1/DXT1 encoder for RGBA8 inputs."""
    arr = rgba if (isinstance(rgba, np.ndarray) and rgba.ndim == 3) else np.frombuffer(rgba, dtype=np.uint8).reshape(h, w, 4)
    rgb = arr[..., :3]
    pad_w = (w + 3) & ~3
    pad_h = (h + 3) & ~3
    if pad_w != w or pad_h != h:
        padded = np.empty((pad_h, pad_w, 3), dtype=np.uint8)
        padded[:h, :w] = rgb
        if pad_w > w:
            padded[:h, w:] = rgb[:, w - 1:w]
        if pad_h > h:
            padded[h:, :] = padded[h - 1:h, :]
        rgb = padded

    blk = rgb.reshape(pad_h // 4, 4, pad_w // 4, 4, 3).transpose(0, 2, 1, 3, 4).reshape(-1, 16, 3).astype(np.int32)
    min_rgb = blk.min(axis=1)
    max_rgb = blk.max(axis=1)
    inset = (max_rgb - min_rgb) >> 4
    c_max = max_rgb - inset
    c_min = min_rgb + inset

    c0 = ((c_max[:, 0] >> 3) << 11) | ((c_max[:, 1] >> 2) << 5) | (c_max[:, 2] >> 3)
    c1 = ((c_min[:, 0] >> 3) << 11) | ((c_min[:, 1] >> 2) << 5) | (c_min[:, 2] >> 3)

    # Force 4-color opaque BC1 mode (c0 > c1) on non-flat blocks.
    swap = c0 < c1
    if swap.any():
        c0_s = c0[swap].copy()
        c0[swap] = c1[swap]
        c1[swap] = c0_s

    def _expand565(c):
        r5 = (c >> 11) & 0x1F
        g6 = (c >> 5) & 0x3F
        b5 = c & 0x1F
        return np.stack(((r5 << 3) | (r5 >> 2), (g6 << 2) | (g6 >> 4), (b5 << 3) | (b5 >> 2)), axis=1)

    p0 = _expand565(c0)
    p1 = _expand565(c1)
    p2 = (2 * p0 + p1 + 1) // 3
    p3 = (p0 + 2 * p1 + 1) // 3

    best_d = np.sum((blk - p0[:, None, :]) ** 2, axis=2)
    best_idx = np.zeros((blk.shape[0], 16), dtype=np.uint32)
    for k, pk in ((1, p1), (2, p2), (3, p3)):
        dk = np.sum((blk - pk[:, None, :]) ** 2, axis=2)
        better = dk < best_d
        if better.any():
            best_d[better] = dk[better]
            best_idx[better] = k

    bits = np.zeros(blk.shape[0], dtype=np.uint32)
    for i in range(16):
        bits |= best_idx[:, i] << (2 * i)
    # Index 3 maps to alpha in 3-color mode when c0 == c1, so clamp flat blocks to index 0.
    bits[c0 == c1] = 0

    out = np.empty(blk.shape[0], dtype=[("c0", "<u2"), ("c1", "<u2"), ("bits", "<u4")])
    out["c0"] = c0.astype("<u2")
    out["c1"] = c1.astype("<u2")
    out["bits"] = bits.astype("<u4")
    return out.tobytes()


def _encode_bc1_py(rgba, w, h):
    """Pure-Python opaque 4-color BC1/DXT1 encoder for RGBA8 bytes."""
    pad_w = (w + 3) & ~3
    pad_h = (h + 3) & ~3
    out = bytearray((pad_w // 4) * (pad_h // 4) * 8)
    out_i = 0
    row_stride = w * 4
    max_x = w - 1
    max_y = h - 1
    blk = [None] * 16

    for by in range(0, pad_h, 4):
        for bx in range(0, pad_w, 4):
            min_r = min_g = min_b = 255
            max_r = max_g = max_b = 0
            pi = 0
            for dy in range(4):
                sy = by + dy
                if sy > max_y:
                    sy = max_y
                row_off = sy * row_stride
                for dx in range(4):
                    sx = bx + dx
                    if sx > max_x:
                        sx = max_x
                    off = row_off + sx * 4
                    r = rgba[off]
                    g = rgba[off + 1]
                    b = rgba[off + 2]
                    blk[pi] = (r, g, b)
                    pi += 1
                    if r < min_r: min_r = r
                    if r > max_r: max_r = r
                    if g < min_g: min_g = g
                    if g > max_g: max_g = g
                    if b < min_b: min_b = b
                    if b > max_b: max_b = b

            ir = (max_r - min_r) >> 4
            ig = (max_g - min_g) >> 4
            ib = (max_b - min_b) >> 4
            c0_r = max_r - ir
            c0_g = max_g - ig
            c0_b = max_b - ib
            c1_r = min_r + ir
            c1_g = min_g + ig
            c1_b = min_b + ib

            c0 = ((c0_r >> 3) << 11) | ((c0_g >> 2) << 5) | (c0_b >> 3)
            c1 = ((c1_r >> 3) << 11) | ((c1_g >> 2) << 5) | (c1_b >> 3)
            if c0 < c1:
                c0, c1 = c1, c0

            if c0 == c1:
                struct.pack_into("<HHI", out, out_i, c0, c1, 0)
                out_i += 8
                continue

            r0 = ((c0 >> 11) & 0x1F) << 3
            r0 |= r0 >> 5
            g0 = ((c0 >> 5) & 0x3F) << 2
            g0 |= g0 >> 6
            b0 = (c0 & 0x1F) << 3
            b0 |= b0 >> 5

            r1 = ((c1 >> 11) & 0x1F) << 3
            r1 |= r1 >> 5
            g1 = ((c1 >> 5) & 0x3F) << 2
            g1 |= g1 >> 6
            b1 = (c1 & 0x1F) << 3
            b1 |= b1 >> 5

            pal = (
                (r0, g0, b0),
                (r1, g1, b1),
                ((2 * r0 + r1 + 1) // 3, (2 * g0 + g1 + 1) // 3, (2 * b0 + b1 + 1) // 3),
                ((r0 + 2 * r1 + 1) // 3, (g0 + 2 * g1 + 1) // 3, (b0 + 2 * b1 + 1) // 3),
            )

            bits = 0
            for i in range(16):
                r, g, b = blk[i]
                best_k = 0
                dr = r - r0
                dg = g - g0
                db = b - b0
                best_d = dr * dr + dg * dg + db * db
                for k in range(1, 4):
                    pr, pg, pb = pal[k]
                    dr = r - pr
                    dg = g - pg
                    db = b - pb
                    d = dr * dr + dg * dg + db * db
                    if d < best_d:
                        best_d = d
                        best_k = k
                bits |= best_k << (2 * i)

            struct.pack_into("<HHI", out, out_i, c0, c1, bits)
            out_i += 8
    return bytes(out)


def encode_bc1(rgba, w, h):
    """Compress RGBA8 image bytes or array into BC1/DXT1 4x4 blocks."""
    if _use_np():
        return _encode_bc1_np(rgba, w, h)
    raw = rgba.tobytes() if hasattr(rgba, "tobytes") else rgba
    return _encode_bc1_py(raw, w, h)


def _destride_rows(arr_flat, w, h, channels):
    """Trim GPU row-pitch padding when width is not 8-pixel aligned."""
    stride_w = (w + 7) & ~7
    if stride_w == w:
        return arr_flat
    if _use_np() and isinstance(arr_flat, np.ndarray):
        n_rows = min(h, (arr_flat.size // channels) // stride_w)
        if n_rows <= 0:
            return arr_flat
        if channels == 1:
            out = np.empty((h, w), dtype=arr_flat.dtype)
            out[:n_rows] = arr_flat[:n_rows * stride_w].reshape(n_rows, stride_w)[:, :w]
        else:
            out = np.empty((h, w, channels), dtype=arr_flat.dtype)
            out[:n_rows] = arr_flat[:n_rows * stride_w * channels].reshape(n_rows, stride_w, channels)[:, :w, :]
        if n_rows < h:
            out[n_rows:] = out[n_rows - 1]
        return out
    row_bytes = w * channels
    stride_bytes = stride_w * channels
    n_rows = min(h, len(arr_flat) // stride_bytes)
    if n_rows <= 0:
        return arr_flat
    chunks = [arr_flat[r * stride_bytes:r * stride_bytes + row_bytes] for r in range(n_rows)]
    while len(chunks) < h:
        chunks.append(chunks[-1])
    return b"".join(chunks)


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
        arr = np.frombuffer(raw, dtype="<f4", count=w * h)
        out = _destride_rows(arr, w, h, 1) if (w & 7) else arr.reshape(h, w)
        return w, h, out.copy()
    raw = _destride_rows(raw, w, h, 4) if (w & 7) else raw
    arr = array.array("f")
    arr.frombytes(raw)
    if sys.byteorder != "little":
        arr.byteswap()
    return w, h, arr


def load_rgba_dds(path):
    # gbuffer0 writes a dxgi=28 header, but its payload uses linear BGRA8 bytes.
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
        arr = np.frombuffer(raw, dtype=np.uint8, count=w * h * 4)
        out = _destride_rows(arr, w, h, 4) if (w & 7) else arr.reshape(h, w, 4)
        return w, h, out.copy()
    return w, h, (_destride_rows(raw, w, h, 4) if (w & 7) else raw)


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

    # Evaluate close/mid shots first; use high-altitude overviews only where close shots lack coverage.
    close_entries = [e for e in height_entries if (e[0]["az"] - drz) < 900.0]
    far_entries = [e for e in height_entries if (e[0]["az"] - drz) >= 900.0]
    tiers = (close_entries, far_entries) if close_entries else (height_entries,)

    for tier_idx, tier_entries in enumerate(tiers):
        need_mask = None
        if tier_idx > 0:
            need_mask = ~np.isfinite(z_best)
            if not need_mask.any():
                break

        for shot, dw, dh, dvals in tier_entries:
            d2d = dvals if (isinstance(dvals, np.ndarray) and dvals.ndim == 2) else np.asarray(dvals, dtype=np.float32).reshape(dh, dw)
            tan_y = math.tan(shot["vfov"] * 0.5)
            tan_x = tan_y * (dw / dh)
            ax, ay, az = shot["ax"], shot["ay"], shot["az"]
            max_d = max(100.0, az - min_z)
            hx = max_d * tan_x + 15.0
            hy = max_d * tan_y + 15.0
            mask = (wx2 >= ax - hx) & (wx2 <= ax + hx) & (wy2 >= ay - hy) & (wy2 <= ay + hy)
            if need_mask is not None:
                mask &= need_mask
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
    has_close = any((s["az"] - drz) < 900.0 for s, _, _, _ in height_entries)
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
            (not has_close) or ((az - drz) < 900.0),
        ))

    for gy in range(grid_n):
        wy = oy + gy * step
        row = gy * grid_n
        row_close = [p for p in prep if p[18] and p[9] <= wy <= p[10]]
        row_far = [p for p in prep if (not p[18]) and p[9] <= wy <= p[10]]
        for gx in range(grid_n):
            wx = ox + gx * step
            # Evaluate close/mid shots first; fall back to high-altitude overviews on misses.
            z_best = None
            for tier_cands in (row_close, row_far):
                if not tier_cands or z_best is not None:
                    continue
                for shot, dw, dh, dvals, ax, ay, az, x0b, x1b, _, _, cx_off, cy_off, sx, sy, d_init, wm1, hm1, _ in tier_cands:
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


def _tile_cull_and_axes(tex_size, x_min, x_max, y_min, y_max, uv_pad):
    """Compute shot frustum cull bounds and per-texel world axis coordinates."""
    if uv_pad > 0.0:
        uv_span = 1.0 - 2.0 * uv_pad
        pad_ratio = uv_pad / uv_span
        margin_x = (x_max - x_min) * pad_ratio
        margin_y = (y_max - y_min) * pad_ratio
        cull = (x_min - margin_x, x_max + margin_x, y_min - margin_y, y_max + margin_y)
        step_x = (x_max - x_min) / (tex_size * uv_span)
        step_y = (y_max - y_min) / (tex_size * uv_span)
        x_start = x_min + ((0.5 / tex_size) - uv_pad) / uv_span * (x_max - x_min)
        y_start = y_max - ((0.5 / tex_size) - uv_pad) / uv_span * (y_max - y_min)
        return cull, x_start, step_x, y_start, step_y
    cull = (x_min, x_max, y_min, y_max)
    step_x = (x_max - x_min) / (tex_size - 1)
    step_y = (y_max - y_min) / (tex_size - 1)
    return cull, x_min, step_x, y_max, step_y


def _build_terrain_rgba_bounds_np(
    tex_size, x_min, x_max, y_min, y_max, radius, z_grid, grid_n, color_entries,
    z_ocean=None, color_space="linear", use_mips=True, tex_format="bc1",
    uv_pad=0.0, cx=0.0, cy=0.0
):
    z2 = np.asarray(z_grid, dtype=np.float64).reshape(grid_n, grid_n)
    gm1 = grid_n - 1
    grid_scale = gm1 / (2.0 * radius)
    ox = cx - radius
    oy = cy - radius

    (cx_min, cx_max, cy_min, cy_max), x_start, step_x, y_start, step_y = _tile_cull_and_axes(
        tex_size, x_min, x_max, y_min, y_max, uv_pad
    )
    wx_1d = x_start + np.arange(tex_size, dtype=np.float64) * step_x
    wy_1d = y_start - np.arange(tex_size, dtype=np.float64) * step_y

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
        if ax + hx < cx_min or ax - hx > cx_max or ay + hy < cy_min or ay - hy > cy_max:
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
    preview_arr = SRGB_LUT_NP[top_rgba]
    preview_srgb = preview_arr.tobytes()

    dxgi, encode_srgb = _resolve_terrain_tex_format(color_space, tex_format)

    num_mips = (int(math.log2(tex_size)) + 1) if use_mips else 1
    gpu_mips = bytearray()
    cur_arr = top_rgba
    for level in range(num_mips):
        ch, cw = cur_arr.shape[:2]
        if encode_srgb:
            mip_arr = preview_arr if level == 0 else SRGB_LUT_NP[cur_arr]
        else:
            mip_arr = cur_arr
        gpu_mips.extend(_encode_bc1_np(mip_arr, cw, ch) if tex_format == "bc1" else mip_arr.tobytes())
        if level + 1 < num_mips:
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
    z_ocean=None, color_space="linear", use_mips=True, tex_format="bc1",
    uv_pad=0.0, cx=0.0, cy=0.0
):
    """Sample gbuffer0 linear BGRA into RGBA8/BC1 buffer for world rectangle [x_min..x_max, y_min..y_max].

    Row 0 = North (wy = y_max, v=0); Row tex_size-1 = South (wy = y_min, v=1).
    """
    if _use_np():
        return _build_terrain_rgba_bounds_np(
            tex_size, x_min, x_max, y_min, y_max, radius, z_grid, grid_n, color_entries,
            z_ocean=z_ocean, color_space=color_space, use_mips=use_mips, tex_format=tex_format,
            uv_pad=uv_pad, cx=cx, cy=cy,
        )
    top_linear = bytearray(tex_size * tex_size * 4)
    (cx_min, cx_max, cy_min, cy_max), x_start, step_x, y_start, step_y = _tile_cull_and_axes(
        tex_size, x_min, x_max, y_min, y_max, uv_pad
    )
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
        if ax + hx < cx_min or ax - hx > cx_max or ay + hy < cy_min or ay - hy > cy_max:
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
        wy = y_start - ty * step_y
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
            wx = x_start + tx * step_x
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

    dxgi, encode_srgb = _resolve_terrain_tex_format(color_space, tex_format)

    num_mips = (int(math.log2(tex_size)) + 1) if use_mips else 1
    gpu_mips = bytearray()
    cur_buf = top_linear
    cur_w = tex_size
    cur_h = tex_size
    for level in range(num_mips):
        if encode_srgb:
            mip_bytes = preview_srgb if level == 0 else bytes(map(lut.__getitem__, cur_buf))
        else:
            mip_bytes = bytes(cur_buf)
        gpu_mips.extend(_encode_bc1_py(mip_bytes, cur_w, cur_h) if tex_format == "bc1" else mip_bytes)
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


def build_terrain_rgba(tex_size, radius, z_grid, grid_n, color_entries, z_ocean=None, color_space="linear", use_mips=True, tex_format="bc1"):
    return build_terrain_rgba_bounds(
        tex_size, -radius, radius, -radius, radius, radius,
        z_grid, grid_n, color_entries, z_ocean=z_ocean,
        color_space=color_space, use_mips=use_mips, tex_format=tex_format,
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

        # Map world (wx, wy, wz) to local (wx, wz, -wy) to invert the plane_primitive JointList.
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
    source_tag, z_ocean=None, color_space="linear", use_mips=True, tex_format="bc1",
    color_z_grid=None, cx=0.0, cy=0.0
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
    # Inset multi-tile UVs by 1/256 (exact in float16) so WRAP samplers read neighbor pixels, not opposite edges.
    uv_pad = (1.0 / 256.0) if tiles > 1 else 0.0
    uv_span = 1.0 - 2.0 * uv_pad
    use_np_mesh = _use_np() and isinstance(positions, np.ndarray)
    if use_np_mesh:
        u_1d = (uv_pad + uv_span * (np.arange(tile_grid, dtype=np.float64) / (tile_grid - 1))).astype("<f2")[None, :]
        v_1d = ((1.0 - uv_pad) - uv_span * (np.arange(tile_grid, dtype=np.float64) / (tile_grid - 1))).astype("<f2")[:, None]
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
                    v = (1.0 - uv_pad) - uv_span * (ly / (tile_grid - 1))
                    row = (iy0 + ly) * full_n
                    for lx in range(tile_grid):
                        fi = row + (ix0 + lx)
                        wx, wy, wz = positions[fi]
                        pn = packed_nrms[fi]
                        u = uv_pad + uv_span * (lx / (tile_grid - 1))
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
                z_ocean=z_ocean, color_space=color_space, use_mips=use_mips, tex_format=tex_format,
                uv_pad=uv_pad, cx=cx, cy=cy,
            )
            overrides[(tid, brp.TYPE_TEXTURE)] = (
                make_texture_header(tile_tex_size, tile_tex_size, num_mips=num_mips, dxgi=dxgi),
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
        "mips": num_mips, "dxgi": dxgi, "tex_format": tex_format,
    }
    if tiles == 1:
        prev_out = single_preview
    elif preview_arr is not None:
        prev_out = preview_arr.tobytes()
    else:
        prev_out = bytes(preview_srgb)
    return overrides, meta, prev_out


