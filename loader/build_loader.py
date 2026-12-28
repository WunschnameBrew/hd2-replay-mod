#!/usr/bin/env python3
"""Packs loader.lua into 9ba626afa44a3aa3.patch_0 and optionally deploys/uninstalls."""
import argparse
import os
import shutil
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.normpath(os.path.join(HERE, '..'))
sys.path.insert(0, HERE)
import hd2_patch as h  # noqa: E402


def verify_patch(patch_path):
    """Verify Stingray magic and confirm no unreplaced loader placeholders remain."""
    with open(patch_path, 'rb') as f:
        data = f.read()
    if len(data) < 72:
        raise RuntimeError(f'Built patch too small ({len(data)}B): {patch_path}')
    magic, _, _ = struct.unpack_from('<III', data, 0)
    if magic != h.MAGIC:
        raise RuntimeError(f'Bad archive magic {magic:#010x} in {patch_path}')
    for token in (b'@@MOD_ROOT@@', b'@@REPLAY_PATH@@', b'@@RECORDER_PATH@@'):
        if token in data:
            raise RuntimeError(f'Unreplaced placeholder {token.decode("ascii")} in {patch_path}')


def uninstall_patches(data_dir):
    """Remove mod patch_0..patch_2 triads from Helldivers 2\\data."""
    removed = 0
    for idx in (0, 1, 2):
        base = os.path.join(data_dir, f'9ba626afa44a3aa3.patch_{idx}')
        for ext in ('', '.gpu_resources', '.stream'):
            p = base + ext
            if os.path.isfile(p):
                os.remove(p)
                print(f'[-] Removed {p}')
                removed += 1
    if removed == 0:
        print(f'[+] No HD2ReplayMod patch files found in {data_dir}')
    else:
        print(f'[+] Uninstalled {removed} file(s) from {data_dir}')


def main():
    ap = argparse.ArgumentParser(description='Build and deploy HD2ReplayMod loader patch_0')
    ap.add_argument('out_dir', nargs='?', default=os.path.join(HERE, 'out'))
    ap.add_argument('--game-data', default=None, help='Path to Helldivers 2\\data (auto-detected if omitted)')
    ap.add_argument('--header-from', default=None, help='Optional working patch_0 to copy 60-byte header from')
    ap.add_argument('--deploy', action='store_true', help='Copy built patch_0 triad to Helldivers 2\\data')
    ap.add_argument('--uninstall', action='store_true', help='Remove HD2ReplayMod patch_0..2 files from Helldivers 2\\data')
    args = ap.parse_args()

    if args.uninstall:
        data_dir = h.find_game_data_dir(args.game_data)
        uninstall_patches(data_dir)
        return

    data_dir = None
    if args.deploy:
        data_dir = h.find_game_data_dir(args.game_data)

    header = h.DEFAULT_HEADER
    hdr_src = args.header_from
    if not hdr_src and data_dir:
        existing = os.path.join(data_dir, h.PATCH_NAME)
        if os.path.isfile(existing):
            hdr_src = existing
    if hdr_src:
        with open(hdr_src, 'rb') as f:
            hdr_bytes = f.read(72)
        if len(hdr_bytes) == 72:
            header = hdr_bytes[12:72]

    h.ensure_dump_dir()
    os.makedirs(args.out_dir, exist_ok=True)

    replay_path = os.path.join(REPO_ROOT, 'replay', 'player.lua')
    recorder_path = os.path.join(REPO_ROOT, 'replay', 'recorder.lua')

    with open(os.path.join(HERE, 'loader.lua'), 'r', encoding='utf-8') as f:
        src = f.read()

    src = (
        src.replace('@@MOD_ROOT@@', REPO_ROOT)
           .replace('@@REPLAY_PATH@@', replay_path)
           .replace('@@RECORDER_PATH@@', recorder_path)
    )

    patch_path = os.path.join(args.out_dir, h.PATCH_NAME)
    h.write_lua_archive(patch_path, [(h.resource_hash('boot'), h.lua_resource(src.encode('utf-8')))], header)
    verify_patch(patch_path)

    print(f'[+] Built Hot-Reload Loader patch: {patch_path}')
    print(f'    MOD_ROOT -> {REPO_ROOT}')
    print(f'    REPLAY   -> {replay_path}')
    print(f'    RECORDER -> {recorder_path}')

    if data_dir:
        for ext in ('', '.gpu_resources', '.stream'):
            shutil.copy2(patch_path + ext, os.path.join(data_dir, h.PATCH_NAME + ext))
        print(f'[+] Deployed loader patch to {data_dir}')


if __name__ == '__main__':
    main()
