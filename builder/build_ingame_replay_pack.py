#!/usr/bin/env python3
"""Pure-Python in-game HD2 replay patch_N builder.

Combines:
  1. Seamless tiled GPU bare-terrain heightmap (terrain_builder.py)
  2. .hd2i seek index and played-area bounds (replay_index.py)
  3. Native HD2 unit closures and HKIK clones packed into patch_N (build_replay_pack.py)

Pure Python 3 stdlib, plain ASCII only. Zero external executables / zero required pip deps.
"""

import argparse
import hashlib
import math
import os
import struct
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import build_replay_pack as brp  # noqa: E402
import replay_index as ridx      # noqa: E402
import terrain_builder as tb     # noqa: E402

BLOAT_STATIC_HASHES = {
    0xABE96764D020CB9A,  # content/art_shared/skydome/planets/isosphere_planet (15 MB skybox)
    0x24C8EAF5C4695696,  # content/fac_helldivers/hellpod/hellpod_lid/hellpod_lid (21 MB lid GG)
}

THEATER_LIGHT_SRC_ID = 0x6C86C7947576CAF8  # core/units/light_source (omni light unit)
THEATER_LIGHT_UNIT_ID = brp.resource_hash("custom/hd2_theater_omni_light")

QUALITY_PRESETS = {
    1: (3, 1024),  # 3x3 tiles x 1024 (3072x3072 eff, ~6.0 MB BC1)
    2: (3, 2048),  # 3x3 tiles x 2048 (6144x6144 eff, ~24.0 MB BC1)
    3: (4, 2048),  # 4x4 tiles x 2048 (8192x8192 eff, ~42.7 MB BC1 + denser mesh)
}


def build_theater_light_override(dd):
    """Clone core/units/light_source as a wide bright Theater omni light."""
    key = (THEATER_LIGHT_SRC_ID, brp.TYPE_UNIT)
    if key not in dd.best_loc:
        return {}
    m_data = dd.read_res(THEATER_LIGHT_SRC_ID, brp.TYPE_UNIT, 0)
    s_data = dd.read_res(THEATER_LIGHT_SRC_ID, brp.TYPE_UNIT, 1)
    g_data = dd.read_res(THEATER_LIGHT_SRC_ID, brp.TYPE_UNIT, 2)
    if len(m_data) < 0x3C:
        return {}
    l_off = struct.unpack_from("<I", m_data, 0x38)[0]
    if l_off == 0 or l_off + 16 + 112 > len(m_data):
        return {}
    ba = bytearray(m_data)
    base = l_off + 16
    # Light struct offsets: color+intensity at +0x08, falloff at +0x18, flags/type at +0x48, fade/cull at +0x58.
    struct.pack_into("<4f", ba, base + 0x08, 1.0, 0.98, 0.94, 400000.0)
    struct.pack_into("<3f", ba, base + 0x18, 500.0, 900.0, 1.0)
    struct.pack_into("<2I", ba, base + 0x48, 0x60, 0)
    struct.pack_into("<2f", ba, base + 0x58, 2000.0, 3000.0)
    return {(THEATER_LIGHT_UNIT_ID, brp.TYPE_UNIT): (bytes(ba), s_data, g_data)}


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
    # Zero Header.StateMachine on HKIK clones only. Keep TYPE_RPR and companion physics resources.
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


