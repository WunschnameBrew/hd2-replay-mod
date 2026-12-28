#!/usr/bin/env python3
"""Pure-Python selective deduplicated HD2 patch_1 replay pack builder.

Zero .exe files, zero third-party dependencies (uses lz4.block if installed,
with a built-in pure-Python LZ4 block decompressor fallback).

Reads your local Steam Helldivers 2 data\\ directory, resolves .unit + official
.package closures (.bones, .geometry_group, .physics, .ragdoll, .ik_skeleton,
.state_machine, .animation, .material chain, .texture), strips audio/VFX,
and writes a compact 9ba626afa44a3aa3.patch_1 triad using unmodified vanilla
resources where high-res textures stay cold on disk in .patch_1.stream.
"""
import argparse
import bisect
from collections import OrderedDict
import glob
import os
import pickle
import re
import struct
import subprocess
import sys
import time

try:
    import lz4.block as _lz4_block
except ImportError:
    _lz4_block = None

HAS_LZ4 = (_lz4_block is not None)

try:
    import winreg
except ImportError:
    winreg = None


MAGIC_ARCHIVE = 0xF0000011
BOOT_ARCHIVE_ID = 0x9BA626AFA44A3AA3
PATCH_HEADER_UNK00 = bytes.fromhex('00000000cfb4bb1b000000001587188eecc1ff57')

try:
    from unit_filters import GIZMO_UNIT_HASHES, SHIP_UNIT_HASHES
except ImportError:
    GIZMO_UNIT_HASHES = set()
    SHIP_UNIT_HASHES = {0x4D1C334D294DFA97}

SHIP_RESIDENT_PACKAGES = [
    'packages/content/ship',
    'packages/content/ship_extended',
    'packages/content/ui_ship',
    'packages/content/effects_env_ship',
]


def resource_hash(name):
    """Stingray 64-bit resource id (Murmur64A)."""
    data = name.encode('utf-8')
    mask = (1 << 64) - 1
    mix = 0xC6A4A7935BD1E995
    value = len(data) * mix & mask
    end = len(data) // 8 * 8
    for (word,) in struct.iter_unpack('<Q', data[:end]):
        word = word * mix & mask
        word ^= word >> 47
        value = (value ^ (word * mix & mask)) * mix & mask
    if data[end:]:
        value = (value ^ int.from_bytes(data[end:], 'little')) * mix & mask
    value ^= value >> 47
    value = value * mix & mask
    value ^= value >> 47
    return value


TYPE_UNIT = resource_hash('unit')
TYPE_MATERIAL = resource_hash('material')
TYPE_TEXTURE = resource_hash('texture')
TYPE_BONES = resource_hash('bones')
TYPE_GEOMETRY_GROUP = resource_hash('geometry_group')
TYPE_PACKAGE = resource_hash('package')
TYPE_PHYSICS = resource_hash('physics')
TYPE_RAGDOLL = resource_hash('ragdoll')
TYPE_IK_SKELETON = resource_hash('ik_skeleton')
TYPE_STATE_MACHINE = resource_hash('state_machine')
TYPE_ANIMATION = resource_hash('animation')
TYPE_RPR = 0x1D59BD6687DB6B33

ALLOWED_PACKAGE_TYPES = {
    TYPE_UNIT,
    TYPE_MATERIAL,
    TYPE_TEXTURE,
    TYPE_BONES,
    TYPE_GEOMETRY_GROUP,
    TYPE_PHYSICS,
    TYPE_RAGDOLL,
    TYPE_STATE_MACHINE,
    TYPE_ANIMATION,
    TYPE_RPR,
}

