"""Shared Stingray Lua archive helpers for HD2ReplayMod."""
import os
import re
import struct

try:
    import winreg
except ImportError:
    winreg = None

MAGIC = 0xF0000011
LUA_TYPE = 0xA14E8DFA2CD117E2
PATCH_NAME = '9ba626afa44a3aa3.patch_0'
DEFAULT_HEADER = bytes.fromhex(
    '0000000000000000000000000000000000000000ea7b0000000000000000'
    '000000000000000000000000000000000000000000000000000000000000'
)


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


def lua_resource(src_bytes):
    """Pack UTF-8 Lua source bytes into a Stingray source Lua resource (flag 2)."""
    return struct.pack('<II', len(src_bytes), 2) + src_bytes


def write_lua_archive(path, entries, header=DEFAULT_HEADER):
    """Write a Lua-only Stingray patch archive plus empty sidecar files."""
    if len(header) != 60:
        raise ValueError(f'Expected 60-byte patch header, got {len(header)}')
    head = struct.pack('<III', MAGIC, 1, len(entries)) + header
    head += struct.pack('<QQQII', 0, LUA_TYPE, len(entries), 16, 16)
    cursor = len(head) + 80 * len(entries)
    rows = bytearray()
    body = bytearray()
    for i, (fid, data) in enumerate(entries):
        pad = -cursor % 16
        body.extend(b'\0' * pad)
        cursor += pad
        rows.extend(struct.pack('<7Q6I', fid, LUA_TYPE, cursor, 0, 0, 0, 0, len(data), 0, 0, 16, 16, i))
        body.extend(data)
        cursor += len(data)
    out = bytes(head) + bytes(rows) + bytes(body)
    out += b'\0' * (-len(out) % 16)
    with open(path, 'wb') as f:
        f.write(out)
    with open(path + '.gpu_resources', 'wb') as f:
        pass
    with open(path + '.stream', 'wb') as f:
        pass
    return out


def find_game_data_dir(explicit=None):
    """Locate Helldivers 2\\data via explicit override, Steam registry/VDF, or defaults."""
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
                    with open(vdf, 'r', encoding='utf-8', errors='replace') as vf:
                        txt = vf.read()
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


def ensure_dump_dir():
    """Ensure %LOCALAPPDATA%\\hd2dumps exists when running build scripts on Windows."""
    local_appdata = os.environ.get('LOCALAPPDATA', '')
    if local_appdata:
        os.makedirs(os.path.join(local_appdata, 'hd2dumps'), exist_ok=True)