def _dxgi_mip_bytes(dxgi, w, h):
    """Return byte size of one 2D mip level for supported DXGI formats, or None."""
    if dxgi in (71, 72, 80, 81):
        return max(1, (w + 3) // 4) * max(1, (h + 3) // 4) * 8
    if dxgi in (74, 75, 77, 78, 83, 84, 95, 96, 98, 99):
        return max(1, (w + 3) // 4) * max(1, (h + 3) // 4) * 16
    if dxgi in (28, 29, 87, 91):
        return w * h * 4
    return None


def strip_texture_mip0(m_data, s_data, g_data, min_dim=512):
    """Drop mip level 0 from >=min_dim single-slice vanilla textures to cut VRAM and stream size."""
    if len(m_data) < 340 or m_data[192:196] != b"DDS " or m_data[276:280] != b"DX10":
        return m_data, s_data, g_data, False
    h, w = struct.unpack_from("<II", m_data, 204)
    mips = struct.unpack_from("<I", m_data, 220)[0]
    dxgi = struct.unpack_from("<I", m_data, 320)[0]
    dim, _, arr = struct.unpack_from("<3I", m_data, 324)
    if dim != 3 or arr != 1 or mips <= 1 or max(w, h) < min_dim:
        return m_data, s_data, g_data, False

    nw = max(1, w >> 1)
    nh = max(1, h >> 1)
    new_mips = mips - 1

    if len(s_data) > 0:
        is_streamed, base_gpu_mip = struct.unpack_from("<II", m_data, 4)
        if is_streamed != 1 or base_gpu_mip < 2 or base_gpu_mip >= mips or mips > 15:
            return m_data, s_data, g_data, False
        entries = [struct.unpack_from("<III", m_data, 12 + k * 12) for k in range(mips)]
        mip0_bytes = entries[1][0]
        if (
            entries[0][0] != 0
            or entries[0][1] != len(s_data)
            or mip0_bytes <= 0
            or mip0_bytes >= len(s_data)
            or entries[1][1] != len(s_data) - mip0_bytes
            or entries[base_gpu_mip][1] != len(g_data)
        ):
            return m_data, s_data, g_data, False
        ba = bytearray(m_data)
        struct.pack_into("<I", ba, 8, base_gpu_mip - 1)
        for k in range(new_mips):
            off_k, rem_k, dims_k = entries[k + 1]
            struct.pack_into("<III", ba, 12 + k * 12, off_k - mip0_bytes, rem_k, dims_k)
        ba[12 + new_mips * 12:12 + mips * 12] = b"\x00" * 12
        struct.pack_into("<II", ba, 204, nh, nw)
        struct.pack_into("<I", ba, 220, new_mips)
        if dxgi in (28, 29, 87, 91):
            struct.pack_into("<I", ba, 212, nw * 4)
        return bytes(ba), s_data[mip0_bytes:], g_data, True

    if len(g_data) == 0 or struct.unpack_from("<I", m_data, 8)[0] != 0xFFFFFFFF:
        return m_data, s_data, g_data, False
    mip0_bytes = _dxgi_mip_bytes(dxgi, w, h)
    if mip0_bytes is None or mip0_bytes <= 0 or mip0_bytes >= len(g_data):
        return m_data, s_data, g_data, False
    total = 0
    cw, ch = w, h
    for _ in range(mips):
        sz = _dxgi_mip_bytes(dxgi, cw, ch)
        if sz is None:
            return m_data, s_data, g_data, False
        total += sz
        cw = max(1, cw >> 1)
        ch = max(1, ch >> 1)
    if total != len(g_data):
        return m_data, s_data, g_data, False

    ba = bytearray(m_data)
    struct.pack_into("<II", ba, 204, nh, nw)
    struct.pack_into("<I", ba, 220, new_mips)
    if dxgi in (28, 29, 87, 91):
        struct.pack_into("<I", ba, 212, nw * 4)
    return bytes(ba), s_data, g_data[mip0_bytes:], True


def write_patch_triad_safe(dd, selected_keys, out_base, zero_sm_units=None, overrides=None, strip_mip0=False, strip_stats=None):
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
                if strip_mip0 and tid == brp.TYPE_TEXTURE:
                    old_ss, old_sg = len(s_data), len(g_data)
                    m_data, s_data, g_data, stripped = strip_texture_mip0(m_data, s_data, g_data)
                    if stripped and strip_stats is not None:
                        strip_stats["count"] += 1
                        strip_stats["saved_stream"] += old_ss - len(s_data)
                        strip_stats["saved_gpu"] += old_sg - len(g_data)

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
                # Keep zero-size stream and gpu offsets at current EOF so OOB stays 0.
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
    ap.add_argument("--quality", type=int, choices=(1, 2, 3), default=1, help="Terrain quality preset: 1=3x3@1024 (default), 2=3x3@2048, 3=4x4@2048")
    ap.add_argument("--grid", type=int, default=255, help="Per-tile vertex grid size (2..255)")
    ap.add_argument("--tiles", type=int, default=None, help="Terrain tile grid NxN (1..4, overrides --quality)")
    ap.add_argument("--tile-tex-size", type=int, default=None, help="Texture size per tile (256..2048, overrides --quality)")
    ap.add_argument("--tex-size", type=int, default=None, help="Alias for --tile-tex-size")
    ap.add_argument("--color-space", choices=("linear", "srgb", "raw_srgb28"), default="linear")
    ap.add_argument("--terrain-format", choices=("bc1", "rgba8"), default="bc1", help="Terrain texture format (default bc1)")
    ap.add_argument("--mips", action="store_true", help="Enable mipmap chain generation (on by default)")
    ap.add_argument("--no-mips", action="store_true", help="Disable mipmap chain generation")
    ap.add_argument("--z-offset", type=float, default=-0.18, help="Vertical terrain inset in meters (default -0.18)")
    ap.add_argument("--slope-inset", type=float, default=0.35, help="Extra steep-cliff inset factor (default 0.35)")
    ap.add_argument("--patch-index", type=int, default=None, help="Target patch_N index (default: 2 for --terrain-only, else 1)")
    ap.add_argument("--terrain-only", action="store_true", help="Pack only terrain mesh/material/texture into patch_2 (fast iteration)")
    ap.add_argument("--inspect-material", action="store_true", help="Print tb.BASE_MAT_ID texture/setting slots + mip prefix")
    ap.add_argument("--audit-gpu", action="store_true", help="Analyze duplicate meshes/textures and top GPU hogs without writing patch_N")
    ap.add_argument("--max-gpu-mb", type=float, default=0.0, help="Optional boot DataGPU cap in MB (0 = unlimited, default 0)")
    ap.add_argument("--strip-mip0", action="store_true", help="Drop mip-0 on >=512px vanilla textures to shrink patch_1 VRAM and .stream size")
    ap.add_argument("--index-only", action="store_true", help="Only build the .hd2i stream index (no patch_N rebuild)")
    ap.add_argument("--add-enemies", action="store_true")
    ap.add_argument("--preview-png", default=None)
    ap.add_argument("--no-fast", action="store_true", help="Disable numpy/Pillow acceleration and use pure-Python fallback")
    args = ap.parse_args()

    if args.no_fast:
        tb.set_fast_libs(False)

    t_build_start = time.perf_counter()

    preset_tiles, preset_tex_size = QUALITY_PRESETS[args.quality]
    if args.tiles is None:
        args.tiles = preset_tiles
    tile_tex_size = args.tex_size if args.tex_size is not None else (
        args.tile_tex_size if args.tile_tex_size is not None else preset_tex_size
    )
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
        np_ver = getattr(tb.np, "__version__", "no") if tb.USE_FAST_LIBS and tb.np is not None else "off"
        pil_ver = getattr(tb._PIL_Image, "__version__", "ok") if tb.USE_FAST_LIBS and tb._PIL_Image is not None else "off"
        lz4_state = "on" if brp.HAS_LZ4 else "off (tip: pip install lz4)"
        print(f"[+] Accelerators: numpy={np_ver} Pillow={pil_ver} lz4={lz4_state}")

        if args.index_only:
            replay_path = ridx.pick_replay_file(args.dump_dir, args.replay)
            print(f"[+] Replay:  {replay_path} ({os.path.getsize(replay_path)/1048576:.2f} MB)")
            idx_path, n_ticks, idx_max_t = ridx.write_replay_stream_index(replay_path)
            print(f"[+] Wrote {idx_path} ({os.path.getsize(idx_path)/1024:.1f} KB, ticks={n_ticks}, max_t={idx_max_t:.2f}s)")
            print(f"    Log    = {log_path}")
            return

        data_dir = brp.find_game_data_dir(args.game_data)
        if args.inspect_material and not args.terrain_only and args.replay is None:
            dd = brp.HD2DataDir(data_dir)
            try:
                dd.build_or_load_index()
                inspect_material_slots(dd, tb.BASE_MAT_ID)
            finally:
                dd.close()
            return

        replay_path = None if (args.terrain_only and not args.audit_gpu) else ridx.pick_replay_file(args.dump_dir, args.replay)
        idx_info = None
        if replay_path:
            print(f"[+] Replay:  {replay_path} ({os.path.getsize(replay_path)/1048576:.2f} MB)")
            idx_path, n_ticks, idx_max_t, idx_reused = ridx.ensure_replay_stream_index(replay_path)
            idx_info = (idx_path, n_ticks, idx_max_t, idx_reused)
            idx_tag = "reused" if idx_reused else "indexed"
            print(f"[+] Index:   {idx_path} ({os.path.getsize(idx_path)/1024:.1f} KB, ticks={n_ticks}, max_t={idx_max_t:.2f}s, {idx_tag})")

        if args.audit_gpu:
            dd = brp.HD2DataDir(data_dir)
            try:
                dd.build_or_load_index()
                resolver = brp.DependencyResolver(dd)
                skip_units = brp.collect_ship_resident_units(dd) | brp.GIZMO_UNIT_HASHES
                raw_spawns, raw_statics, static_counts = ridx._parse_replay_hashes_detail(idx_info[0])
                spawns = [u for u in raw_spawns if u not in skip_units]
                statics = [u for u in raw_statics if u not in skip_units and u not in BLOAT_STATIC_HASHES]
                print(f"[*] Match units: spawns={len(raw_spawns)}->{len(spawns)} statics={len(raw_statics)}->{len(statics)}")
                audit_replay_gpu(dd, resolver, spawns, statics, static_counts)
            finally:
                dd.close()
            print(f"    Log    = {log_path}")
            return

        t_terrain0 = time.perf_counter()
        kind, mpath, bare_key, height_order, color_order, shots = tb.load_latest_terrain_capture(args.dump_dir)
        print(f"[+] Terrain: {mpath} ({kind}, bare='{bare_key}', heights={height_order}, color={color_order})")

        bare_shot = shots[bare_key]
        height_entries = []
        for hk in height_order:
            hs = shots[hk]
            hw, hh, hvals = tb.load_depth_dds(hs["depth_path"])
            height_entries.append((hs, hw, hh, hvals))

        full_n = args.tiles * (args.grid - 1) + 1
        tcx, tcy, tradius = 0.0, 0.0, args.radius
        if idx_info is not None and not args.no_auto_bounds:
            tcx, tcy, tradius, n_samp = ridx.compute_played_bounds(idx_info[0], replay_path, args.radius)
            if n_samp > 0 and tradius < args.radius:
                gain = args.radius / tradius
                print(f"[*] Played bounds: center=({tcx:.1f}, {tcy:.1f}) radius={tradius:.1f}m "
                      f"(vs {args.radius:.0f}m fixed -> {gain:.2f}x sharper, {n_samp} ticks sampled)")
        raw_z_grid, z_ocean, step, hits, repaired = tb.build_bare_height_grid(
            bare_shot, height_entries, full_n, tradius, cx=tcx, cy=tcy
        )
        mesh_z_grid = tb.apply_terrain_inset(
            raw_z_grid, full_n, step, z_ocean=z_ocean,
            z_offset=args.z_offset, slope_inset=args.slope_inset,
        )
        print(f"[*] Heightmap: {full_n}x{full_n} ({args.tiles}x{args.tiles} tiles of {args.grid}x{args.grid}) "
              f"step={step:.3f}m hits={hits}/{full_n*full_n} repaired={repaired} ocean_z={z_ocean:.2f} "
              f"inset=(z_offset={args.z_offset:+.2f}m, slope_inset={args.slope_inset:.2f})")

        color_entries = []
        for ck in color_order:
            cs = shots[ck]
            dw, dh, dvals = tb.load_depth_dds(cs["depth_path"])
            gw, gh, gb0 = tb.load_rgba_dds(cs["gb0_path"])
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
                inspect_material_slots(dd, tb.BASE_MAT_ID)

            resolver = brp.DependencyResolver(dd)
            ship_units = brp.collect_ship_resident_units(dd)
            skip_units = ship_units | brp.GIZMO_UNIT_HASHES

            overrides, tmeta, preview_srgb = tb.build_custom_terrain_tiles(
                dd, bare_shot, mesh_z_grid, args.tiles, args.grid, tradius, tile_tex_size,
                color_entries, f"{kind}_{bare_key}", z_ocean=z_ocean,
                color_space=args.color_space, use_mips=(not args.no_mips),
                tex_format=args.terrain_format, color_z_grid=raw_z_grid,
                cx=tcx, cy=tcy,
            )
            if args.preview_png:
                pw = args.tiles * tile_tex_size
                tb.write_png_rgba(args.preview_png, pw, pw, preview_srgb)
                print(f"[+] Wrote preview PNG: {args.preview_png} ({pw}x{pw})")
            print(f"[*] Textured terrain: {args.tiles}x{args.tiles} tiles nv={tmeta['nv']} ni={tmeta['ni']} "
                  f"mesh_gpu={tmeta['mesh_gpu']/1024:.1f}KB tex={tile_tex_size}x{tile_tex_size}x{tmeta['mips']}mips/tile "
                  f"({args.tiles*tile_tex_size}x{args.tiles*tile_tex_size} eff) fmt={tmeta['tex_format']} dxgi={tmeta['dxgi']} "
                  f"tex_gpu={tmeta['tex_gpu']/1048576:.2f}MB z=[{tmeta['min_z']:.2f}, {tmeta['max_z']:.2f}] "
                  f"({time.perf_counter() - t_terrain0:.2f}s)")

            # Include vanilla plane_primitive deps (base material 125d585889a0cfba + default PBR maps).
            selected = set(resolver.deps_for_unit(tb.TERRAIN_MESH_UNIT_ID))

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
                raw_spawns, raw_statics = ridx.parse_replay_hashes(idx_info[0], bounds=static_bounds)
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

                # 0 means no GPU budget limit. Positive values skip surplus static or enemy assets.
                max_gpu_bytes = int(args.max_gpu_mb * 1024 * 1024) if args.max_gpu_mb > 0 else 0
                cur_m, cur_s, cur_g = brp.sum_sizes(dd, selected)
                cur_g += tmeta["mesh_gpu"] + tmeta["tex_gpu"]
                for u in statics:
                    deps = resolver.deps_for_unit(u)
                    delta = deps - selected
                    if not delta:
                        added_statics += 1
                        continue
                    dm, ds, dg = brp.sum_sizes(dd, delta)
                    if max_gpu_bytes == 0 or (cur_g + dg <= max_gpu_bytes):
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
                        if max_gpu_bytes == 0 or (cur_g + dg <= max_gpu_bytes):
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

            light_ov = build_theater_light_override(dd)
            if light_ov:
                overrides.update(light_ov)
                selected |= resolver.deps_for_unit(THEATER_LIGHT_SRC_ID) - {(THEATER_LIGHT_SRC_ID, brp.TYPE_UNIT)}
                print(f"[+] Packed Theater light unit: {THEATER_LIGHT_UNIT_ID:016x}")

            selected |= set(overrides.keys())

            print(f"[+] Packing {len(selected)} resources into patch_{patch_idx} "
                  f"(terrain_only={args.terrain_only}, spawn_pkgs={spawn_pkg_hits}, "
                  f"statics={added_statics}/{len(statics)}, enemies={added_enemies}, hkik_clones={len(unit_aliases)})...")
            strip_stats = {"count": 0, "saved_stream": 0, "saved_gpu": 0}
            nt, nf, main_sz, stream_sz, gpu_sz, ams, ags = write_patch_triad_safe(
                dd, selected, out_base, zero_sm_units=None, overrides=overrides,
                strip_mip0=args.strip_mip0, strip_stats=strip_stats,
            )
            if args.strip_mip0:
                print(
                    f"[+] Mip-0 strip: {strip_stats['count']} vanilla textures trimmed "
                    f"(-{strip_stats['saved_gpu']/1048576:.2f} MB GPU, "
                    f"-{strip_stats['saved_stream']/1048576:.2f} MB Stream)"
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
            if gpu_sz > 500 * 1024 * 1024:
                print(
                    f"[!] WARNING: patch_{patch_idx} boot DataGPU is {gpu_sz/1048576:.1f} MB (>500 MB) "
                    "and stays resident during normal gameplay. On 8 GB GPUs, use --max-gpu-mb 450 "
                    "or run uninstall.bat before dropping into a live mission."
                )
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