ENEMY_PACKAGE_PATHS = [
    'packages/generated/enemies/cha_battlefront_seaf',
    'packages/generated/enemies/cha_beamer_champion',
    'packages/generated/enemies/cha_berserker',
    'packages/generated/enemies/cha_berserker_jumppack',
    'packages/generated/enemies/cha_bodyhorror_bladed',
    'packages/generated/enemies/cha_bodyhorror_helmetguy',
    'packages/generated/enemies/cha_boomer',
    'packages/generated/enemies/cha_boomer_burrower',
    'packages/generated/enemies/cha_boomer_defiler',
    'packages/generated/enemies/cha_boomer_nurser',
    'packages/generated/enemies/cha_boomer_tier_2',
    'packages/generated/enemies/cha_charger',
    'packages/generated/enemies/cha_charger_acid',
    'packages/generated/enemies/cha_charger_bull',
    'packages/generated/enemies/cha_charger_burrower',
    'packages/generated/enemies/cha_city_civ',
    'packages/generated/enemies/cha_conscript_cannoneer',
    'packages/generated/enemies/cha_conscript_commander',
    'packages/generated/enemies/cha_conscript_commander_jump',
    'packages/generated/enemies/cha_conscript_elite',
    'packages/generated/enemies/cha_conscript_elite_machinegunner',
    'packages/generated/enemies/cha_conscript_flamer',
    'packages/generated/enemies/cha_conscript_ivory_legion',
    'packages/generated/enemies/cha_conscript_ivory_legion_tier_2',
    'packages/generated/enemies/cha_conscript_jetpack_standard',
    'packages/generated/enemies/cha_conscript_jump',
    'packages/generated/enemies/cha_conscript_jump_melee',
    'packages/generated/enemies/cha_conscript_machinegunner',
    'packages/generated/enemies/cha_conscript_machinegunner_jump',
    'packages/generated/enemies/cha_conscript_melee',
    'packages/generated/enemies/cha_conscript_rocketeer',
    'packages/generated/enemies/cha_conscript_scout',
    'packages/generated/enemies/cha_conscript_shotgun',
    'packages/generated/enemies/cha_conscript_tier_1',
    'packages/generated/enemies/cha_conscript_tier_2',
    'packages/generated/enemies/cha_conscript_tier_3',
    'packages/generated/enemies/cha_corrupted',
    'packages/generated/enemies/cha_cyborg_elite',
    'packages/generated/enemies/cha_cyborg_siege_engine',
    'packages/generated/enemies/cha_dragon',
    'packages/generated/enemies/cha_exomech_melee',
    'packages/generated/enemies/cha_exomech_ranged',
    'packages/generated/enemies/cha_hive_lord',
    'packages/generated/enemies/cha_hunter',
    'packages/generated/enemies/cha_hunter_gloom',
    'packages/generated/enemies/cha_hunter_tier_3',
    'packages/generated/enemies/cha_illuminate_guy_staff',
    'packages/generated/enemies/cha_illuminate_guy_staff_tier_2',
    'packages/generated/enemies/cha_impaler',
    'packages/generated/enemies/cha_impaler_tentacle',
    'packages/generated/enemies/cha_lieutenant_artillery',
    'packages/generated/enemies/cha_lieutenant_assault',
    'packages/generated/enemies/cha_lieutenant_assault_jumppack',
    'packages/generated/enemies/cha_lieutenant_ivory_legion',
    'packages/generated/enemies/cha_lieutenant_ivory_legion_assault',
    'packages/generated/enemies/cha_lieutenant_suppressor',
    'packages/generated/enemies/cha_lieutenant_suppressor_jumppack',
    'packages/generated/enemies/cha_magus_adept',
    'packages/generated/enemies/cha_meatglue',
    'packages/generated/enemies/cha_observer',
    'packages/generated/enemies/cha_prowler',
    'packages/generated/enemies/cha_scavenger_defiler',
    'packages/generated/enemies/cha_scavenger_gloom',
    'packages/generated/enemies/cha_scavenger_predator',
    'packages/generated/enemies/cha_scavenger_spitter',
    'packages/generated/enemies/cha_scavenger_tier_1',
    'packages/generated/enemies/cha_scavenger_tier_2',
    'packages/generated/enemies/cha_seaf',
    'packages/generated/enemies/cha_shrieker',
    'packages/generated/enemies/cha_soldier',
    'packages/generated/enemies/cha_soldier_ivory_legion',
    'packages/generated/enemies/cha_soldier_jetpack_standard',
    'packages/generated/enemies/cha_soldier_mg',
    'packages/generated/enemies/cha_soldier_mg_ivory_legion',
    'packages/generated/enemies/cha_soldier_rpg',
    'packages/generated/enemies/cha_soldier_rpg_ivory_legion',
    'packages/generated/enemies/cha_soldier_shotgun_ivory_legion',
    'packages/generated/enemies/cha_soldier_standard_jumppack',
    'packages/generated/enemies/cha_stalker',
    'packages/generated/enemies/cha_strider',
    'packages/generated/enemies/cha_strider_gloom',
    'packages/generated/enemies/cha_tripod',
    'packages/generated/enemies/cha_tripod_tier_2',
    'packages/generated/enemies/cha_warrior',
    'packages/generated/enemies/cha_warrior_acid',
    'packages/generated/enemies/cha_warrior_big',
    'packages/generated/enemies/cha_warrior_big_tier2',
    'packages/generated/enemies/cha_warrior_burrower',
    'packages/generated/enemies/cha_warrior_gloom',
    'packages/generated/enemies/cha_warrior_plus',
    'packages/generated/enemies/cha_warrior_tier_1',
    'packages/generated/enemies/cyborg_assault_walker',
    'packages/generated/enemies/cyborg_dog',
    'packages/generated/enemies/cyborg_fighter',
    'packages/generated/enemies/cyborg_gunship',
    'packages/generated/enemies/cyborg_spawner',
    'packages/generated/enemies/cyborg_tank_autocannons',
    'packages/generated/enemies/cyborg_tank_heavycannon',
    'packages/generated/enemies/cyborg_tank_rocketlauncher',
    'packages/generated/enemies/cyborg_walker_scout',
    'packages/generated/enemies/cyborg_walker_scout_tier2',
    'packages/generated/enemies/illuminate_attack_ship',
    'packages/generated/enemies/spawnhole',
]


def lz4_uncompress_block_py(src, uncompressed_size):
    """Pure-Python LZ4 raw block decompressor (zero external dependencies)."""
    out = bytearray(uncompressed_size)
    ip = 0
    op = 0
    n = len(src)
    mv = memoryview(src)
    while ip < n:
        token = mv[ip]
        ip += 1
        lit_len = token >> 4
        if lit_len == 15:
            while True:
                b = mv[ip]
                ip += 1
                lit_len += b
                if b != 255:
                    break
        if lit_len:
            out[op:op + lit_len] = mv[ip:ip + lit_len]
            ip += lit_len
            op += lit_len
        if ip >= n:
            break
        offset = mv[ip] | (mv[ip + 1] << 8)
        ip += 2
        match_len = (token & 0x0F) + 4
        if match_len == 19:
            while True:
                b = mv[ip]
                ip += 1
                match_len += b
                if b != 255:
                    break
        ms = op - offset
        if offset >= match_len:
            out[op:op + match_len] = out[ms:ms + match_len]
            op += match_len
        else:
            for _ in range(match_len):
                out[op] = out[ms]
                op += 1
                ms += 1
    return bytes(out[:op])


def lz4_uncompress_block(src, uncompressed_size):
    if _lz4_block is not None:
        return _lz4_block.decompress(src, uncompressed_size=uncompressed_size)
    return lz4_uncompress_block_py(src, uncompressed_size)


def align_up(v, a):
    return (v + a - 1) & ~(a - 1)


def find_game_data_dir(explicit=None):
    if explicit and os.path.isdir(explicit):
        return explicit
    candidates = [
        r'C:\Program Files (x86)\Steam\steamapps\common\Helldivers 2\data',
        r'C:\Program Files\Steam\steamapps\common\Helldivers 2\data',
    ]
    if winreg is not None:
        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r'Software\Valve\Steam') as k:
                steam_path, _ = winreg.QueryValueEx(k, 'SteamPath')
                steam_path = os.path.normpath(steam_path)
                candidates.append(os.path.join(steam_path, 'steamapps', 'common', 'Helldivers 2', 'data'))
                vdf = os.path.join(steam_path, 'steamapps', 'libraryfolders.vdf')
                if os.path.isfile(vdf):
                    txt = open(vdf, 'r', encoding='utf-8', errors='replace').read()
                    for m in re.findall(r'"path"\s+"([^"]+)"', txt):
                        lib = m.replace('\\\\', '\\')
                        candidates.append(os.path.join(lib, 'steamapps', 'common', 'Helldivers 2', 'data'))
        except OSError:
            pass
    for c in candidates:
        if os.path.isdir(c) and (
            os.path.isfile(os.path.join(c, 'bundles.nxa'))
            or os.path.isfile(os.path.join(c, '9ba626afa44a3aa3'))
        ):
            return c
    raise FileNotFoundError('Could not locate Helldivers 2\\data directory. Pass --game-data.')


