#!/usr/bin/env python3
"""Replay .hd2r / .hd2i seek indexer, hash parser, and played-area bounds calculator."""

import os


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

    # Write to a .tmp file first and replace atomically. This prevents a partial .hd2i file on abort.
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
    # Keep the bounds square inside the captured planet radius.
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


