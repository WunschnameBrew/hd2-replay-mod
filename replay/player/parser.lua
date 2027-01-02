-- ============================================================================
-- HD2 REPLAY PLAYER - .hd2r / .hd2i REPLAY & META PARSER
-- ============================================================================

local M = {}

local G = _G
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local io_ = rawget(G, 'io')

local type, tostring, tonumber, pcall = type, tostring, tonumber, pcall
local floor, max, sqrt = math_.floor, math_.max, math_.sqrt
local sub, lower, fmt, gmatch, byte = string_.sub, string_.lower, string_.format, string_.gmatch, string_.byte

local INV_32767 = 1.0 / 32767.0

local function read_u32(s, pos)
    local b0, b1, b2, b3 = byte(s, pos, pos + 3)
    return b0 + b1 * 256 + b2 * 65536 + b3 * 16777216
end

local function read_i32(s, pos)
    local u = read_u32(s, pos)
    if u >= 2147483648 then return u - 4294967296 end
    return u
end

local function read_u16(s, pos)
    local b0, b1 = byte(s, pos, pos + 1)
    return b0 + b1 * 256
end

local function read_i16(s, pos)
    local b0, b1 = byte(s, pos, pos + 1)
    local u = b0 + b1 * 256
    if u >= 32768 then return u - 65536 end
    return u
end

local function unpack_q3(s, pos)
    local qx = read_i16(s, pos) * INV_32767
    local qy = read_i16(s, pos + 2) * INV_32767
    local qz = read_i16(s, pos + 4) * INV_32767
    local w2 = 1.0 - qx * qx - qy * qy - qz * qz
    local qw = w2 > 0.0 and sqrt(w2) or 0.0
    return qx, qy, qz, qw
end