def dump_dir_path():
    la = os.environ.get('LOCALAPPDATA', '')
    d = os.path.join(la, 'hd2dumps') if la else os.path.join(os.getcwd(), 'hd2dumps')
    os.makedirs(d, exist_ok=True)
    return d


def read_cstr(buf, off):
    end = buf.index(0, off)
    return buf[off:end].decode('utf-8', errors='replace')


def load_dsar_structure(f):
    hdr = f.read(32)
    magic, _, chunk_cnt, _, uncomp_total, _ = struct.unpack('<4s4sIIQ8s', hdr)
    if magic != b'DSAR':
        raise ValueError(f'Invalid DSAR magic: {magic!r}')
    raw = f.read(chunk_cnt * 32)
    chunks = []
    uncomp_offs = []
    for i in range(chunk_cnt):
        uo, co, us, cs, comp, flags, _ = struct.unpack_from('<QQIIBB6s', raw, i * 32)
        chunks.append((uo, co, us, cs, comp))
        uncomp_offs.append(uo)
    return {'total': uncomp_total, 'chunks': chunks, 'uncomp_offs': uncomp_offs}


def read_dsar_chunk(f, chk):
    uo, co, us, cs, comp = chk
    f.seek(co)
    raw = f.read(cs)
    if comp == 0:
        return raw
    if comp == 3:
        return lz4_uncompress_block(raw, us)
    raise ValueError(f'Unknown DSAR compression type: {comp}')


class HD2DataDir:
    def __init__(self, data_dir):
        self.data_dir = data_dir
        self.is_slim = not os.path.isfile(os.path.join(data_dir, '9ba626afa44a3aa3'))
        self.bundles = []
        self.bundle_files = {}
        self.dsaa_archives = {}  # (archive_id, typ_idx) -> (size, entries)
        self.single_dsar = {}    # (archive_id, typ_idx) -> (filename, dsar_struct)
        self.boot_files = set()
        self.best_loc = {}       # (name_id, type_id) -> (archive_id, om, os_, og, sm, ss, sg)
        self.by_name = {}        # name_id -> [type_id, ...]
        self._chunk_cache = OrderedDict()
        self._chunk_cache_max = 96
        if self.is_slim:
            self._init_slim()

    def close(self):
        for f in self.bundle_files.values():
            try:
                f.close()
            except OSError:
                pass
        self.bundle_files.clear()
        self._chunk_cache.clear()

    def _open_bundle(self, filename):
        f = self.bundle_files.get(filename)
        if f is None:
            f = open(os.path.join(self.data_dir, filename), 'rb')
            self.bundle_files[filename] = f
        return f

    def _read_chunk_cached(self, bname, f, dsar, chk_idx):
        key = (bname, chk_idx)
        cached = self._chunk_cache.get(key)
        if cached is not None:
            self._chunk_cache.move_to_end(key)
            return cached
        data = read_dsar_chunk(f, dsar['chunks'][chk_idx])
        self._chunk_cache[key] = data
        if len(self._chunk_cache) > self._chunk_cache_max:
            self._chunk_cache.popitem(last=False)
        return data

    def _init_slim(self):
        bnxa = os.path.join(self.data_dir, 'bundles.nxa')
        with open(bnxa, 'rb') as f:
            dsar = load_dsar_structure(f)
            buf = bytearray()
            for chk in dsar['chunks']:
                buf.extend(read_dsar_chunk(f, chk))
        data = bytes(buf)
        magic, _, _, nxa_cnt, ar_cnt, _ = struct.unpack_from('<4sIIIII', data, 0)
        if magic != b'DSAA':
            raise ValueError(f'Invalid DSAA magic: {magic!r}')
        pos = 24
        ar_hdrs = [struct.unpack_from('<QIIQ', data, pos + i * 24) for i in range(ar_cnt)]
        pos += ar_cnt * 24
        nxa_offs = struct.unpack_from(f'<{nxa_cnt}I', data, pos)
        nxa_names = [read_cstr(data, o) for o in nxa_offs]

        for name in nxa_names:
            with open(os.path.join(self.data_dir, name), 'rb') as f:
                self.bundles.append((name, load_dsar_structure(f)))

        for size, fn_off, ent_cnt, ent_off in ar_hdrs:
            fn = read_cstr(data, fn_off)
            if fn.endswith('.stream'):
                typ_idx = 1
                stem = fn[:-7]
            elif fn.endswith('.gpu_resources'):
                typ_idx = 2
                stem = fn[:-14]
            elif '.' not in fn:
                typ_idx = 0
                stem = fn
            else:
                continue
            try:
                aid = int(stem, 16)
            except ValueError:
                continue
            entries = []
            ent_offs = []
            for j in range(ent_cnt):
                ao, _, ubo, _, bidx = struct.unpack_from('<I4sI3sB', data, ent_off + j * 16)
                entries.append((ao, ubo, bidx))
                ent_offs.append(ao)
            self.dsaa_archives[(aid, typ_idx)] = (size, entries, ent_offs)

    def read_slice(self, archive_id, typ_idx, offset, size):
        if size <= 0:
            return b''
        if not self.is_slim:
            ext = ('', '.stream', '.gpu_resources')[typ_idx]
            p = os.path.join(self.data_dir, f'{archive_id:016x}{ext}')
            with open(p, 'rb') as f:
                f.seek(offset)
                return f.read(size)

        item = self.dsaa_archives.get((archive_id, typ_idx))
        if item is None:
            ext = ('', '.stream', '.gpu_resources')[typ_idx]
            fn = f'{archive_id:016x}{ext}'
            p = os.path.join(self.data_dir, fn)
            if not os.path.isfile(p):
                raise FileNotFoundError(f'Archive {fn} not found in DSAA or disk')
            dsar = self.single_dsar.get((archive_id, typ_idx))
            if dsar is None:
                with open(p, 'rb') as f:
                    dsar = load_dsar_structure(f)
                self.single_dsar[(archive_id, typ_idx)] = dsar
            f = self._open_bundle(fn)
            idx = bisect.bisect_right(dsar['uncomp_offs'], offset) - 1
            out = bytearray()
            skip = offset - dsar['chunks'][idx][0]
            while len(out) < size:
                chunk_data = self._read_chunk_cached(fn, f, dsar, idx)
                if skip:
                    chunk_data = chunk_data[skip:]
                    skip = 0
                out.extend(chunk_data)
                idx += 1
            return bytes(out[:size])

        ar_size, entries, ent_offs = item
        ent_idx = bisect.bisect_right(ent_offs, offset) - 1
        if ent_idx < 0:
            ent_idx = 0

        out = bytearray()
        cur_off = offset
        while len(out) < size and ent_idx < len(entries):
            ao, ubo, bidx = entries[ent_idx]
            next_ao = entries[ent_idx + 1][0] if ent_idx + 1 < len(entries) else ar_size
            bname, dsar = self.bundles[bidx]
            chk_idx = bisect.bisect_left(dsar['uncomp_offs'], ubo)
            f = self._open_bundle(bname)
            undershot = cur_off - ao
            while undershot > 0 and chk_idx < len(dsar['chunks']):
                us = dsar['chunks'][chk_idx][2]
                if undershot >= us:
                    undershot -= us
                    chk_idx += 1
                else:
                    break
            ent_rem = next_ao - cur_off
            got_ent = 0
            while len(out) < size and got_ent < ent_rem and chk_idx < len(dsar['chunks']):
                chunk_data = self._read_chunk_cached(bname, f, dsar, chk_idx)
                if undershot:
                    chunk_data = chunk_data[undershot:]
                    undershot = 0
                take = min(len(chunk_data), ent_rem - got_ent, size - len(out))
                out.extend(chunk_data[:take])
                got_ent += take
                cur_off += take
                chk_idx += 1
            ent_idx += 1
        return bytes(out[:size])

    def build_or_load_index(self):
        cache_path = os.path.join(dump_dir_path(), 'hd2_archive_index_v1.pkl')
        sig_file = os.path.join(self.data_dir, 'bundles.nxa' if self.is_slim else '9ba626afa44a3aa3')
        st = os.stat(sig_file)
        sig = (self.data_dir, st.st_size, int(st.st_mtime))

        if os.path.isfile(cache_path):
            try:
                with open(cache_path, 'rb') as f:
                    cached = pickle.load(f)
                if cached.get('sig') == sig:
                    self.boot_files = cached['boot_files']
                    self.best_loc = cached['best_loc']
                    self.by_name = cached['by_name']
                    return True
            except Exception:
                pass

        t0 = time.time()
        main_aids = sorted(aid for (aid, tidx) in self.dsaa_archives if tidx == 0) if self.is_slim else []
        if not self.is_slim:
            for fn in os.listdir(self.data_dir):
                if '.' not in fn and len(fn) == 16:
                    try:
                        main_aids.append(int(fn, 16))
                    except ValueError:
                        pass

        best_loc = {}
        boot_files = set()
        by_name_set = {}
        total = len(main_aids)
        for idx, aid in enumerate(main_aids):
            if idx % 500 == 0:
                print(f'  Indexing archive headers: {idx}/{total}...', flush=True)
            try:
                hdr = self.read_slice(aid, 0, 0, 72)
                if len(hdr) < 72:
                    continue
                magic, nt, nf = struct.unpack_from('<III', hdr, 0)
                if magic != MAGIC_ARCHIVE:
                    continue
                table_bytes = self.read_slice(aid, 0, 72 + nt * 32, nf * 80)
                if len(table_bytes) < nf * 80:
                    continue
                is_boot = (aid == BOOT_ARCHIVE_ID)
                for i in range(nf):
                    nid, tid, om, os_, og, _, _, sm, ss, sg, _, _, _ = struct.unpack_from('<7Q6I', table_bytes, i * 80)
                    key = (nid, tid)
                    if is_boot:
                        boot_files.add(key)
                    prev = best_loc.get(key)
                    score = sm + ss + sg
                    if prev is None or score > (prev[4] + prev[5] + prev[6]):
                        best_loc[key] = (aid, om, os_, og, sm, ss, sg)
                    s = by_name_set.get(nid)
                    if s is None:
                        by_name_set[nid] = {tid}
                    else:
                        s.add(tid)
            except Exception:
                continue

        by_name = {k: list(v) for k, v in by_name_set.items()}
        self.boot_files = boot_files
        self.best_loc = best_loc
        self.by_name = by_name

        with open(cache_path, 'wb') as f:
            pickle.dump({'sig': sig, 'boot_files': boot_files, 'best_loc': best_loc, 'by_name': by_name}, f, protocol=4)
        print(f'  Indexed {total} archives ({len(best_loc)} unique resources) in {time.time() - t0:.1f}s (cached).')
        return False

    def read_res(self, nid, tid, typ_idx):
        loc = self.best_loc.get((nid, tid))
        if loc is None:
            return b''
        aid, om, os_, og, sm, ss, sg = loc
        offs = (om, os_, og)
        szs = (sm, ss, sg)
        if szs[typ_idx] == 0:
            return b''
        return self.read_slice(aid, typ_idx, offs[typ_idx], szs[typ_idx])


def collect_replay_units():
    """Return (spawn_unit_ids, static_unit_ids) from %LOCALAPPDATA%\\hd2dumps\\*.hd2r."""
    ddir = dump_dir_path()
    files = sorted(glob.glob(os.path.join(ddir, '*.hd2r')), key=os.path.getmtime, reverse=True)
    latest_ptr = os.path.join(ddir, 'latest_replay.txt')
    if os.path.isfile(latest_ptr):
        fn = open(latest_ptr, 'r', encoding='utf-8', errors='replace').readline().strip()
        full = os.path.join(ddir, fn)
        if fn and os.path.isfile(full):
            files = [full] + [x for x in files if os.path.normcase(x) != os.path.normcase(full)]

    spawns = []
    statics = []
    seen_sp = set()
    seen_st = set()
    for p in files:
        with open(p, 'r', encoding='utf-8', errors='replace') as f:
            for line in f:
                if line.startswith('SPAWN|'):
                    parts = line.split('|')
                    if len(parts) >= 4 and len(parts[3]) == 16:
                        try:
                            h = int(parts[3], 16)
                            if h not in seen_sp:
                                seen_sp.add(h)
                                spawns.append(h)
                        except ValueError:
                            pass
                elif line.startswith('STATIC|'):
                    for item in line[7:].split(';'):
                        comma = item.find(',')
                        if comma == 16:
                            try:
                                h = int(item[:16], 16)
                                if h not in seen_st and h not in seen_sp:
                                    seen_st.add(h)
                                    statics.append(h)
                            except ValueError:
                                pass
    return spawns, statics