local function parse_bin_payload(raw, units_by_id, prev_by_id)
    local total = #raw
    if total < 10 or byte(raw, 1) ~= 66 then return nil end
    local payload_len = read_u32(raw, 7)
    local stop_pos = 10 + payload_len
    if stop_pos > total then stop_pos = total end

    local by_id, ids = {}, {}
    local pos = 11
    while pos + 4 <= stop_pos do
        local uid = read_u32(raw, pos)
        local uflags = byte(raw, pos + 4)
        pos = pos + 5
        if uflags == 2 then
            local prev = prev_by_id and prev_by_id[uid] or nil
            if prev then
                by_id[uid] = prev
                ids[#ids + 1] = uid
            end
        else
            if pos + 17 > stop_pos then break end
            local rx = read_i32(raw, pos) * 0.001
            local ry = read_i32(raw, pos + 4) * 0.001
            local rz = read_i32(raw, pos + 8) * 0.001
            local qx, qy, qz, qw = unpack_q3(raw, pos + 12)
            pos = pos + 18

            local st = units_by_id[uid]
            local pa, ra = nil, nil
            if uflags == 3 then
                local prev = prev_by_id and prev_by_id[uid] or nil
                if prev then
                    pa = prev.bpos
                    ra = prev.brot
                end
            elseif uflags == 4 and st and st.rig then
                local n_pos = st.rig.n_pos
                local n_bones = #st.rig.names
                local pbytes = n_pos * 6
                if pos + pbytes + 1 <= stop_pos and n_bones > 0 then
                    if n_pos > 0 then
                        pa = {}
                        for k = 0, n_pos - 1 do
                            local off = pos + k * 6
                            local base = k * 3
                            pa[base + 1] = read_i16(raw, off) * 0.0005
                            pa[base + 2] = read_i16(raw, off + 2) * 0.0005
                            pa[base + 3] = read_i16(raw, off + 4) * 0.0005
                        end
                    end
                    pos = pos + pbytes
                    local count = read_u16(raw, pos)
                    pos = pos + 2
                    local need = count * 8
                    if pos + need - 1 <= stop_pos then
                        ra = {}
                        local prev = prev_by_id and prev_by_id[uid] or nil
                        local prev_brot = prev and prev.brot or nil
                        if prev_brot then
                            for k = 1, 4 * n_bones do ra[k] = prev_brot[k] end
                        else
                            for k = 0, n_bones - 1 do
                                local base = k * 4
                                ra[base + 1] = 0; ra[base + 2] = 0; ra[base + 3] = 0; ra[base + 4] = 1
                            end
                        end
                        for c = 1, count do
                            local j = read_u16(raw, pos)
                            local bqx, bqy, bqz, bqw = unpack_q3(raw, pos + 2)
                            pos = pos + 8
                            if j >= 1 and j <= n_bones then
                                local base = (j - 1) * 4
                                ra[base + 1] = bqx; ra[base + 2] = bqy; ra[base + 3] = bqz; ra[base + 4] = bqw
                            end
                        end
                    else
                        break
                    end
                else
                    break
                end
            elseif uflags == 1 and st and st.rig then
                local n_pos = st.rig.n_pos
                local n_bones = #st.rig.names
                local need = (n_pos + n_bones) * 6
                if pos + need - 1 <= stop_pos and n_bones > 0 then
                    if n_pos > 0 then
                        pa = {}
                        for k = 0, n_pos - 1 do
                            local off = pos + k * 6
                            local base = k * 3
                            pa[base + 1] = read_i16(raw, off) * 0.0005
                            pa[base + 2] = read_i16(raw, off + 2) * 0.0005
                            pa[base + 3] = read_i16(raw, off + 4) * 0.0005
                        end
                    end
                    ra = {}
                    local roff = pos + n_pos * 6
                    for k = 0, n_bones - 1 do
                        local off = roff + k * 6
                        local bqx, bqy, bqz, bqw = unpack_q3(raw, off)
                        local base = k * 4
                        ra[base + 1] = bqx
                        ra[base + 2] = bqy
                        ra[base + 3] = bqz
                        ra[base + 4] = bqw
                    end
                    pos = pos + need
                else
                    break
                end
            end

            if st then
                by_id[uid] = {
                    rx = rx, ry = ry, rz = rz,
                    qx = qx, qy = qy, qz = qz, qw = qw,
                    bpos = pa, brot = ra,
                }
                ids[#ids + 1] = uid
            end
        end
    end
    return by_id, ids
end

local function parse_meta_line(tag, line, pipe1, rigs, units_by_id, unit_list, statics, state)
    if tag == 'RIG' then
        local h, d, np, csv = line:match('^RIG|([^|]+)|(%d+)|(%d+)|(.*)$')
        if h then
            local names = {}
            if csv and csv ~= '' then
                for nm in gmatch(csv, '[^,]+') do
                    names[#names + 1] = nm
                end
            end
            rigs[lower(h)] = { is_diver = (tonumber(d) == 1), n_pos = tonumber(np) or 0, names = names }
        end
        return true
    elseif tag == 'SPAWN' then
        local sp_t, uid_s, h, d_s, loc_s = line:match('^SPAWN|([^|]+)|(%d+)|([^|]+)|(%d+)|(%d+)')
        if uid_s then
            local uid = tonumber(uid_s)
            local hl = lower(h)
            local is_d = (tonumber(d_s) == 1)
            local is_l = (tonumber(loc_s) == 1)
            local st = {
                id = uid, hash = hl, is_diver = is_d, is_local = is_l,
                spawn_t = tonumber(sp_t) or 0,
                rig = rigs[hl], end_t = nil,
                attachments = {}, attach_seen = {}, attach_offsets = {},
                frames = {}, rx = {}, ry = {}, rz = {},
                qx = {}, qy = {}, qz = {}, qw = {},
                bpos = {}, brot = {},
            }
            units_by_id[uid] = st
            unit_list[#unit_list + 1] = st
            if is_l and not state.local_uid then state.local_uid = uid end
        end
        return true
    elseif tag == 'ATTACH' then
        local uid_s, gh, off_s = line:match('^ATTACH|(%d+)|([^|]+)|?(.*)$')
        local st = uid_s and units_by_id[tonumber(uid_s)] or nil
        if st and gh then
            local gl = lower(gh)
            if not st.attach_seen[gl] then
                st.attach_seen[gl] = true
                st.attachments[#st.attachments + 1] = gl
            end
            if off_s and off_s ~= '' and st.attach_offsets and not st.attach_offsets[gl] then
                local ox_s, oy_s, oz_s = off_s:match('^([^,]+),([^,]+),([^,]+)$')
                if ox_s then
                    st.attach_offsets[gl] = { tonumber(ox_s) or 0, tonumber(oy_s) or 0, tonumber(oz_s) or 0 }
                end
            end
        end
        return true
    elseif tag == 'END' then
        local t_s, uid_s = line:match('^END|([^|]+)|(%d+)')
        local st = uid_s and units_by_id[tonumber(uid_s)] or nil
        if st and t_s then
            st.end_t = tonumber(t_s)
        end
        return true
    elseif tag == 'STATIC' then
        local payload = sub(line, pipe1 + 1)
        for item in gmatch(payload, '[^;]+') do
            local h, sx, sy, sz, qx, qy, qz, qw, scx, scy, scz = item:match(
                '^([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+)$')
            if not h then
                h, sx, sy, sz, qx, qy, qz, qw = item:match(
                    '^([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+),([^,]+)$')
            end
            if h then
                statics[#statics + 1] = {
                    lower(h),
                    tonumber(sx) or 0, tonumber(sy) or 0, tonumber(sz) or 0,
                    tonumber(qx) or 0, tonumber(qy) or 0, tonumber(qz) or 0, tonumber(qw) or 1,
                    tonumber(scx) or 1, tonumber(scy) or 1, tonumber(scz) or 1,
                }
            end
        end
        return true
    end
    return false
end

local function parse_unit_sample(ublk, units_by_id)
    local nums = {}
    local n_cnt = 0
    for ns in gmatch(ublk, '[^,]+') do
        n_cnt = n_cnt + 1
        nums[n_cnt] = tonumber(ns) or 0
    end
    if n_cnt < 8 then return nil end
    local uid = nums[1]
    local st = units_by_id[uid]
    if not st then return nil end
    local pa, ra = nil, nil
    if n_cnt > 8 and st.rig then
        local n_pos = st.rig.n_pos
        local n_bones = #st.rig.names
        local need = 8 + 3 * n_pos + 4 * n_bones
        if n_cnt >= need and n_bones > 0 then
            if n_pos > 0 then
                pa = {}
                local off = 8
                for k = 1, 3 * n_pos do pa[k] = nums[off + k] end
            end
            ra = {}
            local roff = 8 + 3 * n_pos
            for k = 1, 4 * n_bones do ra[k] = nums[roff + k] end
        end
    end
    return uid, st, nums[2], nums[3], nums[4], nums[5], nums[6], nums[7], nums[8], pa, ra
end

local function parse_tick_payload(payload, units_by_id)
    local by_id, ids = {}, {}
    for ublk in gmatch(payload, '[^;]+') do
        local uid, _, rx, ry, rz, qx, qy, qz, qw, pa, ra = parse_unit_sample(ublk, units_by_id)
        if uid then
            by_id[uid] = {
                rx = rx, ry = ry, rz = rz,
                qx = qx, qy = qy, qz = qz, qw = qw,
                bpos = pa, brot = ra,
            }
            ids[#ids + 1] = uid
        end
    end
    return by_id, ids
end

local function find_bracket(frames, t)
    local n = #frames
    if n == 0 then return 0, 0, 0 end
    if t <= frames[1] then return 1, 1, 0 end
    if t >= frames[n] then return n, n, 0 end
    local lo, hi = 1, n
    while lo + 1 < hi do
        local mid = floor((lo + hi) * 0.5)
        if frames[mid] <= t then lo = mid else hi = mid end
    end
    local dt = frames[hi] - frames[lo]
    local a = dt > 1e-5 and ((t - frames[lo]) / dt) or 0
    return lo, hi, a
end

function M.new(deps)
    local dump_dir = deps.dump_dir or ''
    local max_inmem_bytes = deps.max_inmem_bytes or (80 * 1024 * 1024)
    local plog = deps.plog
    local latest_ptr = dump_dir .. 'latest_replay.txt'

    local function find_latest_replay()
        if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return nil, 'io.open missing' end
        local ok_l, lf = pcall(io_.open, latest_ptr, 'r')
        if not (ok_l and lf) then
            return nil, 'No latest_replay.txt (press F12 to record a fight first)'
        end
        local fname = lf:read('*l')
        lf:close()
        if type(fname) ~= 'string' then return nil, 'Empty latest_replay.txt' end
        fname = fname:gsub('%s+', '')
        if fname == '' then return nil, 'Empty latest_replay.txt' end
        local full = dump_dir .. fname
        local ok_f, tf = pcall(io_.open, full, 'r')
        if not (ok_f and tf) then
            return nil, 'Cannot open ' .. fname
        end
        tf:close()
        return full, fname
    end

    local function load_replay_file(path)
        local f, err = io_.open(path, 'rb')
        if not f then return nil, tostring(err) end
        local ok_s, sz = pcall(f.seek, f, 'end')
        if ok_s and type(sz) == 'number' and sz > max_inmem_bytes then
            pcall(f.close, f)
            return nil, 'FILE > 80MB: RUN BUILD_REPLAY --INDEX-ONLY'
        end
        pcall(f.seek, f, 'set', 0)

        local rigs = {}
        local units_by_id = {}
        local unit_list = {}
        local statics = {}
        local max_t = 0
        local state = { local_uid = nil }
        local prev_by_id = nil

        while true do
            local b0 = f:read(1)
            if not b0 then break end
            if b0 == 'B' then
                local hdr = f:read(9)
                if not hdr or #hdr < 9 then break end
                local t_ms = read_u32(hdr, 2)
                local plen = read_u32(hdr, 6)
                local payload = plen > 0 and f:read(plen) or ''
                if plen > 0 and (not payload or #payload < plen) then break end
                local nxt = f:read(1)
                if nxt and nxt ~= '\n' then f:seek('cur', -1) end
                local t = t_ms * 0.001
                if t > max_t then max_t = t end
                local by_id, ids = parse_bin_payload(b0 .. hdr .. payload, units_by_id, prev_by_id)
                if by_id then
                    prev_by_id = by_id
                    for k = 1, #ids do
                        local uid = ids[k]
                        local st = units_by_id[uid]
                        local s = by_id[uid]
                        if st and s then
                            local fi = #st.frames + 1
                            st.frames[fi] = t
                            st.rx[fi] = s.rx
                            st.ry[fi] = s.ry
                            st.rz[fi] = s.rz
                            st.qx[fi] = s.qx
                            st.qy[fi] = s.qy
                            st.qz[fi] = s.qz
                            st.qw[fi] = s.qw
                            if s.bpos then st.bpos[fi] = s.bpos end
                            if s.brot then st.brot[fi] = s.brot end
                        end
                    end
                end
            else
                local rest = f:read('*l')
                local line = b0 .. (rest or '')
                if #line > 2 then
                    line = line:gsub('\r$', '')
                    local pipe1 = line:find('|', 1, true)
                    if pipe1 then
                        local tag = sub(line, 1, pipe1 - 1)
                        if not parse_meta_line(tag, line, pipe1, rigs, units_by_id, unit_list, statics, state) and tag == 'T' then
                            local pipe2 = line:find('|', pipe1 + 1, true)
                            if pipe2 then
                                local t = tonumber(sub(line, pipe1 + 1, pipe2 - 1))
                                if t then
                                    if t > max_t then max_t = t end
                                    local payload = sub(line, pipe2 + 1)
                                    for ublk in gmatch(payload, '[^;]+') do
                                        local _, st, rx, ry, rz, qx, qy, qz, qw, pa, ra = parse_unit_sample(ublk, units_by_id)
                                        if st then
                                            local fi = #st.frames + 1
                                            st.frames[fi] = t
                                            st.rx[fi] = rx
                                            st.ry[fi] = ry
                                            st.rz[fi] = rz
                                            st.qx[fi] = qx
                                            st.qy[fi] = qy
                                            st.qz[fi] = qz
                                            st.qw[fi] = qw
                                            if pa then st.bpos[fi] = pa end
                                            if ra then st.brot[fi] = ra end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
        f:close()

        return {
            streaming = false,
            units = unit_list,
            statics = statics,
            max_t = max_t,
            local_uid = state.local_uid or (unit_list[1] and unit_list[1].id or nil),
        }
    end

    local function load_replay_index(idx_path, hd2r_path)
        local f, err = io_.open(idx_path, 'r')
        if not f then return nil, tostring(err) end

        local rigs = {}
        local units_by_id = {}
        local unit_list = {}
        local statics = {}
        local tick_t, tick_off, tick_len, tick_bin, tick_kf = {}, {}, {}, {}, {}
        local last_kf = 1
        local max_t = 0
        local state = { local_uid = nil }
        local anchor_pos = nil

        for line in f:lines() do
            if #line > 2 then
                local pipe1 = line:find('|', 1, true)
                if pipe1 then
                    local tag = sub(line, 1, pipe1 - 1)
                    if not parse_meta_line(tag, line, pipe1, rigs, units_by_id, unit_list, statics, state) then
                        if tag == 'IDX' then
                            local ts_s, off_s, len_s, bin_s, kf_s = line:match('^IDX|([^|]+)|(%d+)|(%d+)|?([^|]*)|?(%d*)')
                            local tv = tonumber(ts_s)
                            local off = tonumber(off_s)
                            local len = tonumber(len_s)
                            if tv and off and len then
                                local k = #tick_t + 1
                                local is_b = (bin_s == 'B')
                                if is_b and kf_s == '1' then last_kf = k end
                                tick_t[k] = tv
                                tick_off[k] = off
                                tick_len[k] = len
                                tick_bin[k] = is_b
                                tick_kf[k] = is_b and last_kf or k
                                if tv > max_t then max_t = tv end
                            end
                        elseif tag == 'ANCHOR' then
                            local auid_s, ax_s, ay_s, az_s = line:match('^ANCHOR|([^|]+)|([^|]+)|([^|]+)|([^|]+)')
                            if ax_s then
                                anchor_pos = {
                                    uid = tonumber(auid_s),
                                    x = tonumber(ax_s) or 0,
                                    y = tonumber(ay_s) or 0,
                                    z = tonumber(az_s) or 0,
                                }
                            end
                        end
                    end
                end
            end
        end
        f:close()

        if #tick_off == 0 then
            return nil, 'INDEX HAS 0 TICKS'
        end
        local sf, serr = io_.open(hd2r_path, 'rb')
        if not sf then
            return nil, tostring(serr)
        end

        return {
            streaming = true,
            stream_f = sf,
            units = unit_list,
            units_by_id = units_by_id,
            statics = statics,
            max_t = max_t,
            local_uid = state.local_uid or (unit_list[1] and unit_list[1].id or nil),
            anchor_pos = anchor_pos,
            tick_t = tick_t,
            tick_off = tick_off,
            tick_len = tick_len,
            tick_bin = tick_bin,
            tick_kf = tick_kf,
        }
    end

    local function read_raw_tick(st, idx, prev_by_id)
        if not (st and st.f) or idx < 1 or idx > #st.tick_off then return nil end
        local off = st.tick_off[idx]
        -- Stop before the signed 32-bit fseek limit in Lua 5.1 on Windows.
        if off >= 2147483000 then
            if not st.seek_warned then
                st.seek_warned = true
                if plog then
                    plog(fmt('WARN stream offset %.0f exceeds 2GB Lua fseek limit at idx=%d', off, idx))
                end
            end
            return nil
        end
        local ok_s, cur = pcall(st.f.seek, st.f, 'set', off)
        if not (ok_s and cur) then return nil end
        local ok_r, raw = pcall(st.f.read, st.f, st.tick_len[idx])
        if not (ok_r and type(raw) == 'string') then return nil end
        if st.tick_bin and st.tick_bin[idx] then
            local by_id, ids = parse_bin_payload(raw, st.units_by_id, prev_by_id)
            if not by_id then return nil end
            return { t = st.tick_t[idx], by_id = by_id, ids = ids }
        end
        local pipe1 = raw:find('|', 1, true)
        local pipe2 = pipe1 and raw:find('|', pipe1 + 1, true) or nil
        if not pipe2 then return nil end
        local by_id, ids = parse_tick_payload(sub(raw, pipe2 + 1), st.units_by_id)
        return { t = st.tick_t[idx], by_id = by_id, ids = ids }
    end

    local function read_stream_tick(st, idx, prev_snap)
        if not (st and st.tick_bin and st.tick_bin[idx]) then
            return read_raw_tick(st, idx, nil)
        end
        local kf = (st.tick_kf and st.tick_kf[idx]) or idx
        if kf == idx then
            return read_raw_tick(st, idx, nil)
        end
        if prev_snap and st.tick_t[idx - 1] and kf < idx then
            return read_raw_tick(st, idx, prev_snap.by_id)
        end
        local snap = read_raw_tick(st, kf, nil)
        for k = kf + 1, idx do
            snap = read_raw_tick(st, k, snap and snap.by_id or nil)
        end
        return snap
    end

    -- Cache two tick snapshots (k0, k1). Do not read unchanged ticks again on each frame.
    local function ensure_stream_bracket(st, t)
        if not (st and #st.tick_t > 0) then return nil, nil, 0 end
        local i0, i1, a = find_bracket(st.tick_t, t)
        if i0 == 0 then return nil, nil, 0 end
        if i0 == st.k0 and i1 == st.k1 and st.snap0 ~= nil then
            return st.snap0, st.snap1, a
        end
        if i0 == st.k1 and st.snap1 ~= nil then
            st.k0, st.snap0 = st.k1, st.snap1
            st.k1 = i1
            if i1 == i0 then
                st.snap1 = st.snap0
            elseif i1 == i0 + 1 then
                st.snap1 = read_raw_tick(st, i1, st.snap0.by_id)
            else
                st.snap1 = read_stream_tick(st, i1, nil)
            end
            return st.snap0, st.snap1, a
        end
        if i1 == st.k0 and st.snap0 ~= nil then
            st.k1, st.snap1 = st.k0, st.snap0
            st.k0 = i0
            st.snap0 = (i0 == i1) and st.snap1 or read_stream_tick(st, i0, nil)
            return st.snap0, st.snap1, a
        end
        st.k0 = i0
        st.snap0 = read_stream_tick(st, i0, nil)
        st.k1 = i1
        if i1 == i0 then
            st.snap1 = st.snap0
        elseif i1 == i0 + 1 and st.snap0 then
            st.snap1 = read_raw_tick(st, i1, st.snap0.by_id)
        else
            st.snap1 = read_stream_tick(st, i1, nil)
        end
        return st.snap0, st.snap1, a
    end

    local function load_replay_terrain_meta()
        if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return nil end
        local ok, f = pcall(io_.open, dump_dir .. 'replay_terrain_meta.txt', 'r')
        if not (ok and f) then return nil end
        local line = f:read('*l')
        if type(line) ~= 'string' or sub(line, 1, 5) ~= 'META|' then
            f:close()
            return nil
        end
        local rx, ry, rz, ox, oy, st, nx, ny = line:match(
            '^META|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|(%d+)|(%d+)|')
        if not rx then
            f:close()
            return nil
        end
        local tiles = {}
        for tline in f:lines() do
            local th, lx, ly, lz = tline:match('^TILE|([^|]+)|([^|]+)|([^|]+)|([^|]+)')
            if th then
                tiles[#tiles + 1] = {
                    hash = lower(th),
                    lx = tonumber(lx) or 0,
                    ly = tonumber(ly) or 0,
                    lz = tonumber(lz) or 0,
                }
            end
        end
        f:close()
        if #tiles == 0 then
            tiles[1] = { hash = '469668de0855e413', lx = 0, ly = 0, lz = 0 }
        end
        return {
            ref_x = tonumber(rx) or 0, ref_y = tonumber(ry) or 0, ref_z = tonumber(rz) or 0,
            ox = tonumber(ox) or 0, oy = tonumber(oy) or 0, step = tonumber(st) or 5.35,
            nx = tonumber(nx) or 0, ny = tonumber(ny) or 0,
            tiles = tiles,
        }
    end

    local function load_unit_aliases()
        local aliases = {}
        local count = 0
        if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return aliases, 0 end
        local ok, f = pcall(io_.open, dump_dir .. 'replay_unit_aliases.txt', 'r')
        if not (ok and f) then return aliases, 0 end
        for line in f:lines() do
            local orig_h, clone_h = line:match('^ALIAS|([^|]+)|([^|]+)')
            if orig_h and clone_h then
                aliases[lower(orig_h)] = lower(clone_h)
                count = count + 1
            end
        end
        f:close()
        return aliases, count
    end

    return {
        find_latest_replay = find_latest_replay,
        load_replay_file = load_replay_file,
        load_replay_index = load_replay_index,
        read_stream_tick = read_stream_tick,
        find_bracket = find_bracket,
        ensure_stream_bracket = ensure_stream_bracket,
        load_replay_terrain_meta = load_replay_terrain_meta,
        load_unit_aliases = load_unit_aliases,
    }
end

return M