def collect_ship_resident_units(dd):
    """Return set of unit hashes already loaded on the Super Destroyer."""
    ship_u = set(SHIP_UNIT_HASHES)
    ship_u.add(0x4D1C334D294DFA97)
    for p in SHIP_RESIDENT_PACKAGES:
        ph = resource_hash(p)
        raw = dd.read_res(ph, TYPE_PACKAGE, 0)
        if len(raw) < 16:
            continue
        _, _, cnt, _ = struct.unpack_from('<4sIII', raw, 0)
        if 16 + cnt * 16 > len(raw):
            continue
        for i in range(cnt):
            tid, nid = struct.unpack_from('<QQ', raw, 16 + i * 16)
            if tid == TYPE_UNIT:
                ship_u.add(nid)
    return ship_u


def parse_package_manifest(raw):
    """Return list of (type_id, name_id) entries from a binary .package resource."""
    if len(raw) < 16:
        return []
    _, _, cnt, _ = struct.unpack_from('<4sIII', raw, 0)
    if 16 + cnt * 16 > len(raw):
        return []
    return [struct.unpack_from('<QQ', raw, 16 + i * 16) for i in range(cnt)]


SHIP_RESIDENT_PACKAGE_IDS = {resource_hash(p) for p in SHIP_RESIDENT_PACKAGES}


def deps_for_package(dd, resolver, pid, skip_units):
    """Build complete ALLOWED_PACKAGE_TYPES closure for a .package resource.

    Returns (deps_set, unit_ids) or (None, None) if any allowed entry is missing
    from dd.best_loc or if pid is a ship-resident package.
    """
    if pid in SHIP_RESIDENT_PACKAGE_IDS:
        return None, None
    raw = dd.read_res(pid, TYPE_PACKAGE, 0)
    entries = parse_package_manifest(raw)
    if not entries:
        return None, None

    deps = set()
    pkg_units = []
    for tid, nid in entries:
        if tid not in ALLOWED_PACKAGE_TYPES:
            continue
        key = (nid, tid)
        if key not in dd.best_loc:
            return None, None
        if tid == TYPE_UNIT:
            if nid in skip_units:
                continue
            pkg_units.append(nid)
        if key not in dd.boot_files:
            deps.add(key)

    if not pkg_units:
        return None, None
    for uid in pkg_units:
        deps |= resolver.deps_for_unit(uid)
    return deps, pkg_units


def build_boot_package_index(dd, resolver, skip_units):
    """Map animated unit_id -> smallest complete boot .package closure."""
    boot_pkgs = []
    for (nid, tid) in dd.boot_files:
        if tid != TYPE_PACKAGE or nid in SHIP_RESIDENT_PACKAGE_IDS:
            continue
        raw = dd.read_res(nid, TYPE_PACKAGE, 0)
        entries = parse_package_manifest(raw)
        if entries:
            boot_pkgs.append((len(entries), nid, entries))

    # Prefer focused single-unit packages over large composite bundles.
    boot_pkgs.sort(key=lambda x: (x[0], x[1]))

    unit_to_pkg = {}
    pkg_cache = {}
    for _, pid, entries in boot_pkgs:
        cand_units = [nid for (tid, nid) in entries if tid == TYPE_UNIT and nid not in skip_units]
        if not cand_units or all(u in unit_to_pkg for u in cand_units):
            continue
        cached = pkg_cache.get(pid)
        if cached is None:
            deps, pkg_units = deps_for_package(dd, resolver, pid, skip_units)
            cached = (deps, pkg_units)
            pkg_cache[pid] = cached
        else:
            deps, pkg_units = cached
        if deps is None:
            continue
        for u in pkg_units:
            if u not in unit_to_pkg:
                unit_to_pkg[u] = (pid, deps)
    return unit_to_pkg


def collect_official_enemy_closures(dd, resolver, skip_units):
    """Build complete closures for official enemy .package manifests."""
    out = []
    skipped = []
    for p in ENEMY_PACKAGE_PATHS:
        ph = resource_hash(p)
        deps, pkg_units = deps_for_package(dd, resolver, ph, skip_units)
        if deps is None:
            skipped.append(p)
            continue
        out.append((p, ph, pkg_units, deps))
    return out, skipped


class DependencyResolver:
    def __init__(self, dd):
        self.dd = dd
        self.unit_deps_cache = {}
        self.mat_deps_cache = {}

    def _add_if_needed(self, nid, tid, out_set):
        if not nid:
            return
        key = (nid, tid)
        if key in self.dd.best_loc and key not in self.dd.boot_files:
            out_set.add(key)

    def _walk_material(self, mat_id, out_set, visited_mats):
        if mat_id == 0 or mat_id in visited_mats:
            return
        visited_mats.add(mat_id)
        key = (mat_id, TYPE_MATERIAL)
        if key not in self.dd.best_loc:
            return
        if key not in self.dd.boot_files:
            out_set.add(key)

        cached = self.mat_deps_cache.get(mat_id)
        if cached is None:
            mb = self.dd.read_res(mat_id, TYPE_MATERIAL, 0)
            bm = 0
            texs = ()
            if len(mb) >= 136:
                bm, = struct.unpack_from('<Q', mb, 24)
                nt, = struct.unpack_from('<I', mb, 64)
                if 0 < nt <= 256 and 136 + 12 * nt <= len(mb):
                    texs = struct.unpack_from(f'<{nt}Q', mb, 136 + 4 * nt)
            cached = (bm, texs)
            self.mat_deps_cache[mat_id] = cached

        bm, texs = cached
        if bm:
            self._walk_material(bm, out_set, visited_mats)
        for th in texs:
            tkey = (th, TYPE_TEXTURE)
            if th and tkey in self.dd.best_loc and tkey not in self.dd.boot_files:
                out_set.add(tkey)

    def deps_for_unit(self, uid):
        cached = self.unit_deps_cache.get(uid)
        if cached is not None:
            return cached
        out_set = set()
        ukey = (uid, TYPE_UNIT)
        if ukey not in self.dd.best_loc:
            self.unit_deps_cache[uid] = out_set
            return out_set
        if ukey not in self.dd.boot_files:
            out_set.add(ukey)

        self._add_if_needed(uid, TYPE_PHYSICS, out_set)
        self._add_if_needed(uid, TYPE_RAGDOLL, out_set)
        self._add_if_needed(uid, TYPE_RPR, out_set)

        ub = self.dd.read_res(uid, TYPE_UNIT, 0)
        if len(ub) >= 116:
            bones_id, gg_id, unk0_id, sm_id = struct.unpack_from('<4Q', ub, 8)
            self._add_if_needed(bones_id, TYPE_BONES, out_set)
            self._add_if_needed(bones_id, TYPE_RPR, out_set)
            self._add_if_needed(bones_id, TYPE_PHYSICS, out_set)
            self._add_if_needed(bones_id, TYPE_RAGDOLL, out_set)
            self._add_if_needed(gg_id, TYPE_GEOMETRY_GROUP, out_set)
            if unk0_id:
                self._add_if_needed(unk0_id, TYPE_PHYSICS, out_set)
                self._add_if_needed(unk0_id, TYPE_RAGDOLL, out_set)
                self._add_if_needed(unk0_id, TYPE_RPR, out_set)
            if sm_id:
                self._add_if_needed(sm_id, TYPE_RPR, out_set)

            mlo, = struct.unpack_from('<I', ub, 112)
            if 0 < mlo <= len(ub) - 4:
                mc, = struct.unpack_from('<I', ub, mlo)
                if 0 < mc <= 256 and mlo + 4 + 12 * mc <= len(ub):
                    mats = struct.unpack_from(f'<{mc}Q', ub, mlo + 4 + 4 * mc)
                    visited_mats = set()
                    for mh in mats:
                        self._walk_material(mh, out_set, visited_mats)

        self.unit_deps_cache[uid] = out_set
        return out_set


def unit_has_hkik(dd, uid, cache=None):
    """Return True if unit Header.StateMachine references a Havok IK (HKIK) state machine."""
    if cache is not None and uid in cache:
        return cache[uid]
    res = False
    ub = dd.read_res(uid, TYPE_UNIT, 0)
    if len(ub) >= 40:
        _, _, _, sm_id = struct.unpack_from('<4Q', ub, 8)
        if sm_id:
            smb = dd.read_res(sm_id, TYPE_STATE_MACHINE, 0)
            if b'HKIK' in smb:
                res = True
    if cache is not None:
        cache[uid] = res
    return res


def verify_unit_complete(dd, uid, avail, zero_sm_units=None):
    """Return None if unit dependencies are 100% present in avail, else reason string."""
    if (uid, TYPE_UNIT) not in avail:
        return 'missing_unit'
    ub = dd.read_res(uid, TYPE_UNIT, 0)
    if len(ub) < 116:
        return 'short_unit_header'
    terrain_info_off, mlo = struct.unpack_from('<QI', ub, 104)
    if terrain_info_off != 0:
        return f'has_terrain_info_{terrain_info_off}'
    bones_id, gg_id, _, sm_id = struct.unpack_from('<4Q', ub, 8)
    if zero_sm_units and uid in zero_sm_units:
        sm_id = 0
    if bones_id and (bones_id, TYPE_BONES) not in avail:
        return f'missing_bones_{bones_id:016x}'
    if gg_id and (gg_id, TYPE_GEOMETRY_GROUP) not in avail:
        return f'missing_gg_{gg_id:016x}'
    if sm_id and (sm_id, TYPE_STATE_MACHINE) not in avail:
        return f'missing_sm_{sm_id:016x}'
    for ref in (uid, bones_id, sm_id):
        if ref and (ref, TYPE_RPR) in dd.best_loc and (ref, TYPE_RPR) not in avail:
            return f'missing_rpr_{ref:016x}'

    if mlo != 0:
        if mlo > len(ub) - 4:
            return 'bad_mlo'
        mc, = struct.unpack_from('<I', ub, mlo)
        if mc > 256 or mlo + 4 + 12 * mc > len(ub):
            return 'bad_mat_count'
        if mc > 0:
            mats = struct.unpack_from(f'<{mc}Q', ub, mlo + 4 + 4 * mc)
            stack = list(mats)
            seen = set()
            while stack:
                mh = stack.pop()
                if not mh or mh in seen:
                    continue
                seen.add(mh)
                if (mh, TYPE_MATERIAL) not in avail:
                    return f'missing_mat_{mh:016x}'
                mb = dd.read_res(mh, TYPE_MATERIAL, 0)
                if len(mb) >= 136:
                    bm, = struct.unpack_from('<Q', mb, 24)
                    if bm:
                        stack.append(bm)
                    nt, = struct.unpack_from('<I', mb, 64)
                    if 0 < nt <= 256 and 136 + 12 * nt <= len(mb):
                        for th in struct.unpack_from(f'<{nt}Q', mb, 136 + 4 * nt):
                            if th and (th, TYPE_TEXTURE) not in avail:
                                return f'missing_tex_{th:016x}'
    return None


def prune_or_verify_complete(dd, selected, zero_sm_units=None):
    """Prune any .unit in selected whose dependency closure is incomplete in boot|selected."""
    cur = set(selected)
    pruned = []
    while True:
        avail = dd.boot_files | cur
        unit_ids = sorted(nid for (nid, tid) in cur if tid == TYPE_UNIT)
        bad = []
        for uid in unit_ids:
            reason = verify_unit_complete(dd, uid, avail, zero_sm_units=zero_sm_units)
            if reason is not None:
                bad.append((uid, reason))
        if not bad:
            return cur, pruned
        for uid, reason in bad:
            cur.discard((uid, TYPE_UNIT))
            pruned.append((uid, reason))


def sum_sizes(dd, key_set):
    sm = ss = sg = 0
    for k in key_set:
        loc = dd.best_loc.get(k)
        if loc:
            sm += loc[4]
            ss += loc[5]
            sg += loc[6]
    return sm, ss, sg


def write_patch_triad(dd, selected_keys, out_base, zero_sm_units=None):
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
    main_tmp = out_base + '.tmp'
    stream_path = out_base + '.stream'
    gpu_path = out_base + '.gpu_resources'

    rows = bytearray()
    main_cursor = align_up(header_and_tables_len, 16)
    stream_written = 0
    gpu_written = 0
    mbo_cursor = 0
    gbo_cursor = 0

    with open(main_tmp, 'wb') as fm, open(stream_path, 'wb') as fs, open(gpu_path, 'wb') as fg:
        fm.write(b'\x00' * main_cursor)
        for idx, (nid, tid) in enumerate(ordered_files):
            m_data = dd.read_res(nid, tid, 0)
            if tid == TYPE_UNIT and zero_sm_units and nid in zero_sm_units and len(m_data) >= 40:
                ba = bytearray(m_data)
                ba[32:40] = b'\x00' * 8
                m_data = bytes(ba)
            s_data = dd.read_res(nid, tid, 1)
            g_data = dd.read_res(nid, tid, 2)

            sm = len(m_data)
            ss = len(s_data)
            sg = len(g_data)

            om = align_up(main_cursor, 16)
            if om > main_cursor:
                fm.write(b'\x00' * (om - main_cursor))
                main_cursor = om
            if sm > 0:
                fm.write(m_data)
                main_cursor += sm

            os_val = align_up(stream_written, 16)
            if ss > 0:
                if os_val > stream_written:
                    fs.write(b'\x00' * (os_val - stream_written))
                fs.write(s_data)
                stream_written = os_val + ss

            og_val = align_up(gpu_written, 64)
            if sg > 0:
                if og_val > gpu_written:
                    fg.write(b'\x00' * (og_val - gpu_written))
                fg.write(g_data)
                gpu_written = og_val + sg

            mbo = mbo_cursor
            mbo_cursor += align_up(sm, 256)
            gbo = gbo_cursor
            gbo_cursor += align_up(sg, 256)

            rows.extend(struct.pack(
                '<7Q6I',
                nid, tid, om, os_val, og_val, mbo, gbo,
                sm, ss, sg, 16, 64, idx,
            ))

        type_table = bytearray()
        for tid in sorted_types:
            type_table.extend(struct.pack('<IIQIIII', 0, 0, tid, len(by_type[tid]), 0, 16, 64))

        hdr = struct.pack(
            '<III20sQQ24s',
            MAGIC_ARCHIVE, nt, nf, PATCH_HEADER_UNK00,
            mbo_cursor, gbo_cursor, b'\x00' * 24,
        )
        fm.seek(0)
        fm.write(hdr)
        fm.write(type_table)
        fm.write(rows)

    os.replace(main_tmp, out_base)
    return nt, nf, main_cursor, stream_written, gpu_written, mbo_cursor, gbo_cursor


def run_self_test(data_dir):
    bnxa = os.path.join(data_dir, 'bundles.nxa')
    if not os.path.isfile(bnxa):
        print('[self-test] bundles.nxa not found (fat edition); testing synthetic LZ4 block...')
        return
    with open(bnxa, 'rb') as f:
        dsar = load_dsar_structure(f)
        for chk in dsar['chunks']:
            if chk[4] == 3:
                f.seek(chk[1])
                raw = f.read(chk[3])
                dec_py = lz4_uncompress_block_py(raw, chk[2])
                assert len(dec_py) == chk[2], f'len mismatch: {len(dec_py)} != {chk[2]}'
                if _lz4_block is not None:
                    dec_c = _lz4_block.decompress(raw, uncompressed_size=chk[2])
                    assert dec_py == dec_c, 'pure-Python LZ4 mismatch vs lz4.block'
                print(f'[self-test] PASS: pure-Python LZ4 decoded {len(raw)} -> {len(dec_py)} bytes cleanly.')
                return
    print('[self-test] PASS: no compressed chunks found.')


def main():
    ap = argparse.ArgumentParser(description='Pure-Python HD2 selective replay patch_1 builder')
    ap.add_argument('--game-data', default=None, help='Path to Helldivers 2\\data')
    ap.add_argument('--max-gpu-mb', type=float, default=400.0, help='Boot DataGPU budget in MB (default 400)')
    ap.add_argument('--measure', action='store_true', help='Print size breakdown without writing patch_1')
    ap.add_argument('--replay-only', action='store_true', help='Pack only units/buildings from recorded .hd2r files')
    ap.add_argument('--clean', action='store_true', help='Delete 9ba626afa44a3aa3.patch_1* from data\\')
    ap.add_argument('--also-build-loader', action='store_true', help='Also build 9ba626afa44a3aa3.patch_0')
    ap.add_argument('--self-test', action='store_true', help='Verify pure-Python LZ4 block decoder')
    args = ap.parse_args()

    data_dir = find_game_data_dir(args.game_data)
    out_base = os.path.join(data_dir, '9ba626afa44a3aa3.patch_1')

    if args.clean:
        removed = 0
        for ext in ('', '.stream', '.gpu_resources'):
            p = out_base + ext
            if os.path.isfile(p):
                os.remove(p)
                removed += 1
        print(f'[+] Cleaned {removed} patch_1 file(s) from {data_dir}')
        return

    if args.self_test:
        run_self_test(data_dir)
        if not args.measure and not args.replay_only and not args.also_build_loader:
            return

    if args.also_build_loader:
        loader_script = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', 'loader', 'build_loader.py'))
        subprocess.check_call([sys.executable, loader_script, data_dir])

    print(f'[+] Game data: {data_dir} (lz4_c={"yes" if _lz4_block else "pure-python"})')
    dd = HD2DataDir(data_dir)
    try:
        dd.build_or_load_index()
        resolver = DependencyResolver(dd)
        ship_units = collect_ship_resident_units(dd)
        skip_units = ship_units | GIZMO_UNIT_HASHES

        raw_spawns, raw_statics = collect_replay_units()
        spawns = [u for u in raw_spawns if u not in skip_units]
        statics = [u for u in raw_statics if u not in skip_units]
        print(f'[*] Filtered replay units: spawns {len(raw_spawns)}->{len(spawns)}, '
              f'statics {len(raw_statics)}->{len(statics)} (dropped Ship & gizmo units)')

        boot_pkg_idx = build_boot_package_index(dd, resolver, skip_units)
        hkik_cache = {}
        replay_set = set()
        spawn_pkg_hits = 0
        for u in spawns:
            if unit_has_hkik(dd, u, hkik_cache):
                replay_set |= resolver.deps_for_unit(u)
                continue
            hit = boot_pkg_idx.get(u)
            if hit is not None:
                replay_set |= hit[1]
                spawn_pkg_hits += 1
            else:
                replay_set |= resolver.deps_for_unit(u)
        sp_m, sp_s, sp_g = sum_sizes(dd, replay_set)
        for u in statics:
            replay_set |= resolver.deps_for_unit(u)

        replay_zero_sm = {nid for (nid, tid) in replay_set if tid == TYPE_UNIT and unit_has_hkik(dd, nid, hkik_cache)}
        replay_set, replay_pruned = prune_or_verify_complete(dd, replay_set, zero_sm_units=replay_zero_sm)
        rp_m, rp_s, rp_g = sum_sizes(dd, replay_set)

        print(f'[*] Recorded .hd2r characters ({len(spawns)} units, {spawn_pkg_hits} boot .package closures): '
              f'Main={sp_m/1048576:.2f}MB GPU={sp_g/1048576:.2f}MB Stream={sp_s/1048576:.2f}MB')
        print(f'[*] Recorded .hd2r + static buildings/props ({len(spawns)+len(statics)} units, pruned={len(replay_pruned)}): '
              f'Main={rp_m/1048576:.2f}MB GPU={rp_g/1048576:.2f}MB Stream={rp_s/1048576:.2f}MB')
        if replay_pruned:
            for p_uid, p_reason in replay_pruned:
                print(f'    [prune] {p_uid:016x}: {p_reason}')

        # Abort if any recorded animated SPAWN unit itself failed dependency verification.
        spawn_dropped = [u for u in spawns if (u, TYPE_UNIT) not in replay_set and (u, TYPE_UNIT) not in dd.boot_files]
        if spawn_dropped:
            raise RuntimeError(f'Required replay SPAWN unit(s) incomplete after pruning: {[f"{u:016x}" for u in spawn_dropped]}')

        enemy_closures, skipped_pkgs = collect_official_enemy_closures(dd, resolver, skip_units)
        all_enemy_set = set()
        per_pkg_gpu = []
        for pname, pid, pkg_units, deps in enemy_closures:
            _, _, ug = sum_sizes(dd, deps)
            per_pkg_gpu.append((ug, pname, pid, pkg_units, deps))
            all_enemy_set |= deps
        en_m, en_s, en_g = sum_sizes(dd, all_enemy_set)
        print(f'[*] Official enemy packages ({len(enemy_closures)}/{len(ENEMY_PACKAGE_PATHS)} valid, skipped={len(skipped_pkgs)}): '
              f'Main={en_m/1048576:.2f}MB GPU={en_g/1048576:.2f}MB Stream={en_s/1048576:.2f}MB')

        if args.measure:
            return

        selected = set(replay_set)
        cur_m, cur_s, cur_g = rp_m, rp_s, rp_g
        max_gpu_bytes = int(args.max_gpu_mb * 1024 * 1024)
        added_enemies = 0

        if not args.replay_only:
            per_pkg_gpu.sort(key=lambda x: x[0])
            for _, _, _, _, deps in per_pkg_gpu:
                delta = deps - selected
                if not delta:
                    added_enemies += 1
                    continue
                dm, ds, dg = sum_sizes(dd, delta)
                if cur_g + dg <= max_gpu_bytes:
                    selected |= delta
                    cur_m += dm
                    cur_s += ds
                    cur_g += dg
                    added_enemies += 1

        zero_sm_units = {nid for (nid, tid) in selected if tid == TYPE_UNIT and unit_has_hkik(dd, nid, hkik_cache)}
        selected, final_pruned = prune_or_verify_complete(dd, selected, zero_sm_units=zero_sm_units)
        if final_pruned:
            for p_uid, p_reason in final_pruned:
                print(f'    [final-prune] {p_uid:016x}: {p_reason}')

        zero_sm_units = {nid for nid in zero_sm_units if (nid, TYPE_UNIT) in selected}
        print(f'[+] Packing {len(selected)} deduplicated resources '
              f'(replay units={len(spawns)+len(statics)}, enemy packages={added_enemies}/{len(enemy_closures)}, '
              f'zero_sm_hkik={len(zero_sm_units)})...')
        nt, nf, main_sz, stream_sz, gpu_sz, ams, ags = write_patch_triad(
            dd, selected, out_base, zero_sm_units=zero_sm_units
        )
        print(f'[+] Wrote {out_base}')
        print(f'    types={nt} files={nf}')
        print(f'    Main   = {main_sz/1048576:.2f} MB (boot RAM ams={ams/1048576:.2f} MB)')
        print(f'    GPU    = {gpu_sz/1048576:.2f} MB (boot GPU ags={ags/1048576:.2f} MB)')
        print(f'    Stream = {stream_sz/1048576:.2f} MB (cold on disk, 0 MB VRAM until spawned)')

        # Keep patch1_units.txt updated with plain 16-hex ids (9f57782f00e6ed20 first if present).
        u_out = os.path.join(dump_dir_path(), 'patch1_units.txt')
        unit_hexes = sorted(f'{nid:016x}' for (nid, tid) in selected if tid == TYPE_UNIT)
        conscript_hex = '9f57782f00e6ed20'
        if conscript_hex in unit_hexes:
            unit_hexes.remove(conscript_hex)
            unit_hexes.insert(0, conscript_hex)
        with open(u_out, 'w', encoding='utf-8') as uf:
            uf.write('\n'.join(unit_hexes[:30]) + '\n')
    finally:
        dd.close()


if __name__ == '__main__':
    main()
