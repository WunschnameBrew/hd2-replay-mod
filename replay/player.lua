-- ============================================================================
-- HD2 IN-ENGINE 3D MATCH REPLAY PLAYER (Stingray / Plain Lua 5.1)
-- Loaded via loader.lua (F6 -> hot-reload).
-- Plays back .hd2r matches recorded by recorder.lua (F12) directly inside HD2
-- using real World.spawn_unit puppets + exact bone local_position/local_rotation.
--
-- Controls:
--   F7         -> Play / Stop latest replay (auto +500m Theater on Ship, Orig on Planet)
--   Shift + F7 -> Play / Stop Anchored 6m in front of your diver
--   F8         -> Play / Pause
--   F9         -> Toggle +500m Clean Space Theater + 6-DOF Free-Cam
--   F10        -> Toggle static prop spawning (PROPS: OFF / ON)
--   1-4 / 5    -> Follow active Helldiver 1-4 in Theater (W/S zoom, RMB look) / Exit follow
--   Left/Right -> Rewind -3s / Skip +3s (hold to scrub)
--   Up/Down    -> Speed cycle (0.25x, 0.5x, 1.0x, 2.0x)
-- ============================================================================

local MAX_PLAYBACK_UNITS   = 250  -- Active dynamic puppets (divers/enemies/weapons/vehicles/turrets)
local MAX_SPAWNS_PER_FRAME = 16   -- Non-diver stream spawns per frame to prevent hitches
local MAX_INMEM_BYTES      = 80 * 1024 * 1024 -- Guard Lua 5.1 heap if unindexed .hd2r exceeds 80 MB
local MAX_STATIC_PROPS     = 20000 -- Nearest static props spawned when PROPS: ON
local SPEEDS = { 0.25, 0.5, 1.0, 2.0 }

local G = _G
local S = rawget(G, 'stingray') or {}
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local table_ = rawget(G, 'table') or {}
local os_ = rawget(G, 'os')
local io_ = rawget(G, 'io')

local type, tostring, tonumber, pcall, pairs, ipairs = type, tostring, tonumber, pcall, pairs, ipairs
local floor, min, max, abs = math_.floor, math_.min, math_.max, math_.abs
local sin, cos = math_.sin, math_.cos
local sub, upper, lower, fmt, gmatch = string_.sub, string_.upper, string_.lower, string_.format, string_.gmatch
local sort, concat = table_.sort, table_.concat
local clock = (type(os_) == 'table' and type(os_.clock) == 'function') and os_.clock or function() return 0 end

local DUMP_DIR = ''
if type(os_) == 'table' and type(os_.getenv) == 'function' then
    local ok, d = pcall(os_.getenv, 'LOCALAPPDATA')
    if ok and type(d) == 'string' and d ~= '' then
        DUMP_DIR = d .. '\\hd2dumps\\'
    end
end

local LOG_FILE = DUMP_DIR .. 'player_log.txt'
local LATEST_PTR = DUMP_DIR .. 'latest_replay.txt'
local DIVER_HASH = '4d1c334d294dfa97'
local GAMEPLAY_CAM_HASH = '465f4895f3dc98d1'
local MISSING_UNIT_HASH = 'a441ca86ac27360b'

-- ============================================================================
-- SECTION 1: LOGGING, GIZMO FILTERS & RLE 5x7 TOAST BANNER
-- ============================================================================
local function plog(msg, reset)
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ok, f = pcall(io_.open, LOG_FILE, reset and 'w' or 'a')
    if ok and f then
        local ts = (type(os_) == 'table' and os_.date) and os_.date('%H:%M:%S') or '??:??:??'
        f:write('[' .. ts .. '] ' .. tostring(msg) .. '\n')
        f:flush()
        f:close()
    end
end

-- Editor marker/gizmo/volume unit hashes to never spawn as visible static props.
local GIZMO_HASHES = {}
do
    local mod_root = type(HD2_MOD_ROOT) == 'string' and HD2_MOD_ROOT or ''
    local gpath = (mod_root ~= '') and (mod_root .. '\\replay\\unit_filters.lua') or 'replay\\unit_filters.lua'
    local gf = (type(io_) == 'table' and type(io_.open) == 'function') and io_.open(gpath, 'r') or nil
    if gf then
        local src = gf:read('*a')
        pcall(gf.close, gf)
        if type(src) == 'string' and #src > 0 then
            local chunk, cerr = G.loadstring(src, '@unit_filters')
            if chunk then
                local ok_g, tbl = pcall(chunk)
                if ok_g and type(tbl) == 'table' then
                    GIZMO_HASHES = tbl
                else
                    plog('WARN: failed running unit_filters.lua: ' .. tostring(tbl))
                end
            else
                plog('WARN: syntax error in unit_filters.lua: ' .. tostring(cerr))
            end
        end
    else
        plog('WARN: missing unit_filters.lua at ' .. gpath)
    end
end

local GLYPHS = {
  ['A']='01110100011000111111100011000110001',['B']='11110100011000111110100011000111110',
  ['C']='01110100011000010000100001000101110',['D']='11100100101000110001100011001011100',
  ['E']='11111100001000011110100001000011111',['F']='11111100001000011110100001000010000',
  ['G']='01110100011000010111100011000101111',['H']='10001100011000111111100011000110001',
  ['I']='01110001000010000100001000010001110',['J']='00111000100001000010000101001001100',
  ['K']='10001100101010011000101001001010001',['L']='10000100001000010000100001000011111',
  ['M']='10001110111010110101100011000110001',['N']='10001100011100110101100111000110001',
  ['O']='01110100011000110001100011000101110',['P']='11110100011000111110100001000010000',
  ['Q']='01110100011000110001101011001001101',['R']='11110100011000111110101001001010001',
  ['S']='01111100001000001110000010000111110',['T']='11111001000010000100001000010000100',
  ['U']='10001100011000110001100011000101110',['V']='10001100011000110001100010101000100',
  ['W']='10001100011000110101101011010101010',['X']='10001100010101000100010101000110001',
  ['Y']='10001100010101000100001000010000100',['Z']='11111000010001000100010001000011111',
  ['0']='01110100011001110101110011000101110',['1']='00100011000010000100001000010001110',
  ['2']='01110100010000100010001000100011111',['3']='11110000100010000010000011000101110',
  ['4']='00010001100101010010111110001000010',['5']='11111100001111000001000011000101110',
  ['6']='00110010001000011110100011000101110',['7']='11111000010001000100010000100001000',
  ['8']='01110100011000101110100011000101110',['9']='01110100011000101111000010001001100',
  [' ']='00000000000000000000000000000000000',[':']='00000011000110000000011000110000000',
  ['-']='00000000000000011111000000000000000',['+']='00000001000010011111001000010000000',
  ['[']='01110010000100001000010000100001110',[']']='01110000100001000010000100001001110',
  ['(']='00010001000100001000010000010000010',[')']='01000001000001000010000100010001000',
  ['|']='00100001000010000100001000010000100',['.']='00000000000000000000000000110001100',
  ['/']='00001000010001000100010001000010000'
}

local glyph_cache = {}
local function get_glyph_spans(ch)
    local spans = glyph_cache[ch]
    if spans then return spans end
    local bits = GLYPHS[ch] or GLYPHS[upper(ch)] or GLYPHS[' ']
    spans = {}
    for row = 0, 6 do
        local y = 6 - row
        local col = 0
        while col <= 4 do
            local idx = row * 5 + col + 1
            if sub(bits, idx, idx) == '1' then
                local start_c = col
                while col <= 4 and sub(bits, row * 5 + col + 1, row * 5 + col + 1) == '1' do
                    col = col + 1
                end
                spans[#spans + 1] = { x = start_c, y = y, w = col - start_c }
            else
                col = col + 1
            end
        end
    end
    glyph_cache[ch] = spans
    return spans
end

local cached_gui = nil
local function drop_gui(w)
    if cached_gui then
        if w and S.World and type(S.World.destroy_gui) == 'function' then
            pcall(S.World.destroy_gui, w, cached_gui)
        end
        cached_gui = nil
    end
end

local function draw_toast(w, text, mode_tag)
    if not cached_gui then
        local ok_g, g = pcall(S.World.create_screen_gui, w, 'immediate')
        if not (ok_g and g) then return end
        cached_gui = g
    end
    local gui = cached_gui

    local screen_w, screen_h = 1920, 1080
    local app = S.Application
    if app and type(app.back_buffer_size) == 'function' then
        local ok_r, bw_s, bh_s = pcall(app.back_buffer_size)
        if ok_r and type(bw_s) == 'number' and type(bh_s) == 'number' then
            screen_w, screen_h = bw_s, bh_s
        end
    end

    local bw = #text * 12 + 30
    local bh = 34
    local bx = max(10, floor((screen_w - bw) * 0.5))
    local by = max(10, screen_h - bh - 36)

    local c_bg = S.Color(225, 10, 14, 22)
    local c_border
    if mode_tag == 'play' then
        c_border = S.Color(255, 85, 235, 110)
    elseif mode_tag == 'pause' then
        c_border = S.Color(255, 250, 200, 60)
    else
        c_border = S.Color(255, 130, 185, 255)
    end
    local c_txt = S.Color(255, 255, 255, 255)
    local gui_rect, v3, v2 = S.Gui.rect, S.Vector3, S.Vector2

    gui_rect(gui, v3(bx - 2, by - 2, 955), v2(bw + 4, bh + 4), c_border)
    gui_rect(gui, v3(bx, by, 956), v2(bw, bh), c_bg)

    local cx = bx + 15
    for i = 1, #text do
        local spans = get_glyph_spans(sub(text, i, i))
        for j = 1, #spans do
            local sp = spans[j]
            gui_rect(gui, v3(cx + sp.x * 2, by + 10 + sp.y * 2, 957), v2(sp.w * 2, 2), c_txt)
        end
        cx = cx + 12
    end
end

-- ============================================================================
-- SECTION 2: REPLAY PARSER (.hd2r)
-- ============================================================================
local function find_latest_replay()
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return nil, 'io.open missing' end
    local ok_l, lf = pcall(io_.open, LATEST_PTR, 'r')
    if not (ok_l and lf) then
        return nil, 'No latest_replay.txt (press F12 to record a fight first)'
    end
    local fname = lf:read('*l')
    lf:close()
    if type(fname) ~= 'string' then return nil, 'Empty latest_replay.txt' end
    fname = fname:gsub('%s+', '')
    if fname == '' then return nil, 'Empty latest_replay.txt' end
    local full = DUMP_DIR .. fname
    local ok_f, tf = pcall(io_.open, full, 'r')
    if not (ok_f and tf) then
        return nil, 'Cannot open ' .. fname
    end
    tf:close()
    return full, fname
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
                attachments = {}, attach_seen = {},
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
        local uid_s, gh = line:match('^ATTACH|(%d+)|([^|]+)')
        local st = uid_s and units_by_id[tonumber(uid_s)] or nil
        if st and gh then
            local gl = lower(gh)
            if not st.attach_seen[gl] then
                st.attach_seen[gl] = true
                st.attachments[#st.attachments + 1] = gl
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

local function load_replay_file(path)
    local f, err = io_.open(path, 'r')
    if not f then return nil, tostring(err) end
    local ok_s, sz = pcall(f.seek, f, 'end')
    if ok_s and type(sz) == 'number' and sz > MAX_INMEM_BYTES then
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

    for line in f:lines() do
        if #line > 2 then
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
    local tick_t, tick_off, tick_len = {}, {}, {}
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
                        local ts_s, off_s, len_s = line:match('^IDX|([^|]+)|(%d+)|(%d+)')
                        local tv = tonumber(ts_s)
                        local off = tonumber(off_s)
                        local len = tonumber(len_s)
                        if tv and off and len then
                            local k = #tick_t + 1
                            tick_t[k] = tv
                            tick_off[k] = off
                            tick_len[k] = len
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
    }
end

local function read_stream_tick(st, idx)
    if not (st and st.f) or idx < 1 or idx > #st.tick_off then return nil end
    local off = st.tick_off[idx]
    if off >= 2147483000 then
        if not st.seek_warned then
            st.seek_warned = true
            plog(fmt('WARN stream offset %.0f exceeds 2GB Lua fseek limit at idx=%d', off, idx))
        end
        return nil
    end
    local ok_s, cur = pcall(st.f.seek, st.f, 'set', off)
    if not (ok_s and cur) then return nil end
    local ok_r, line = pcall(st.f.read, st.f, st.tick_len[idx])
    if not (ok_r and type(line) == 'string') then return nil end
    local pipe1 = line:find('|', 1, true)
    local pipe2 = pipe1 and line:find('|', pipe1 + 1, true) or nil
    if not pipe2 then return nil end
    local by_id, ids = parse_tick_payload(sub(line, pipe2 + 1), st.units_by_id)
    return { t = st.tick_t[idx], by_id = by_id, ids = ids }
end

-- ============================================================================
-- SECTION 3: PLAYBACK STATE, SAFE SPAWNER & 1:1 INTERPOLATED STEPPER
-- ============================================================================
local play = {
    active = false,
    paused = false,
    t = 0,
    max_t = 0,
    speed_idx = 3, -- 1.0x
    anchor_mode = 'anchor',
    spawn_static = true,
    ox = 0, oy = 0, oz = 0,
    puppets = {},       -- { handle, u, node_ids, n_pos, n_bones, visible, phys_tick1 }
    puppets_by_id = {},
    stream = nil,
    skip_cache = {},
    logged_hashes = {},
    unit_aliases = {},
    static_handles = {},
    terrain_handles = {},
    skipped_hashes = 0,
    total_units = 0,
    teleport_tested = false,
    dp_err_logged = {},
    step_err_logged = false,
    puppet_err_logged = {},
    tp_err_logged = {},
    diag_logged = {},
    diver_all_bones = nil,
    notice = nil,
    notice_until = 0,
}

-- Clean Space Theater (+500m offset + 6-DOF Free-Cam, toggled with F9 or auto on Ship F7)
local theater = {
    active = false,
    auto = false,
    w = nil,
    worlds = {},
    hidden = {},
    scatter_was = nil,
    cam_u = nil,
    cam_node = 1,
    orig_x = 0, orig_y = 0, orig_z = 0,
    orig_qx = 0, orig_qy = 0, orig_qz = 0, orig_qw = 1,
    stage_x = 0, stage_y = 0, stage_z = 500,
    px = 0, py = -18, pz = 500,
    yaw = 0, pitch = -0.18,
    follow_slot = nil,
    follow_uid = nil,
    follow_dist = 7.0,
}

local function has_nodes(u, need)
    if not (S.Unit and u) then return false end
    local ok_a, alive = pcall(S.Unit.alive, u)
    if not (ok_a and alive) then return false end
    if type(S.Unit.num_scene_graph_items) == 'function' then
        local ok_n, n = pcall(S.Unit.num_scene_graph_items, u)
        if not (ok_n and type(n) == 'number' and n >= (need or 1)) then return false end
    end
    return true
end

local function is_ship_world()
    if S.Application and type(S.Application.worlds) == 'function' then
        local ok, ws = pcall(S.Application.worlds)
        if ok and type(ws) == 'table' and #ws >= 9 then return true end
    end
    return false
end

local function apply_theater_cam()
    if not (theater.active and theater.w and theater.cam_u) then return end
    if not has_nodes(theater.cam_u, theater.cam_node) then return end
    local cp = cos(theater.pitch)
    local fx = sin(theater.yaw) * cp
    local fy = cos(theater.yaw) * cp
    local fz = sin(theater.pitch)
    pcall(S.Unit.set_local_position, theater.cam_u, theater.cam_node, S.Vector3(theater.px, theater.py, theater.pz))
    if S.Quaternion and type(S.Quaternion.look) == 'function' then
        local ok_l, q = pcall(S.Quaternion.look, S.Vector3(fx, fy, fz), S.Vector3(0, 0, 1))
        if ok_l and q then
            pcall(S.Unit.set_local_rotation, theater.cam_u, theater.cam_node, q)
        end
    end
    pcall(S.World.update_unit, theater.w, theater.cam_u)
end

local function destroy_puppet(w, p)
    local world_api, unit_api = S.World, S.Unit
    if not (w and world_api and unit_api and type(world_api.destroy_unit) == 'function') then return end
    local h = p.handle
    if h then
        local ok_a, alive = pcall(unit_api.alive, h)
        if ok_a and alive then pcall(world_api.destroy_unit, w, h) end
    end
    if p.attachments then
        local has_unlink = (type(world_api.unlink_unit) == 'function')
        for j = 1, #p.attachments do
            local att = p.attachments[j]
            local ah = att.handle
            if ah then
                local ok_aa, aalive = pcall(unit_api.alive, ah)
                if ok_aa and aalive then
                    if att.linked and has_unlink then
                        pcall(world_api.unlink_unit, w, ah)
                    end
                    pcall(world_api.destroy_unit, w, ah)
                end
            end
        end
    end
end

local function cleanup_replay(w, reason)
    if play.stream and play.stream.f then
        pcall(play.stream.f.close, play.stream.f)
    end
    local world_api, unit_api = S.World, S.Unit
    if w and world_api and unit_api and type(world_api.destroy_unit) == 'function' then
        for i = 1, #play.puppets do
            destroy_puppet(w, play.puppets[i])
        end
        for i = 1, #play.static_handles do
            local h = play.static_handles[i]
            if h then
                local ok_a, alive = pcall(unit_api.alive, h)
                if ok_a and alive then pcall(world_api.destroy_unit, w, h) end
            end
        end
        for i = 1, #play.terrain_handles do
            local h = play.terrain_handles[i]
            if h then
                local ok_a, alive = pcall(unit_api.alive, h)
                if ok_a and alive then pcall(world_api.destroy_unit, w, h) end
            end
        end
    end
    if play.active or #play.terrain_handles > 0 or #play.static_handles > 0 then
        plog(fmt('Cleaned up replay (%s, puppets=%d, statics=%d, terrain=%d)',
            tostring(reason or 'user'), #play.puppets, #play.static_handles, #play.terrain_handles))
    end
    play.active = false
    play.paused = false
    play.t = 0
    play.max_t = 0
    play.puppets = {}
    play.puppets_by_id = {}
    play.stream = nil
    play.skip_cache = {}
    play.logged_hashes = {}
    play.unit_aliases = {}
    play.static_handles = {}
    play.terrain_handles = {}
    play.skipped_hashes = 0
    play.total_units = 0
    play.teleport_tested = false
    play.dp_err_logged = {}
    play.step_err_logged = false
    play.puppet_err_logged = {}
    play.tp_err_logged = {}
    play.diag_logged = {}
    play.diver_all_bones = nil
    theater.follow_slot = nil
    theater.follow_uid = nil
end

local function find_gameplay_camera(w)
    local world_api, unit_api = S.World, S.Unit
    if not (w and world_api and unit_api) then return nil, nil end
    local ok_u, units = pcall(world_api.units, w)
    if not (ok_u and type(units) == 'table') then return nil, nil end
    local fallback_u, fallback_c = nil, nil
    for i = 1, #units do
        local u = units[i]
        if has_nodes(u, 1) then
            local ok_nc, nc = pcall(unit_api.num_cameras, u)
            if ok_nc and type(nc) == 'number' and nc > 0 then
                local ok_c, cam = pcall(unit_api.camera, u, 1)
                if ok_c and cam then
                    local ok_dn, dn = pcall(unit_api.debug_name, u)
                    if type(dn) == 'string' and lower(dn):find(GAMEPLAY_CAM_HASH, 1, true) then
                        return u, cam
                    elseif not fallback_u then
                        fallback_u, fallback_c = u, cam
                    end
                end
            end
        end
    end
    return fallback_u, fallback_c
end

local function find_live_anchor(w)
    local world_api, unit_api, id64_api = S.World, S.Unit, S.IdString64
    local v3_api, cam_api, q_api = S.Vector3, S.Camera, S.Quaternion

    local cx, cy, cz, fx, fy = nil, nil, nil, 0, 1
    local _, cam = find_gameplay_camera(w)
    if cam then
        local ok_cp, cp = pcall(cam_api.world_position, cam)
        if ok_cp and cp then cx, cy, cz = v3_api.to_elements(cp) end
        local ok_cr, cr = pcall(cam_api.world_rotation, cam)
        if ok_cr and cr then
            local ok_cf, cf = pcall(q_api.forward, cr)
            if ok_cf and cf then
                local tx, ty = v3_api.to_elements(cf)
                if type(tx) == 'number' and type(ty) == 'number' then
                    local fl = (tx * tx + ty * ty) ^ 0.5
                    if fl > 0.01 then fx, fy = tx / fl, ty / fl end
                end
            end
        end
    end

    local ok_h, h64 = pcall(id64_api.from_hex, DIVER_HASH)
    if ok_h and h64 then
        local ok_d, divers = pcall(world_api.units_by_resource, w, h64)
        if ok_d and type(divers) == 'table' and #divers > 0 then
            local best_u, best_d2 = nil, 1e12
            for i = 1, #divers do
                local du = divers[i]
                local ok_a, alive = pcall(unit_api.alive, du)
                if ok_a and alive then
                    local ok_p, vp = pcall(unit_api.world_position, du, 1)
                    if ok_p and vp then
                        local dx, dy, dz = v3_api.to_elements(vp)
                        if type(dx) == 'number' then
                            if cx then
                                local d2 = (dx - cx)^2 + (dy - cy)^2 + (dz - cz)^2
                                if d2 < best_d2 then best_d2 = d2; best_u = du end
                            elseif not best_u then
                                best_u = du
                            end
                        end
                    end
                end
            end
            if best_u then
                local ok_p, vp = pcall(unit_api.world_position, best_u, 1)
                if ok_p and vp then
                    local dx, dy, dz = v3_api.to_elements(vp)
                    if type(dx) == 'number' then
                        return dx + fx * 6.0, dy + fy * 6.0, dz
                    end
                end
            end
        end
    end

    if cx then return cx + fx * 6.0, cy + fy * 6.0, cz end
    return 0, 0, 0
end

local function safe_spawn_unit(w, hash_hex, x, y, z, qx, qy, qz, qw, skip_cache, log_tag, logged_hashes)
    if skip_cache[hash_hex] then return nil end
    if GIZMO_HASHES[hash_hex] then
        skip_cache[hash_hex] = true
        return nil
    end
    local app, world_api, unit_api = S.Application, S.World, S.Unit
    local id64_api, v3_api, q_api = S.IdString64, S.Vector3, S.Quaternion

    local ok_h, h64 = pcall(id64_api.from_hex, hash_hex)
    if not (ok_h and h64) then
        skip_cache[hash_hex] = true
        return nil
    end

    if app and type(app.can_get) == 'function' then
        local ok_cg, can_get = pcall(app.can_get, 'unit', h64)
        if ok_cg and not can_get then
            skip_cache[hash_hex] = true
            plog('Skipped unmounted hash (can_get=false): ' .. hash_hex)
            return nil
        end
    end

    local rot = q_api.from_elements(qx or 0, qy or 0, qz or 0, qw or 1)
    local first_log = false
    if logged_hashes and not logged_hashes[hash_hex] then
        logged_hashes[hash_hex] = true
        first_log = true
        plog('Spawn ' .. tostring(log_tag or 'unit') .. ': ' .. hash_hex)
    end
    local ok_sp, h = pcall(world_api.spawn_unit, w, h64, v3_api(x, y, z), rot)
    if not (ok_sp and h) then
        skip_cache[hash_hex] = true
        return nil
    end

    local ok_dn, dn = pcall(unit_api.debug_name, h)
    if type(dn) == 'string' and dn:find(MISSING_UNIT_HASH, 1, true) then
        pcall(world_api.destroy_unit, w, h)
        skip_cache[hash_hex] = true
        plog('Skipped placeholder hash: ' .. hash_hex)
        return nil
    end

    if type(unit_api.disable_physics) == 'function' then
        local ok_dp, err_dp = pcall(unit_api.disable_physics, h)
        if not ok_dp and not play.dp_err_logged[hash_hex] then
            play.dp_err_logged[hash_hex] = true
            plog('WARN disable_physics(' .. hash_hex .. '): ' .. tostring(err_dp))
        end
    end
    if type(unit_api.has_animation_state_machine) == 'function' then
        local ok_asm, has_asm = pcall(unit_api.has_animation_state_machine, h)
        if ok_asm and has_asm and type(unit_api.disable_animation_state_machine) == 'function' then
            pcall(unit_api.disable_animation_state_machine, h)
        end
    end
    if first_log and log_tag == 'puppet' then
        plog('Spawned puppet OK: ' .. hash_hex)
    end
    return h
end

local function stop_theater(w, skip_world)
    local ww = w or theater.w
    if play.active and play.anchor_mode == 'theater' then
        cleanup_replay(skip_world and nil or ww, 'theater_off')
    end
    if not skip_world and theater.active and ww and S.Unit then
        for i = 1, #theater.hidden do
            local item = theater.hidden[i]
            local ok_a, alive = pcall(S.Unit.alive, item.u)
            if ok_a and alive and item.meshes then
                for j = 1, #item.meshes do
                    pcall(S.Unit.set_mesh_visibility, item.u, item.meshes[j], true)
                end
            end
        end
        if theater.scatter_was ~= nil and S.ScatterSystem and S.World and type(S.World.scatter_system) == 'function' then
            local ok_ss, ss = pcall(S.World.scatter_system, ww)
            if ok_ss and ss then pcall(S.ScatterSystem.set_enabled, ss, theater.scatter_was) end
        end
        if S.World and type(S.World.set_particles_visible) == 'function' then
            pcall(S.World.set_particles_visible, ww, true)
            for i = 1, #theater.worlds do
                pcall(S.World.set_particles_visible, theater.worlds[i], true)
            end
        end
        if theater.cam_u and has_nodes(theater.cam_u, theater.cam_node) then
            pcall(S.Unit.set_local_position, theater.cam_u, theater.cam_node,
                S.Vector3(theater.orig_x, theater.orig_y, theater.orig_z))
            if S.Quaternion and type(S.Quaternion.from_elements) == 'function' then
                pcall(S.Unit.set_local_rotation, theater.cam_u, theater.cam_node,
                    S.Quaternion.from_elements(theater.orig_qx, theater.orig_qy, theater.orig_qz, theater.orig_qw))
            end
            pcall(S.World.update_unit, ww, theater.cam_u)
        end
    end
    theater.active = false
    theater.auto = false
    theater.w = nil
    theater.worlds = {}
    theater.hidden = {}
    theater.scatter_was = nil
    theater.cam_u = nil
    theater.follow_slot = nil
    theater.follow_uid = nil
end

local function start_theater(w)
    if not (w and S.World and S.Unit and S.Camera) then return false end
    if theater.active then return true end
    local cam_u, cam = find_gameplay_camera(w)
    local cam_node = 1
    if cam and type(S.Camera.node) == 'function' then
        local ok_n, cn = pcall(S.Camera.node, cam)
        if ok_n and type(cn) == 'number' and cn >= 1 then cam_node = cn end
    end
    if not cam_u then return false end

    local tnode = 1
    local ox, oy, oz = nil, nil, nil
    local ok_lp, lp = pcall(S.Unit.local_position, cam_u, tnode)
    if ok_lp and lp then ox, oy, oz = S.Vector3.to_elements(lp) end
    if type(ox) ~= 'number' then
        tnode = cam_node
        ok_lp, lp = pcall(S.Unit.local_position, cam_u, tnode)
        if ok_lp and lp then ox, oy, oz = S.Vector3.to_elements(lp) end
    end
    ox, oy, oz = ox or 0, oy or 0, oz or 22

    local oqx, oqy, oqz, oqw = 0, 0, 0, 1
    local ok_lr, lr = pcall(S.Unit.local_rotation, cam_u, tnode)
    if ok_lr and lr and S.Quaternion and type(S.Quaternion.to_elements) == 'function' then
        local ok_q, a, b, c, d = pcall(S.Quaternion.to_elements, lr)
        if ok_q and type(a) == 'number' then oqx, oqy, oqz, oqw = a, b, c, d end
    end

    if S.ScatterSystem and type(S.World.scatter_system) == 'function' then
        local ok_ss, ss = pcall(S.World.scatter_system, w)
        if ok_ss and ss then
            local ok_e, was = pcall(S.ScatterSystem.enabled, ss)
            if ok_e and type(was) == 'boolean' then theater.scatter_was = was end
            pcall(S.ScatterSystem.set_enabled, ss, false)
        end
    end
    pcall(S.World.set_particles_visible, w, false)

    local skip_set = { [cam_u] = true }
    for i = 1, #play.puppets do
        local p = play.puppets[i]
        if p.handle then skip_set[p.handle] = true end
        if p.attachments then
            for j = 1, #p.attachments do
                if p.attachments[j].handle then skip_set[p.attachments[j].handle] = true end
            end
        end
    end
    for i = 1, #play.static_handles do
        if play.static_handles[i] then skip_set[play.static_handles[i]] = true end
    end
    for i = 1, #play.terrain_handles do
        if play.terrain_handles[i] then skip_set[play.terrain_handles[i]] = true end
    end

    local hidden = {}
    local function hide_world_units(ww)
        local ok_wu, wunits = pcall(S.World.units, ww)
        if not (ok_wu and type(wunits) == 'table') then return end
        for i = 1, #wunits do
            local u = wunits[i]
            if not skip_set[u] and has_nodes(u, 1) then
                local ok_nm, nm = pcall(S.Unit.num_meshes, u)
                if ok_nm and type(nm) == 'number' and nm > 0 then
                    local is_sky = false
                    local ok_bx, _, hext = pcall(S.Unit.box, u)
                    if ok_bx and hext then
                        local hx, hy, hz = S.Vector3.to_elements(hext)
                        if type(hx) == 'number' and max(hx, hy, hz) >= 4000 then is_sky = true end
                    end
                    if not is_sky then
                        -- Use per-mesh visibility only so unit-level hidden Ship modules stay hidden on restore.
                        local vis = {}
                        for mi = 1, nm do
                            local ok_m, m = pcall(S.Unit.mesh, u, mi)
                            if ok_m and m then
                                local ok_v, v = pcall(S.Mesh.visibility, m)
                                if ok_v and v == true then vis[#vis + 1] = mi end
                            end
                        end
                        if #vis > 0 then
                            local hid_m = {}
                            for j = 1, #vis do
                                if pcall(S.Unit.set_mesh_visibility, u, vis[j], false) then
                                    hid_m[#hid_m + 1] = vis[j]
                                end
                            end
                            if #hid_m > 0 then
                                hidden[#hidden + 1] = { u = u, meshes = hid_m }
                            end
                        end
                    end
                end
            end
        end
    end

    hide_world_units(w)
    local all_worlds = {}
    if S.Application and type(S.Application.worlds) == 'function' then
        local ok_aw, ws = pcall(S.Application.worlds)
        if ok_aw and type(ws) == 'table' then
            for wi = 1, #ws do
                all_worlds[#all_worlds + 1] = ws[wi]
                pcall(S.World.set_particles_visible, ws[wi], false)
                if ws[wi] ~= w then hide_world_units(ws[wi]) end
            end
        end
    end

    theater.active = true
    theater.w = w
    theater.worlds = all_worlds
    theater.hidden = hidden
    theater.cam_u = cam_u
    theater.cam_node = tnode
    theater.orig_x, theater.orig_y, theater.orig_z = ox, oy, oz
    theater.orig_qx, theater.orig_qy, theater.orig_qz, theater.orig_qw = oqx, oqy, oqz, oqw
    theater.stage_x, theater.stage_y, theater.stage_z = ox, oy, oz + 500.0
    theater.px, theater.py, theater.pz = ox, oy - 18.0, oz + 506.0
    theater.yaw = 0.0
    theater.pitch = -0.18
    apply_theater_cam()
    return true
end

local function load_replay_terrain_meta()
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return nil end
    local ok, f = pcall(io_.open, DUMP_DIR .. 'replay_terrain_meta.txt', 'r')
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
    local ok, f = pcall(io_.open, DUMP_DIR .. 'replay_unit_aliases.txt', 'r')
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

local function spawn_puppet_for_unit(w, u, rx, ry, rz, qx, qy, qz, qw)
    local spawn_hash = play.unit_aliases[u.hash] or u.hash
    local h = safe_spawn_unit(w, spawn_hash, rx, ry, rz, qx, qy, qz, qw,
        play.skip_cache, 'puppet', play.logged_hashes)
    if not h then return nil, 0 end

    local unit_api = S.Unit
    local node_ids = {}
    local chest_node, cape_node, cape3_node = nil, nil, nil
    local n_bones = u.rig and #u.rig.names or 0
    local n_pos = u.rig and u.rig.n_pos or 0
    for j = 1, n_bones do
        local bn = u.rig.names[j]
        local ok_hn, has_n = pcall(unit_api.has_node, h, bn)
        if ok_hn and has_n then
            local ok_ni, ni = pcall(unit_api.node, h, bn)
            if ok_ni and type(ni) == 'number' and ni > 1 then
                node_ids[j] = ni
                if bn == 'chest' then chest_node = ni
                elseif bn == 'cape1' then cape_node = ni
                elseif bn == 'cape3' then cape3_node = ni
                end
            else
                node_ids[j] = false
            end
        else
            node_ids[j] = false
        end
    end

    if u.hash == DIVER_HASH and not play.diver_all_bones then
        if type(unit_api.has_animation_state_machine) == 'function' and type(unit_api.bones) == 'function' then
            local ok_sm, has_sm = pcall(unit_api.has_animation_state_machine, h)
            if ok_sm and has_sm then
                local ok_b, all_b = pcall(unit_api.bones, h)
                if ok_b and type(all_b) == 'table' then
                    play.diver_all_bones = all_b
                    plog(fmt('DIVER_BONES_ALL (%d): %s', #all_b, concat(all_b, ',')))
                end
            end
        end
    end

    local att_list = {}
    local att_spawned = 0
    if u.attachments and #u.attachments > 0 then
        for ai = 1, #u.attachments do
            local ahash = play.unit_aliases[u.attachments[ai]] or u.attachments[ai]
            local ah = safe_spawn_unit(w, ahash, rx, ry, rz, qx, qy, qz, qw,
                play.skip_cache, 'attach', play.logged_hashes)
            if ah then
                local a_nodes = {}
                local matched = 0
                local has_hips, has_spine1, has_chest, has_head, has_cape = false, false, false, false, false
                local spine1_j, chest_j, head_j = nil, nil, nil
                local att_chest_node, att_cape_node, att_cape2_node, att_cape3_node = nil, nil, nil, nil
                for j = 1, n_bones do
                    local bn = u.rig.names[j]
                    local ok_hn, has_n = pcall(unit_api.has_node, ah, bn)
                    if ok_hn and has_n then
                        local ok_ni, ni = pcall(unit_api.node, ah, bn)
                        if ok_ni and type(ni) == 'number' and ni > 1 then
                            a_nodes[j] = ni
                            matched = matched + 1
                            if bn == 'hips' then has_hips = true
                            elseif bn == 'spine1' then
                                has_spine1 = true
                                if node_ids[j] and not spine1_j then spine1_j = j end
                            elseif bn == 'chest' then
                                has_chest = true
                                att_chest_node = ni
                                if node_ids[j] and not chest_j then chest_j = j end
                            elseif bn == 'head' then
                                has_head = true
                                if node_ids[j] and not head_j then head_j = j end
                            elseif bn == 'cape1' then has_cape = true; att_cape_node = ni
                            elseif bn == 'cape2' then att_cape2_node = ni
                            elseif bn == 'cape3' then att_cape3_node = ni
                            end
                        else
                            a_nodes[j] = false
                        end
                    else
                        a_nodes[j] = false
                    end
                end
                if not play.diag_logged['att_' .. ahash] then
                    play.diag_logged['att_' .. ahash] = true
                    plog(fmt('Attach bones %s: matched=%d/%d hips=%s spine1=%s chest=%s head=%s cape=%s',
                        ahash, matched, n_bones, tostring(has_hips), tostring(has_spine1),
                        tostring(has_chest), tostring(has_head), tostring(has_cape)))
                end
                local top_j, top_ani, top_hni, top_pni = nil, nil, nil, nil
                if not has_hips then
                    local cj = spine1_j or chest_j or head_j
                    if cj and type(unit_api.scene_graph_parent) == 'function' then
                        local ok_sp, sp = pcall(unit_api.scene_graph_parent, ah, a_nodes[cj])
                        if ok_sp and type(sp) == 'number' and sp >= 1 then
                            top_j = cj
                            top_ani = a_nodes[cj]
                            top_hni = node_ids[cj]
                            top_pni = sp
                        end
                    end
                end
                local want_extra = (has_cape and not play.diag_logged['extra_' .. ahash])
                    or (not has_hips and not play.diag_logged['extra_nohips'])
                if want_extra then
                    if has_cape then play.diag_logged['extra_' .. ahash] = true end
                    if not has_hips then play.diag_logged['extra_nohips'] = true end
                    if play.diver_all_bones then
                        local in_rig = {}
                        for j = 1, n_bones do in_rig[u.rig.names[j]] = true end
                        local extra = {}
                        for bi = 1, #play.diver_all_bones do
                            local bn = tostring(play.diver_all_bones[bi])
                            if not in_rig[bn] then
                                local ok_ehn, ehas = pcall(unit_api.has_node, ah, bn)
                                if ok_ehn and ehas then extra[#extra + 1] = bn end
                            end
                        end
                        plog(fmt('ATT_EXTRA_BONES %s (extra=%d): %s', ahash, #extra, concat(extra, ',')))
                    end
                    if type(unit_api.scene_graph_parent) == 'function' then
                        local check_bns = { 'hips', 'spine1', 'chest', 'cape1', 'cape2' }
                        local pparts = {}
                        for bi = 1, #check_bns do
                            local bn = check_bns[bi]
                            local ok_ah, ahas = pcall(unit_api.has_node, ah, bn)
                            if ok_ah and ahas then
                                local ok_an, ani = pcall(unit_api.node, ah, bn)
                                local ani_n = (ok_an and type(ani) == 'number') and ani or -1
                                local ap = -1
                                if ani_n >= 1 then
                                    local ok_ap, ap_v = pcall(unit_api.scene_graph_parent, ah, ani_n)
                                    if ok_ap and type(ap_v) == 'number' then ap = ap_v end
                                end
                                local hni_n, hp = -1, -1
                                local ok_hh, hhas = pcall(unit_api.has_node, h, bn)
                                if ok_hh and hhas then
                                    local ok_hn, hni_v = pcall(unit_api.node, h, bn)
                                    if ok_hn and type(hni_v) == 'number' then
                                        hni_n = hni_v
                                        local ok_hp, hp_v = pcall(unit_api.scene_graph_parent, h, hni_v)
                                        if ok_hp and type(hp_v) == 'number' then hp = hp_v end
                                    end
                                end
                                pparts[#pparts + 1] = fmt('%s=%d(p=%d)/%d(p=%d)', bn, hni_n, hp, ani_n, ap)
                            end
                        end
                        plog(fmt('ATT_PARENTS %s: %s', ahash, concat(pparts, ' ')))
                    end
                end
                if has_cape and not play.diag_logged['cape_meshes_' .. ahash] then
                    play.diag_logged['cape_meshes_' .. ahash] = true
                    local nsg, nm = -1, -1
                    if type(unit_api.num_scene_graph_items) == 'function' then
                        local ok_s, sv = pcall(unit_api.num_scene_graph_items, ah)
                        if ok_s and type(sv) == 'number' then nsg = sv end
                    end
                    if type(unit_api.num_meshes) == 'function' then
                        local ok_n, nv = pcall(unit_api.num_meshes, ah)
                        if ok_n and type(nv) == 'number' then nm = nv end
                    end
                    local mparts = {}
                    if nm > 0 and S.Mesh and type(unit_api.mesh) == 'function' then
                        for mi = 1, nm do
                            local ok_m, m = pcall(unit_api.mesh, ah, mi)
                            if ok_m and m then
                                local mn, mp, mv = -1, -1, '?'
                                if type(S.Mesh.node) == 'function' then
                                    local ok_mn, v = pcall(S.Mesh.node, m)
                                    if ok_mn then mn = v end
                                end
                                if type(mn) == 'number' and type(unit_api.scene_graph_parent) == 'function' then
                                    local ok_mp, v = pcall(unit_api.scene_graph_parent, ah, mn)
                                    if ok_mp and type(v) == 'number' then mp = v end
                                end
                                if type(S.Mesh.visibility) == 'function' then
                                    local ok_mv, v = pcall(S.Mesh.visibility, m)
                                    if ok_mv then mv = tostring(v) end
                                end
                                mparts[#mparts + 1] = fmt('m%d=node%s(p=%d,vis=%s)', mi, tostring(mn), mp, mv)
                            end
                        end
                    end
                    plog(fmt('CAPE_MESHES %s sgi=%d nm=%d: %s', ahash, nsg, nm, concat(mparts, ' ')))
                end
                local linked = false
                if S.World and type(S.World.link_unit) == 'function' then
                    local ok_lnk = pcall(S.World.link_unit, w, ah, 1, h, 1)
                    if ok_lnk then
                        linked = true
                        pcall(unit_api.set_local_position, ah, 1, S.Vector3(0, 0, 0))
                        pcall(unit_api.set_local_rotation, ah, 1, S.Quaternion.from_elements(0, 0, 0, 1))
                    end
                end
                local cape_cloth_node, cape_cloth_pni = nil, nil
                local cloth_uses_chest = false
                local cloth_rx, cloth_ry, cloth_rz = 0, 0, 0
                local cloth_qx, cloth_qy, cloth_qz, cloth_qw = 0, 0, 0, 1
                if has_cape and S.Mesh and type(unit_api.num_meshes) == 'function'
                    and type(unit_api.mesh) == 'function'
                    and type(S.Mesh.node) == 'function'
                    and type(unit_api.scene_graph_parent) == 'function' then
                    local ok_nm, nm = pcall(unit_api.num_meshes, ah)
                    if ok_nm and type(nm) == 'number' and nm > 0 then
                        for mi = 1, nm do
                            local ok_m, m = pcall(unit_api.mesh, ah, mi)
                            if ok_m and m then
                                local ok_mn, mn = pcall(S.Mesh.node, m)
                                if ok_mn and type(mn) == 'number' then
                                    local ok_mp, mp = pcall(unit_api.scene_graph_parent, ah, mn)
                                    if ok_mp and type(mp) == 'number' and mp > 1
                                        and mp ~= att_cape_node and mp ~= att_cape2_node then
                                        cape_cloth_node = mp
                                        break
                                    end
                                end
                            end
                        end
                    end
                    if cape_cloth_node then
                        local ok_cp, cpi = pcall(unit_api.scene_graph_parent, ah, cape_cloth_node)
                        cape_cloth_pni = (ok_cp and type(cpi) == 'number' and cpi >= 1) and cpi or 1
                        if S.World and type(S.World.update_unit) == 'function' then
                            pcall(S.World.update_unit, w, ah)
                        end
                        local ref_ani = att_cape_node or att_chest_node
                        cloth_uses_chest = (att_cape_node == nil)
                        local m4_api = S.Matrix4x4
                        if ref_ani and m4_api and type(m4_api.inverse) == 'function' and type(m4_api.transform) == 'function' then
                            local ok_rp, rpose = pcall(unit_api.world_pose, ah, ref_ani)
                            local ok_cp2, cwp = pcall(unit_api.world_position, ah, cape_cloth_node)
                            local ok_rr, rrot = pcall(unit_api.world_rotation, ah, ref_ani)
                            local ok_cr, crot = pcall(unit_api.world_rotation, ah, cape_cloth_node)
                            if ok_rp and rpose and ok_cp2 and cwp and ok_rr and rrot and ok_cr and crot then
                                local ok_inv, rinv = pcall(m4_api.inverse, rpose)
                                if ok_inv and rinv then
                                    local ok_rel, rel_p = pcall(m4_api.transform, rinv, cwp)
                                    if ok_rel and rel_p then
                                        local tx, ty, tz = S.Vector3.to_elements(rel_p)
                                        if type(tx) == 'number' then
                                            cloth_rx, cloth_ry, cloth_rz = tx, ty, tz
                                        end
                                    end
                                end
                                local rqx, rqy, rqz, rqw = S.Quaternion.to_elements(rrot)
                                local cqx, cqy, cqz, cqw = S.Quaternion.to_elements(crot)
                                if type(rqx) == 'number' and type(cqx) == 'number' then
                                    local ix, iy, iz, iw = -rqx, -rqy, -rqz, rqw
                                    cloth_qx = iw * cqx + ix * cqw + iy * cqz - iz * cqy
                                    cloth_qy = iw * cqy - ix * cqz + iy * cqw + iz * cqx
                                    cloth_qz = iw * cqz + ix * cqy - iy * cqx + iz * cqw
                                    cloth_qw = iw * cqw - ix * cqx - iy * cqy - iz * cqz
                                end
                                if not play.diag_logged['cape_cloth_' .. ahash] then
                                    play.diag_logged['cape_cloth_' .. ahash] = true
                                    plog(fmt('CAPE_CLOTH_BIND %s node=%d p=%d ref=%d rpos=(%.3f,%.3f,%.3f) rq=(%.3f,%.3f,%.3f,%.3f)',
                                        ahash, cape_cloth_node, cape_cloth_pni, ref_ani,
                                        cloth_rx, cloth_ry, cloth_rz,
                                        cloth_qx, cloth_qy, cloth_qz, cloth_qw))
                                end
                            end
                        end
                    end
                end
                att_list[#att_list + 1] = {
                    handle = ah, hash = ahash, node_ids = a_nodes,
                    top_j = top_j, top_ani = top_ani, top_hni = top_hni, top_pni = top_pni,
                    has_cape = has_cape, cape_node = att_cape_node, cape3_node = att_cape3_node,
                    linked = linked,
                    cape_cloth_node = cape_cloth_node, cape_cloth_pni = cape_cloth_pni,
                    cloth_uses_chest = cloth_uses_chest,
                    cloth_rx = cloth_rx, cloth_ry = cloth_ry, cloth_rz = cloth_rz,
                    cloth_qx = cloth_qx, cloth_qy = cloth_qy, cloth_qz = cloth_qz, cloth_qw = cloth_qw,
                }
                att_spawned = att_spawned + 1
            end
        end
    end

    return {
        handle = h, u = u, node_ids = node_ids, attachments = att_list,
        chest_node = chest_node, cape_node = cape_node, cape3_node = cape3_node,
        n_pos = n_pos, n_bones = n_bones, visible = true, phys_tick1 = false,
        drifting = false, base_box_off = nil,
        last_tx = nil, last_ty = nil, last_tz = nil,
        last_qx = 0, last_qy = 0, last_qz = 0, last_qw = 1,
        diag_count = 0, next_diag_t = 0, child_scanned = false, chk_stage = 0,
    }, att_spawned
end

local function start_replay(w, now, anchor_mode)
    cleanup_replay(w, 'restart')

    local path, label_or_err = find_latest_replay()
    if not path then
        play.notice = upper(tostring(label_or_err))
        play.notice_until = now + 5.0
        return
    end

    plog('Loading replay: ' .. path .. ' (mode=' .. anchor_mode .. ')', true)
    local idx_path = path:gsub('%.hd2r$', '.hd2i')
    local data, perr
    if idx_path ~= path and type(io_) == 'table' and type(io_.open) == 'function' then
        local ok_i, idxf = pcall(io_.open, idx_path, 'r')
        if ok_i and idxf then
            pcall(idxf.close, idxf)
            plog('Using stream index: ' .. idx_path)
            data, perr = load_replay_index(idx_path, path)
        end
    end
    if not data and not perr then
        data, perr = load_replay_file(path)
    end
    if not data or #data.units == 0 then
        plog('Parse error or 0 units: ' .. tostring(perr))
        play.notice = (type(perr) == 'string' and #perr > 0)
            and sub(upper(perr), 1, 52) or 'REPLAY EMPTY OR PARSE ERR'
        play.notice_until = now + 5.0
        return
    end

    local ox, oy, oz = 0, 0, 0
    local ax_rec, ay_rec, az_rec = 0, 0, 0
    local has_anchor = false
    local strm, snap1 = nil, nil
    if data.streaming then
        strm = {
            f = data.stream_f,
            tick_t = data.tick_t, tick_off = data.tick_off, tick_len = data.tick_len,
            units_by_id = data.units_by_id,
            k0 = nil, k1 = nil, snap0 = nil, snap1 = nil, seek_warned = false,
        }
        snap1 = read_stream_tick(strm, 1)
        strm.k0 = 1
        strm.snap0 = snap1
        local anc = data.anchor_pos
        if anc then
            ax_rec, ay_rec, az_rec = anc.x, anc.y, anc.z
            has_anchor = true
        elseif snap1 then
            local af = (data.local_uid and snap1.by_id[data.local_uid])
                or (snap1.ids[1] and snap1.by_id[snap1.ids[1]]) or nil
            if af then
                ax_rec, ay_rec, az_rec = af.rx, af.ry, af.rz
                has_anchor = true
            end
        end
        plog(fmt('Indexed %d units, %d statics, %d ticks (max_t=%.2fs)',
            #data.units, #data.statics, #data.tick_t, data.max_t))
    else
        plog(fmt('Parsed %d units, %d statics (max_t=%.2fs)', #data.units, #data.statics, data.max_t))
        local anchor_u = nil
        for i = 1, #data.units do
            if data.units[i].id == data.local_uid and #data.units[i].frames > 0 then
                anchor_u = data.units[i]
                break
            end
        end
        if not anchor_u then
            for i = 1, #data.units do
                if #data.units[i].frames > 0 then anchor_u = data.units[i]; break end
            end
        end
        if anchor_u then
            ax_rec, ay_rec, az_rec = anchor_u.rx[1], anchor_u.ry[1], anchor_u.rz[1]
            has_anchor = true
        end
    end

    if (anchor_mode == 'anchor' or anchor_mode == 'theater') and has_anchor then
        local tx, ty, tz
        if anchor_mode == 'theater' and theater.active then
            tx, ty, tz = theater.stage_x, theater.stage_y, theater.stage_z
        else
            tx, ty, tz = find_live_anchor(w)
        end
        ox = tx - ax_rec
        oy = ty - ay_rec
        oz = tz - az_rec
    end

    local unit_aliases, n_aliases = load_unit_aliases()
    if n_aliases > 0 then
        plog(fmt('Loaded %d HKIK replay unit aliases', n_aliases))
    end
    play.unit_aliases = unit_aliases
    play.skip_cache = {}
    play.logged_hashes = {}

    local terrain_handles = {}
    local tmeta = load_replay_terrain_meta()
    if tmeta then
        local in_x = (ax_rec >= tmeta.ox and ax_rec <= tmeta.ox + (tmeta.nx - 1) * tmeta.step)
        local in_y = (ay_rec >= tmeta.oy and ay_rec <= tmeta.oy + (tmeta.ny - 1) * tmeta.step)
        local tx_p, ty_p, tz_p
        if in_x and in_y then
            tx_p, ty_p, tz_p = tmeta.ref_x + ox, tmeta.ref_y + oy, tmeta.ref_z + oz
        else
            tx_p, ty_p, tz_p = ax_rec + ox, ay_rec + oy, az_rec + oz - 0.1
            plog('Terrain recentered (different planet capture)')
        end
        for i = 1, #tmeta.tiles do
            local tile = tmeta.tiles[i]
            local th = safe_spawn_unit(w, tile.hash, tx_p + tile.lx, ty_p + tile.ly, tz_p + tile.lz,
                0, 0, 0, 1, play.skip_cache, 'terrain', play.logged_hashes)
            if th then
                terrain_handles[#terrain_handles + 1] = th
            end
        end
        plog(fmt('Spawned %d/%d terrain tiles at (%.2f,%.2f,%.2f) anchor=(%.2f,%.2f,%.2f)',
            #terrain_handles, #tmeta.tiles, tx_p, ty_p, tz_p, ax_rec, ay_rec, az_rec))
    end
    play.terrain_handles = terrain_handles

    local puppets = {}
    local puppets_by_id = {}
    local skipped_units = 0
    local attach_count = 0
    local unit_api = S.Unit
    local total_candidates = #data.units

    if data.streaming then
        if snap1 then
            local order = {}
            for i = 1, #snap1.ids do
                local uid = snap1.ids[i]
                local u = data.units_by_id[uid]
                local f0 = snap1.by_id[uid]
                if u and f0 then
                    order[#order + 1] = { u = u, f0 = f0, boned = (f0.brot ~= nil) }
                end
            end
            sort(order, function(a, b)
                if a.u.is_diver ~= b.u.is_diver then return a.u.is_diver end
                if a.boned ~= b.boned then return a.boned end
                return a.u.id < b.u.id
            end)
            local lim = min(#order, MAX_PLAYBACK_UNITS)
            for i = 1, lim do
                local it = order[i]
                local u, f0 = it.u, it.f0
                local p, ac = spawn_puppet_for_unit(w, u, f0.rx + ox, f0.ry + oy, f0.rz + oz,
                    f0.qx, f0.qy, f0.qz, f0.qw)
                if p then
                    puppets[#puppets + 1] = p
                    puppets_by_id[u.id] = p
                    attach_count = attach_count + ac
                else
                    skipped_units = skipped_units + 1
                end
            end
        end
        plog(fmt('Initial stream puppets: %d spawned (%d skipped, %d attachments)',
            #puppets, skipped_units, attach_count))
    else
        -- Prioritize all Helldivers first, then units with longest recorded lifetimes
        local candidates = {}
        for i = 1, #data.units do
            if #data.units[i].frames > 0 then candidates[#candidates + 1] = data.units[i] end
        end
        sort(candidates, function(a, b)
            if a.is_diver ~= b.is_diver then return a.is_diver end
            return #a.frames > #b.frames
        end)
        total_candidates = #candidates
        local lim = min(#candidates, MAX_PLAYBACK_UNITS)
        for i = 1, lim do
            local u = candidates[i]
            local p, ac = spawn_puppet_for_unit(w, u, u.rx[1] + ox, u.ry[1] + oy, u.rz[1] + oz,
                u.qx[1], u.qy[1], u.qz[1], u.qw[1])
            if p then
                puppets[#puppets + 1] = p
                puppets_by_id[u.id] = p
                attach_count = attach_count + ac
            else
                skipped_units = skipped_units + 1
            end
        end
        plog(fmt('Puppets done: %d/%d spawned (%d skipped, %d attachments)', #puppets, lim, skipped_units, attach_count))
    end

    local static_handles = {}
    if play.spawn_static and #data.statics > 0 then
        local att_hashes = {}
        for ui = 1, #data.units do
            local atts = data.units[ui].attachments
            if atts then
                for ai = 1, #atts do att_hashes[atts[ai]] = true end
            end
        end
        local ax = ax_rec + ox
        local ay = ay_rec + oy
        local has_bounds = (tmeta ~= nil and (tmeta.nx or 0) > 1 and (tmeta.ny or 0) > 1 and (tmeta.step or 0) > 0)
        local bx0, bx1, by0, by1 = 0, 0, 0, 0
        if has_bounds then
            bx0 = tmeta.ox - 5
            bx1 = tmeta.ox + (tmeta.nx - 1) * tmeta.step + 5
            by0 = tmeta.oy - 5
            by1 = tmeta.oy + (tmeta.ny - 1) * tmeta.step + 5
        end
        local s_list = {}
        local clipped = 0
        for i = 1, #data.statics do
            local sp = data.statics[i]
            if not has_bounds or (sp[2] >= bx0 and sp[2] <= bx1 and sp[3] >= by0 and sp[3] <= by1) then
                s_list[#s_list + 1] = sp
            else
                clipped = clipped + 1
            end
        end
        if anchor_mode == 'anchor' or anchor_mode == 'theater' then
            sort(s_list, function(a, b)
                local da = (a[2] + ox - ax)^2 + (a[3] + oy - ay)^2
                local db = (b[2] + ox - ax)^2 + (b[3] + oy - ay)^2
                return da < db
            end)
        end
        local s_lim = min(#s_list, MAX_STATIC_PROPS)
        local has_set_scale = (type(unit_api.set_local_scale) == 'function')
        for i = 1, s_lim do
            local sp = s_list[i]
            if not att_hashes[sp[1]] then
                local static_hash = unit_aliases[sp[1]] or sp[1]
                local sh = safe_spawn_unit(w, static_hash, sp[2] + ox, sp[3] + oy, sp[4] + oz,
                    sp[5], sp[6], sp[7], sp[8], play.skip_cache, 'static', play.logged_hashes)
                if sh then
                    if has_set_scale and sp[9] and (abs(sp[9] - 1) > 0.005 or abs(sp[10] - 1) > 0.005 or abs(sp[11] - 1) > 0.005) then
                        pcall(unit_api.set_local_scale, sh, 1, S.Vector3(sp[9], sp[10], sp[11]))
                    end
                    static_handles[#static_handles + 1] = sh
                end
            end
        end
        plog(fmt('Spawned %d/%d static props (%d out-of-bounds clipped).', #static_handles, #data.statics, clipped))
    end
    play.static_handles = static_handles

    plog(fmt('Started playback: %d/%d units active (%d skipped), max_t=%.2fs',
        #puppets, total_candidates, skipped_units, data.max_t))

    if not data.streaming and #puppets == 0 then
        cleanup_replay(w, 'none_in_ram')
        play.notice = '0 UNITS IN RAM ON THIS PLANET'
        play.notice_until = now + 5.0
        return
    end

    play.active = true
    play.paused = false
    play.t = 0
    play.max_t = data.max_t > 0 and data.max_t or 1
    play.anchor_mode = anchor_mode
    play.ox, play.oy, play.oz = ox, oy, oz
    play.stream = strm
    play.puppets = puppets
    play.puppets_by_id = puppets_by_id
    play.static_handles = static_handles
    play.terrain_handles = terrain_handles
    play.skipped_hashes = skipped_units
    play.total_units = total_candidates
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

local function safe_slerp(q_api, x0, y0, z0, w0, x1, y1, z1, w1, a)
    x0, y0, z0, w0 = x0 or 0, y0 or 0, z0 or 0, w0 or 1
    x1, y1, z1, w1 = x1 or 0, y1 or 0, z1 or 0, w1 or 1
    -- Keep interpolation on the shortest arc to avoid antipodal slerp singularities.
    if (x0 * x1 + y0 * y1 + z0 * z1 + w0 * w1) < 0 then
        x1, y1, z1, w1 = -x1, -y1, -z1, -w1
    end
    local ok0, q0 = pcall(q_api.from_elements, x0, y0, z0, w0)
    local ok1, q1 = pcall(q_api.from_elements, x1, y1, z1, w1)
    if ok0 and ok1 and q0 and q1 then
        local ok_s, qs = pcall(q_api.slerp, q0, q1, a)
        if ok_s and qs then return qs end
    end
    local nx = x0 + (x1 - x0) * a
    local ny = y0 + (y1 - y0) * a
    local nz = z0 + (z1 - z0) * a
    local nw = w0 + (w1 - w0) * a
    local len2 = nx * nx + ny * ny + nz * nz + nw * nw
    if len2 > 1e-12 then
        local inv = 1.0 / (len2 ^ 0.5)
        local ok_f, qf = pcall(q_api.from_elements, nx * inv, ny * inv, nz * inv, nw * inv)
        if ok_f and qf then return qf end
    end
    if ok0 and q0 then return q0 end
    return q_api.from_elements(0, 0, 0, 1)
end

local function check_puppet_drift(p, h, u, t, unit_api, v3_api, m4_api)
    if not (p.visible and p.last_tx ~= nil) then return end
    local wx, wy, wz
    local ok_wp, wp = pcall(unit_api.world_position, h, 1)
    if ok_wp and wp then
        wx, wy, wz = v3_api.to_elements(wp)
    end
    if type(wx) ~= 'number' then return end

    local bx, by, bz = wx, wy, wz
    local ok_bx, bpose = pcall(unit_api.box, h)
    if ok_bx and bpose and m4_api and type(m4_api.translation) == 'function' then
        local ok_bt, bt = pcall(m4_api.translation, bpose)
        if ok_bt and bt then
            local tx, ty, tz = v3_api.to_elements(bt)
            if type(tx) == 'number' then bx, by, bz = tx, ty, tz end
        end
    end

    local d_root = ((wx - p.last_tx)^2 + (wy - p.last_ty)^2 + (wz - p.last_tz)^2)^0.5
    local d_box = ((bx - p.last_tx)^2 + (by - p.last_ty)^2 + (bz - p.last_tz)^2)^0.5
    if p.base_box_off == nil then
        p.base_box_off = d_box
    end
    local d_box_shift = abs(d_box - p.base_box_off)

    if d_root > 0.12 or d_box_shift > 0.75 then
        p.drifting = true
        if not play.diag_logged['drift_' .. u.hash] then
            play.diag_logged['drift_' .. u.hash] = true
            plog(fmt('DRIFT id=%d hash=%s t=%.2f target=(%.2f,%.2f,%.2f) wpos1=(%.2f,%.2f,%.2f) box=(%.2f,%.2f,%.2f) dr=%.2f db=%.2f',
                u.id, u.hash, t, p.last_tx, p.last_ty, p.last_tz, wx, wy, wz, bx, by, bz, d_root, d_box))
        end
    end
end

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
        st.snap1 = (i1 == i0) and st.snap0 or read_stream_tick(st, i1)
        return st.snap0, st.snap1, a
    end
    if i1 == st.k0 and st.snap0 ~= nil then
        st.k1, st.snap1 = st.k0, st.snap0
        st.k0 = i0
        st.snap0 = (i0 == i1) and st.snap1 or read_stream_tick(st, i0)
        return st.snap0, st.snap1, a
    end
    st.k0 = i0
    st.snap0 = read_stream_tick(st, i0)
    st.k1 = i1
    st.snap1 = (i1 == i0) and st.snap0 or read_stream_tick(st, i1)
    return st.snap0, st.snap1, a
end

local function interpolate_root(q_api, ox, oy, oz, x0, y0, z0, qx0, qy0, qz0, qw0,
    x1, y1, z1, qx1, qy1, qz1, qw1, interp, a)
    local qx, qy, qz, qw = qx0 or 0, qy0 or 0, qz0 or 0, qw0 or 1
    if interp then
        local rx = x0 + (x1 - x0) * a + ox
        local ry = y0 + (y1 - y0) * a + oy
        local rz = z0 + (z1 - z0) * a + oz
        local rrot = safe_slerp(q_api, qx, qy, qz, qw, qx1, qy1, qz1, qw1, a)
        if type(q_api.to_elements) == 'function' then
            local ok_qe, a0, b0, c0, d0 = pcall(q_api.to_elements, rrot)
            if ok_qe and type(a0) == 'number' then
                qx, qy, qz, qw = a0, b0, c0, d0
            end
        end
        return rx, ry, rz, qx, qy, qz, qw, rrot
    end
    return x0 + ox, y0 + oy, z0 + oz, qx, qy, qz, qw, q_api.from_elements(qx, qy, qz, qw)
end

local function align_att_bone(unit_api, q_api, m4_api, h, h_ni, ah, a_ni, a_pni)
    local ok_wp, twp = pcall(unit_api.world_position, h, h_ni)
    local ok_wr, twr = pcall(unit_api.world_rotation, h, h_ni)
    local ok_pm, pwpose = pcall(unit_api.world_pose, ah, a_pni)
    local ok_pr, pwr = pcall(unit_api.world_rotation, ah, a_pni)
    if not (ok_wp and twp and ok_wr and twr and ok_pm and pwpose and ok_pr and pwr) then
        return false
    end
    local ok_inv, pinv = pcall(m4_api.inverse, pwpose)
    if not (ok_inv and pinv) then return false end
    local ok_lp, lpos = pcall(m4_api.transform, pinv, twp)
    if not (ok_lp and lpos) then return false end
    local pqx, pqy, pqz, pqw = q_api.to_elements(pwr)
    local tqx, tqy, tqz, tqw = q_api.to_elements(twr)
    if type(pqx) ~= 'number' or type(tqx) ~= 'number' then return false end
    -- Hamilton q_local = q_parent^-1 * q_target (Stingray right-handed x,y,z,w)
    local ix, iy, iz, iw = -pqx, -pqy, -pqz, pqw
    local lx = iw * tqx + ix * tqw + iy * tqz - iz * tqy
    local ly = iw * tqy - ix * tqz + iy * tqw + iz * tqx
    local lz = iw * tqz + ix * tqy - iy * tqx + iz * tqw
    local lw = iw * tqw - ix * tqx - iy * tqy - iz * tqz
    local lrot = q_api.from_elements(lx, ly, lz, lw)
    pcall(unit_api.set_local_position, ah, a_ni, lpos)
    pcall(unit_api.set_local_rotation, ah, a_ni, lrot)
    return true
end

local function align_cape_cloth(unit_api, v3_api, q_api, m4_api, h, h_ref_ni, ah, cloth_ni, cloth_pni,
    rx, ry, rz, bqx, bqy, bqz, bqw)
    local ok_hp, hpose = pcall(unit_api.world_pose, h, h_ref_ni)
    local ok_hr, hrot = pcall(unit_api.world_rotation, h, h_ref_ni)
    local ok_pm, pwpose = pcall(unit_api.world_pose, ah, cloth_pni)
    local ok_pr, pwr = pcall(unit_api.world_rotation, ah, cloth_pni)
    if not (ok_hp and hpose and ok_hr and hrot and ok_pm and pwpose and ok_pr and pwr) then
        return false
    end
    local ok_twp, twp = pcall(m4_api.transform, hpose, v3_api(rx, ry, rz))
    if not (ok_twp and twp) then return false end
    local ok_inv, pinv = pcall(m4_api.inverse, pwpose)
    if not (ok_inv and pinv) then return false end
    local ok_lp, lpos = pcall(m4_api.transform, pinv, twp)
    if not (ok_lp and lpos) then return false end
    local hqx, hqy, hqz, hqw = q_api.to_elements(hrot)
    local pqx, pqy, pqz, pqw = q_api.to_elements(pwr)
    if type(hqx) ~= 'number' or type(pqx) ~= 'number' then return false end
    local tqx = hqw * bqx + hqx * bqw + hqy * bqz - hqz * bqy
    local tqy = hqw * bqy - hqx * bqz + hqy * bqw + hqz * bqx
    local tqz = hqw * bqz + hqx * bqy - hqy * bqx + hqz * bqw
    local tqw = hqw * bqw - hqx * bqx - hqy * bqy - hqz * bqz
    local ix, iy, iz, iw = -pqx, -pqy, -pqz, pqw
    local lx = iw * tqx + ix * tqw + iy * tqz - iz * tqy
    local ly = iw * tqy - ix * tqz + iy * tqw + iz * tqx
    local lz = iw * tqz + ix * tqy - iy * tqx + iz * tqw
    local lw = iw * tqw - ix * tqx - iy * tqy - iz * tqz
    pcall(unit_api.set_local_position, ah, cloth_ni, lpos)
    pcall(unit_api.set_local_rotation, ah, cloth_ni, q_api.from_elements(lx, ly, lz, lw))
    return true
end

local function apply_puppet_pose(ctx, p, t, just_unhid, rx, ry, rz, qx, qy, qz, qw, rrot,
    p0, p1, r0, r1, interp, a)
    local h, u, atts = p.handle, p.u, p.attachments
    local unit_api, world_api = ctx.unit_api, ctx.world_api
    local v3_api, q_api, m4_api = ctx.v3_api, ctx.q_api, ctx.m4_api
    local set_pos_fn, set_rot_fn = ctx.set_pos_fn, ctx.set_rot_fn
    local has_upd, has_dp = ctx.has_upd, ctx.has_dp

    if has_dp and (not p.phys_tick1 or p.drifting or just_unhid) then
        p.phys_tick1 = true
        pcall(unit_api.disable_physics, h)
    end
    if not just_unhid then
        check_puppet_drift(p, h, u, t, unit_api, v3_api, m4_api)
    end

    local rpos = v3_api(rx, ry, rz)
    local ok_tp = pcall(set_pos_fn, h, 1, rpos)
    local ok_tr = pcall(set_rot_fn, h, 1, rrot)
    if not play.teleport_tested then
        play.teleport_tested = true
        plog('> root_teleport ' .. u.hash)
        plog(fmt('< root_teleport pos=%s rot=%s', tostring(ok_tp), tostring(ok_tr)))
    end
    if not ok_tp then
        if not play.tp_err_logged[u.hash .. '_p'] then
            play.tp_err_logged[u.hash .. '_p'] = true
            plog('WARN teleport_local_position fallback on ' .. u.hash)
        end
        pcall(unit_api.set_local_position, h, 1, rpos)
    end
    if not ok_tr then
        if not play.tp_err_logged[u.hash .. '_r'] then
            play.tp_err_logged[u.hash .. '_r'] = true
            plog('WARN teleport_local_rotation fallback on ' .. u.hash)
        end
        pcall(unit_api.set_local_rotation, h, 1, rrot)
    end
    p.last_tx, p.last_ty, p.last_tz = rx, ry, rz
    p.last_qx, p.last_qy, p.last_qz, p.last_qw = qx, qy, qz, qw

    local bpos_cache, brot_cache = nil, nil
    if r0 and p.n_bones > 0 then
        local has_atts = (atts and #atts > 0)
        if has_atts then
            bpos_cache = {}
            brot_cache = {}
        end
        if not interp then r1 = nil; p1 = nil end
        if p0 and p.n_pos > 0 then
            for j = 1, p.n_pos do
                local ni = p.node_ids[j]
                local o = (j - 1) * 3
                local px0 = p0[o + 1]
                local px1 = p1 and p1[o + 1] or nil
                if type(px0) == 'number' then
                    local bpv
                    if type(px1) == 'number' then
                        bpv = v3_api(
                            px0 + (px1 - px0) * a,
                            p0[o + 2] + (p1[o + 2] - p0[o + 2]) * a,
                            p0[o + 3] + (p1[o + 3] - p0[o + 3]) * a)
                    else
                        bpv = v3_api(px0, p0[o + 2], p0[o + 3])
                    end
                    if ni then pcall(unit_api.set_local_position, h, ni, bpv) end
                    if bpos_cache then bpos_cache[j] = bpv end
                end
            end
        end

        for j = 1, p.n_bones do
            local ni = p.node_ids[j]
            local o = (j - 1) * 4
            local qx0, qy0, qz0, qw0 = r0[o + 1], r0[o + 2], r0[o + 3], r0[o + 4]
            if type(qx0) == 'number' then
                local bq
                if r1 and type(r1[o + 1]) == 'number' then
                    local qx1, qy1, qz1, qw1 = r1[o + 1], r1[o + 2], r1[o + 3], r1[o + 4]
                    local diff = abs(qx0 - qx1) + abs(qy0 - qy1) + abs(qz0 - qz1) + abs(qw0 - qw1)
                    if diff > 0.002 then
                        bq = safe_slerp(q_api, qx0, qy0, qz0, qw0, qx1, qy1, qz1, qw1, a)
                    else
                        bq = q_api.from_elements(qx0, qy0, qz0, qw0)
                    end
                else
                    bq = q_api.from_elements(qx0, qy0, qz0, qw0)
                end
                if ni then pcall(unit_api.set_local_rotation, h, ni, bq) end
                if brot_cache then brot_cache[j] = bq end
            end
        end
    end

    if has_upd then
        pcall(world_api.update_unit, ctx.w, h)
    end

    if atts then
        for ai = 1, #atts do
            local att = atts[ai]
            local ah = att.handle
            local ok_aa, aalive = pcall(unit_api.alive, ah)
            if ok_aa and aalive then
                if not att.linked then
                    if not pcall(set_pos_fn, ah, 1, rpos) then
                        pcall(unit_api.set_local_position, ah, 1, rpos)
                    end
                    if not pcall(set_rot_fn, ah, 1, rrot) then
                        pcall(unit_api.set_local_rotation, ah, 1, rrot)
                    end
                end
                if bpos_cache then
                    for j = 1, p.n_pos do
                        local ani = att.node_ids[j]
                        if ani and bpos_cache[j] then
                            pcall(unit_api.set_local_position, ah, ani, bpos_cache[j])
                        end
                    end
                end
                if brot_cache then
                    for j = 1, p.n_bones do
                        local ani = att.node_ids[j]
                        if ani and brot_cache[j] then
                            pcall(unit_api.set_local_rotation, ah, ani, brot_cache[j])
                        end
                    end
                end
                if att.top_ani and att.top_hni and att.top_pni and m4_api
                    and type(m4_api.inverse) == 'function' and type(m4_api.transform) == 'function' then
                    if has_upd then pcall(world_api.update_unit, ctx.w, ah) end
                    align_att_bone(unit_api, q_api, m4_api, h, att.top_hni, ah, att.top_ani, att.top_pni)
                    if has_upd then pcall(world_api.update_unit, ctx.w, ah) end
                    if not play.diag_logged['top_align'] then
                        play.diag_logged['top_align'] = true
                        local ok_hp, hwp = pcall(unit_api.world_position, h, att.top_hni)
                        local ok_ap, awp = pcall(unit_api.world_position, ah, att.top_ani)
                        local ok_hr, hwr = pcall(unit_api.world_rotation, h, att.top_hni)
                        local ok_ar, awr = pcall(unit_api.world_rotation, ah, att.top_ani)
                        local tdiff, qdot = -1, -1
                        if ok_hp and hwp and ok_ap and awp then
                            local hx, hy, hz = v3_api.to_elements(hwp)
                            local ax, ay, az = v3_api.to_elements(awp)
                            if type(hx) == 'number' and type(ax) == 'number' then
                                tdiff = ((hx - ax)^2 + (hy - ay)^2 + (hz - az)^2)^0.5
                            end
                        end
                        if ok_hr and hwr and ok_ar and awr then
                            local q1x, q1y, q1z, q1w = q_api.to_elements(hwr)
                            local q2x, q2y, q2z, q2w = q_api.to_elements(awr)
                            if type(q1x) == 'number' and type(q2x) == 'number' then
                                qdot = abs(q1x * q2x + q1y * q2y + q1z * q2z + q1w * q2w)
                            end
                        end
                        plog(fmt('TOP_ALIGN %s pni=%d ani=%d diff=%.4f qdot=%.4f',
                            att.hash, att.top_pni, att.top_ani, tdiff, qdot))
                    end
                else
                    if has_upd then pcall(world_api.update_unit, ctx.w, ah) end
                end
                if att.cape_cloth_node and att.cape_cloth_pni and m4_api
                    and type(m4_api.inverse) == 'function' and type(m4_api.transform) == 'function' then
                    local h_ref_ni = att.cloth_uses_chest and p.chest_node or p.cape_node
                    if h_ref_ni then
                        align_cape_cloth(unit_api, v3_api, q_api, m4_api, h, h_ref_ni, ah,
                            att.cape_cloth_node, att.cape_cloth_pni,
                            att.cloth_rx, att.cloth_ry, att.cloth_rz,
                            att.cloth_qx, att.cloth_qy, att.cloth_qz, att.cloth_qw)
                        if has_upd then pcall(world_api.update_unit, ctx.w, ah) end
                    end
                end
                if att.has_cape and att.cape_node then
                    local need_stand = not play.diag_logged['cape_stand_' .. att.hash]
                    local need_prone = not play.diag_logged['cape_prone_' .. att.hash]
                    local need_drift = not play.diag_logged['cape_drift_' .. att.hash]
                    if need_stand or need_prone or need_drift then
                        local dcx, dcy, dcz = 0, 0, rz
                        if p.chest_node then
                            local ok_cp, cp = pcall(unit_api.world_position, h, p.chest_node)
                            if ok_cp and cp then
                                local tx, ty, tz = v3_api.to_elements(cp)
                                if type(tx) == 'number' then dcx, dcy, dcz = tx, ty, tz end
                            end
                        end
                        local dpx, dpy, dpz = 0, 0, 0
                        if p.cape_node then
                            local ok_dp, dp = pcall(unit_api.world_position, h, p.cape_node)
                            if ok_dp and dp then
                                local tx, ty, tz = v3_api.to_elements(dp)
                                if type(tx) == 'number' then dpx, dpy, dpz = tx, ty, tz end
                            end
                        end
                        local apx, apy, apz = 0, 0, 0
                        local ok_ap, ap_v = pcall(unit_api.world_position, ah, att.cape_node)
                        if ok_ap and ap_v then
                            local tx, ty, tz = v3_api.to_elements(ap_v)
                            if type(tx) == 'number' then apx, apy, apz = tx, ty, tz end
                        end
                        local diff1 = ((dpx - apx)^2 + (dpy - apy)^2 + (dpz - apz)^2)^0.5
                        local qdot1 = 1
                        if p.cape_node then
                            local ok_dr, dr = pcall(unit_api.world_rotation, h, p.cape_node)
                            local ok_ar, ar = pcall(unit_api.world_rotation, ah, att.cape_node)
                            if ok_dr and dr and ok_ar and ar then
                                local q1x, q1y, q1z, q1w = q_api.to_elements(dr)
                                local q2x, q2y, q2z, q2w = q_api.to_elements(ar)
                                if type(q1x) == 'number' and type(q2x) == 'number' then
                                    qdot1 = abs(q1x * q2x + q1y * q2y + q1z * q2z + q1w * q2w)
                                end
                            end
                        end
                        local diff3 = -1
                        if p.cape3_node and att.cape3_node then
                            local ok_d3, d3 = pcall(unit_api.world_position, h, p.cape3_node)
                            local ok_a3, a3 = pcall(unit_api.world_position, ah, att.cape3_node)
                            if ok_d3 and d3 and ok_a3 and a3 then
                                local x1, y1, z1 = v3_api.to_elements(d3)
                                local x2, y2, z2 = v3_api.to_elements(a3)
                                if type(x1) == 'number' and type(x2) == 'number' then
                                    diff3 = ((x1 - x2)^2 + (y1 - y2)^2 + (z1 - z2)^2)^0.5
                                end
                            end
                        end
                        local chest_h = dcz - rz
                        if need_stand then
                            play.diag_logged['cape_stand_' .. att.hash] = true
                            plog(fmt('CAPE_STAND %s t=%.2f chest_h=%.2f diff1=%.3f qdot1=%.4f diff3=%.3f',
                                att.hash, t, chest_h, diff1, qdot1, diff3))
                        elseif need_prone and chest_h < 0.95 then
                            play.diag_logged['cape_prone_' .. att.hash] = true
                            plog(fmt('CAPE_PRONE %s t=%.2f chest_h=%.2f diff1=%.3f qdot1=%.4f diff3=%.3f',
                                att.hash, t, chest_h, diff1, qdot1, diff3))
                        elseif need_drift and (diff1 > 0.03 or qdot1 < 0.98 or diff3 > 0.05) then
                            play.diag_logged['cape_drift_' .. att.hash] = true
                            plog(fmt('CAPE_DRIFT %s t=%.2f chest_h=%.2f diff1=%.3f qdot1=%.4f diff3=%.3f',
                                att.hash, t, chest_h, diff1, qdot1, diff3))
                        end
                    end
                end
            end
        end
    end
end

local function update_puppet(ctx, p, t)
    local h, u, atts = p.handle, p.u, p.attachments
    local unit_api = ctx.unit_api
    local should_show = (t >= u.frames[1] - 0.1) and (u.end_t == nil or t <= u.end_t + 0.1)

    if not should_show then
        if p.visible then
            local hide_pos = ctx.v3_api(ctx.ox, ctx.oy, ctx.oz - 500)
            if ctx.has_vis then pcall(unit_api.set_unit_visibility, h, false) end
            pcall(ctx.set_pos_fn, h, 1, hide_pos)
            if atts then
                for ai = 1, #atts do
                    local att = atts[ai]
                    local ah = att.handle
                    local ok_aa, aalive = pcall(unit_api.alive, ah)
                    if ok_aa and aalive then
                        if ctx.has_vis then pcall(unit_api.set_unit_visibility, ah, false) end
                        if not att.linked then pcall(ctx.set_pos_fn, ah, 1, hide_pos) end
                    end
                end
            end
            p.visible = false
            p.last_tx = nil
        end
        return
    end

    local just_unhid = false
    if not p.visible then
        just_unhid = true
        if ctx.has_vis then pcall(unit_api.set_unit_visibility, h, true) end
        if atts then
            for ai = 1, #atts do
                local ah = atts[ai].handle
                local ok_aa, aalive = pcall(unit_api.alive, ah)
                if ok_aa and aalive then
                    if ctx.has_vis then pcall(unit_api.set_unit_visibility, ah, true) end
                    if ctx.has_dp then pcall(unit_api.disable_physics, ah) end
                end
            end
        end
        p.visible = true
    end

    local i0, i1, a = find_bracket(u.frames, t)
    local interp = (i0 ~= i1 and a >= 0.01)
    local rx, ry, rz, qx, qy, qz, qw, rrot = interpolate_root(
        ctx.q_api, ctx.ox, ctx.oy, ctx.oz,
        u.rx[i0], u.ry[i0], u.rz[i0], u.qx[i0], u.qy[i0], u.qz[i0], u.qw[i0],
        u.rx[i1], u.ry[i1], u.rz[i1], u.qx[i1], u.qy[i1], u.qz[i1], u.qw[i1],
        interp, a)
    apply_puppet_pose(ctx, p, t, just_unhid, rx, ry, rz, qx, qy, qz, qw, rrot,
        u.bpos[i0], u.bpos[i1], u.brot[i0], u.brot[i1], interp, a)
end

local function update_puppet_stream(ctx, p, t, f0, f1, interp, a)
    local rx, ry, rz, qx, qy, qz, qw, rrot = interpolate_root(
        ctx.q_api, ctx.ox, ctx.oy, ctx.oz,
        f0.rx, f0.ry, f0.rz, f0.qx, f0.qy, f0.qz, f0.qw,
        f1 and f1.rx or 0, f1 and f1.ry or 0, f1 and f1.rz or 0,
        f1 and f1.qx or 0, f1 and f1.qy or 0, f1 and f1.qz or 0, f1 and f1.qw or 1,
        interp, a)
    apply_puppet_pose(ctx, p, t, p.just_spawned == true, rx, ry, rz, qx, qy, qz, qw, rrot,
        f0.bpos, f1 and f1.bpos or nil, f0.brot, f1 and f1.brot or nil, interp, a)
    p.just_spawned = false
end

local function step_stream_playback(ctx, t)
    local strm = play.stream
    local snap0, snap1, a = ensure_stream_bracket(strm, t)
    if not snap0 then return end

    local present = {}
    for i = 1, #snap0.ids do present[snap0.ids[i]] = true end
    if snap1 then
        for i = 1, #snap1.ids do present[snap1.ids[i]] = true end
    end

    local unit_api = ctx.unit_api
    local alive_puppets = {}
    for i = 1, #play.puppets do
        local p = play.puppets[i]
        local ok_a, alive = pcall(unit_api.alive, p.handle)
        if ok_a and alive and present[p.u.id] then
            alive_puppets[#alive_puppets + 1] = p
        else
            play.puppets_by_id[p.u.id] = nil
            destroy_puppet(ctx.w, p)
        end
    end

    if #alive_puppets < MAX_PLAYBACK_UNITS then
        local miss_boned, miss_root = {}, {}
        for i = 1, #snap0.ids do
            local uid = snap0.ids[i]
            if not play.puppets_by_id[uid] then
                local u = strm.units_by_id[uid]
                local f0 = snap0.by_id[uid]
                if u and f0 then
                    local sh = play.unit_aliases[u.hash] or u.hash
                    if not play.skip_cache[sh] then
                        if u.is_diver then
                            local p = spawn_puppet_for_unit(ctx.w, u, f0.rx + ctx.ox, f0.ry + ctx.oy, f0.rz + ctx.oz,
                                f0.qx, f0.qy, f0.qz, f0.qw)
                            if p then
                                p.just_spawned = true
                                alive_puppets[#alive_puppets + 1] = p
                                play.puppets_by_id[uid] = p
                            end
                        elseif f0.brot then
                            miss_boned[#miss_boned + 1] = { u = u, f0 = f0 }
                        else
                            miss_root[#miss_root + 1] = { u = u, f0 = f0 }
                        end
                    end
                end
            end
        end

        local spawned = 0
        for pass = 1, 2 do
            local list = (pass == 1) and miss_boned or miss_root
            for i = 1, #list do
                if #alive_puppets >= MAX_PLAYBACK_UNITS or spawned >= MAX_SPAWNS_PER_FRAME then break end
                local it = list[i]
                local p = spawn_puppet_for_unit(ctx.w, it.u, it.f0.rx + ctx.ox, it.f0.ry + ctx.oy, it.f0.rz + ctx.oz,
                    it.f0.qx, it.f0.qy, it.f0.qz, it.f0.qw)
                if p then
                    p.just_spawned = true
                    alive_puppets[#alive_puppets + 1] = p
                    play.puppets_by_id[it.u.id] = p
                    spawned = spawned + 1
                end
            end
        end
    end

    play.puppets = alive_puppets
    for i = 1, #alive_puppets do
        local p = alive_puppets[i]
        local uid = p.u.id
        local f0 = snap0.by_id[uid]
        local f1 = snap1 and snap1.by_id[uid] or nil
        if not f0 and f1 then f0 = f1; f1 = nil end
        if f0 then
            local interp = (f1 ~= nil and a >= 0.01)
            local ok_up, err_up = pcall(update_puppet_stream, ctx, p, t, f0, f1, interp, a)
            if not ok_up and not play.puppet_err_logged[p.u.hash] then
                play.puppet_err_logged[p.u.hash] = true
                plog(fmt('ERR puppet id=%d hash=%s t=%.2f: %s', uid, p.u.hash, t, tostring(err_up)))
            end
        end
    end
end

local function step_playback(w, dt)
    if not play.active then return end
    if not play.paused then
        play.t = play.t + dt * SPEEDS[play.speed_idx]
        if play.t > play.max_t then play.t = 0 end
    end

    local unit_api, world_api = S.Unit, S.World
    local ctx = {
        w = w,
        ox = play.ox, oy = play.oy, oz = play.oz,
        unit_api = unit_api, world_api = world_api,
        v3_api = S.Vector3, q_api = S.Quaternion, m4_api = S.Matrix4x4,
        set_pos_fn = (type(unit_api.teleport_local_position) == 'function')
            and unit_api.teleport_local_position or unit_api.set_local_position,
        set_rot_fn = (type(unit_api.teleport_local_rotation) == 'function')
            and unit_api.teleport_local_rotation or unit_api.set_local_rotation,
        has_vis = (type(unit_api.set_unit_visibility) == 'function'),
        has_upd = (world_api and type(world_api.update_unit) == 'function'),
        has_dp = (type(unit_api.disable_physics) == 'function'),
    }

    if play.stream then
        step_stream_playback(ctx, play.t)
        return
    end

    local t = play.t
    local alive_puppets = {}
    for i = 1, #play.puppets do
        local p = play.puppets[i]
        local ok_a, alive = pcall(unit_api.alive, p.handle)
        if ok_a and alive then
            alive_puppets[#alive_puppets + 1] = p
            local ok_up, err_up = pcall(update_puppet, ctx, p, t)
            if not ok_up and not play.puppet_err_logged[p.u.hash] then
                play.puppet_err_logged[p.u.hash] = true
                plog(fmt('ERR puppet id=%d hash=%s t=%.2f: %s', p.u.id, p.u.hash, t, tostring(err_up)))
            end
        else
            plog(fmt('Puppet vanished at t=%.2fs: id=%d hash=%s', t, p.u.id, p.u.hash))
        end
    end
    play.puppets = alive_puppets
    if #alive_puppets == 0 then
        cleanup_replay(w, 'all_puppets_gone')
    end
end

local function repin_drifting_puppets(w)
    local unit_api, world_api = S.Unit, S.World
    local v3_api, q_api = S.Vector3, S.Quaternion
    if not (w and unit_api and v3_api and q_api) then return end
    local set_pos_fn = (type(unit_api.teleport_local_position) == 'function')
        and unit_api.teleport_local_position or unit_api.set_local_position
    local set_rot_fn = (type(unit_api.teleport_local_rotation) == 'function')
        and unit_api.teleport_local_rotation or unit_api.set_local_rotation
    local has_dp = (type(unit_api.disable_physics) == 'function')
    local has_upd = (world_api and type(world_api.update_unit) == 'function')

    for i = 1, #play.puppets do
        local p = play.puppets[i]
        if p.drifting and p.visible and p.last_tx ~= nil then
            local h = p.handle
            local ok_a, alive = pcall(unit_api.alive, h)
            if ok_a and alive then
                if has_dp then pcall(unit_api.disable_physics, h) end
                local rpos = v3_api(p.last_tx, p.last_ty, p.last_tz)
                local rrot = q_api.from_elements(p.last_qx, p.last_qy, p.last_qz, p.last_qw)
                if not pcall(set_pos_fn, h, 1, rpos) then
                    pcall(unit_api.set_local_position, h, 1, rpos)
                end
                if not pcall(set_rot_fn, h, 1, rrot) then
                    pcall(unit_api.set_local_rotation, h, 1, rrot)
                end
                if has_upd then pcall(world_api.update_unit, w, h) end
            end
        end
    end
end

-- ============================================================================
-- SECTION 4: INPUT & LIFECYCLE INTERFACE
-- ============================================================================
local key_cache = {}
local function get_key_id(kb, name, fallback)
    local id = key_cache[name]
    if id ~= nil then return id or nil end
    if type(kb.button_index) == 'function' then
        local v = kb.button_index(name)
        if v and v >= 0 then key_cache[name] = v; return v end
    end
    if type(kb.button_id) == 'function' then
        local v = kb.button_id(name)
        if v and v >= 0 then key_cache[name] = v; return v end
    end
    key_cache[name] = fallback or false
    return fallback
end

local function is_down(kb, id)
    if not id or type(kb.button) ~= 'function' then return false end
    local v = kb.button(id)
    return type(v) == 'number' and v > 0.5
end

local next_scrub_rep = 0

local function fmt_clock(sec)
    local s = max(0, floor(sec))
    return fmt('%02d:%02d', floor(s / 60), s % 60)
end

local active_world = nil

local function fetch_world()
    local app, world_api = S.Application, S.World
    if not (app and world_api) then return nil, 0 end
    local ok_w, w = pcall(app.main_world)
    if not (ok_w and w) then return nil, 0 end
    local n = 0
    if type(world_api.num_units) == 'function' then
        local ok_n, cnt = pcall(world_api.num_units, w)
        if ok_n and type(cnt) == 'number' then n = cnt end
    end
    return w, n
end

local function get_active_divers()
    local divers = {}
    for i = 1, #play.puppets do
        local p = play.puppets[i]
        if p.u and p.u.is_diver and p.visible and p.last_tx ~= nil then
            divers[#divers + 1] = p
        end
    end
    sort(divers, function(a, b)
        if a.u.is_local ~= b.u.is_local then return a.u.is_local end
        return a.u.id < b.u.id
    end)
    return divers
end

local function resolve_follow_puppet()
    if theater.follow_slot == nil then return nil end
    if theater.follow_uid ~= nil then
        local p = play.puppets_by_id[theater.follow_uid]
        if p and p.visible and p.last_tx ~= nil then return p end
    end
    local divers = get_active_divers()
    local pick = nil
    if theater.follow_slot == 1 then
        for i = 1, #divers do
            if divers[i].u.is_local then pick = divers[i]; break end
        end
        if not pick then pick = divers[1] end
    else
        pick = divers[theater.follow_slot]
    end
    if pick then
        theater.follow_uid = pick.u.id
        return pick
    end
    return nil
end

local function step_theater_cam(dt, kb)
    if not theater.active then return end
    if kb then
        local d = (type(dt) == 'number' and dt > 0 and dt < 0.25) and dt or 0.016
        local shift = is_down(kb, get_key_id(kb, 'left shift'))
            or is_down(kb, get_key_id(kb, 'right shift'))
            or is_down(kb, get_key_id(kb, 'shift'))
        local spd = (shift and 42.0 or 14.0) * d
        local turn = 1.8 * d

        if is_down(kb, get_key_id(kb, 'j')) then theater.yaw = theater.yaw - turn end
        if is_down(kb, get_key_id(kb, 'l')) then theater.yaw = theater.yaw + turn end
        if is_down(kb, get_key_id(kb, 'i')) then theater.pitch = min(1.45, theater.pitch + turn) end
        if is_down(kb, get_key_id(kb, 'k')) then theater.pitch = max(-1.45, theater.pitch - turn) end

        local M = S.Mouse
        if M and type(M.button) == 'function' and type(M.button_index) == 'function' then
            local ok_i, r_id = pcall(M.button_index, 'right')
            if ok_i and type(r_id) == 'number' and r_id >= 0 then
                local ok_b, down = pcall(M.button, r_id)
                if ok_b and type(down) == 'number' and down > 0.5 and type(M.axis_index) == 'function' and type(M.axis) == 'function' then
                    local ok_ai, m_id = pcall(M.axis_index, 'mouse')
                    if ok_ai and type(m_id) == 'number' and m_id >= 0 then
                        local ok_a, mv = pcall(M.axis, m_id)
                        if ok_a and mv then
                            local dx, dy = S.Vector3.to_elements(mv)
                            if type(dx) == 'number' then
                                theater.yaw = theater.yaw + dx * 0.003
                                theater.pitch = max(-1.45, min(1.45, theater.pitch - (dy or 0) * 0.003))
                            end
                        end
                    end
                end
            end
        end

        local cp = cos(theater.pitch)
        local fx, fy, fz = sin(theater.yaw) * cp, cos(theater.yaw) * cp, sin(theater.pitch)

        if theater.follow_slot ~= nil and play.active then
            local zoom = (shift and 18.0 or 8.0) * d
            if is_down(kb, get_key_id(kb, 'w')) then
                theater.follow_dist = max(2.5, theater.follow_dist - zoom)
            end
            if is_down(kb, get_key_id(kb, 's')) then
                theater.follow_dist = min(35.0, theater.follow_dist + zoom)
            end
            local fp = resolve_follow_puppet()
            if fp then
                local tx, ty, tz = fp.last_tx, fp.last_ty, fp.last_tz + 1.4
                theater.px = tx - fx * theater.follow_dist
                theater.py = ty - fy * theater.follow_dist
                theater.pz = tz - fz * theater.follow_dist
            end
        else
            local rx, ry = cos(theater.yaw), -sin(theater.yaw)

            local fwd = 0
            if is_down(kb, get_key_id(kb, 'w')) then fwd = fwd + 1 end
            if is_down(kb, get_key_id(kb, 's')) then fwd = fwd - 1 end
            local strafe = 0
            if is_down(kb, get_key_id(kb, 'd')) then strafe = strafe + 1 end
            if is_down(kb, get_key_id(kb, 'a')) then strafe = strafe - 1 end
            local up = 0
            if is_down(kb, get_key_id(kb, 'space')) then up = up + 1 end
            if is_down(kb, get_key_id(kb, 'left ctrl')) or is_down(kb, get_key_id(kb, 'c')) then up = up - 1 end

            theater.px = theater.px + (fx * fwd + rx * strafe) * spd
            theater.py = theater.py + (fy * fwd + ry * strafe) * spd
            theater.pz = theater.pz + (fz * fwd + up) * spd
        end
    end
    apply_theater_cam()
end

local function update(dt, w, n_units)
    local now = clock()
    if w == nil then
        w, n_units = fetch_world()
    elseif n_units == nil then
        local _, cnt = fetch_world()
        n_units = cnt
    end
    if w ~= active_world then
        if active_world ~= nil then
            -- Never dereference the previous World* after Application.main_world() changes.
            stop_theater(nil, true)
            cleanup_replay(nil, 'world_reset')
            cached_gui = nil
        end
        active_world = w
    end

    local kb = S.Keyboard

    if not (w and n_units >= 150) then
        if theater.active then stop_theater(w) end
        if play.active then cleanup_replay(w, 'world_inactive') end
        drop_gui(w)
        return
    end

    if type(kb) == 'table' and type(kb.pressed) == 'function' then
        local f7_id = get_key_id(kb, 'f7', kb.F7 or 20)
        local f8_id = get_key_id(kb, 'f8', kb.F8 or 21)
        local f9_id = get_key_id(kb, 'f9', kb.F9 or 22)
        local f10_id = get_key_id(kb, 'f10', kb.F10 or 23)
        local up_id = get_key_id(kb, 'up', kb.UP or 3)
        local down_id = get_key_id(kb, 'down', kb.DOWN or 4)
        local left_id = get_key_id(kb, 'left', kb.LEFT or 1)
        local right_id = get_key_id(kb, 'right', kb.RIGHT or 2)

        if f9_id and kb.pressed(f9_id) == true then
            if theater.active then
                stop_theater(w)
                play.notice = 'THEATER STAGE: OFF'
                play.notice_until = now + 3.0
            else
                if start_theater(w) then
                    theater.auto = false
                    play.notice = 'THEATER STAGE +500M (WASD + RMB LOOK)'
                    play.notice_until = now + 4.0
                end
            end
        elseif f7_id and kb.pressed(f7_id) == true then
            if play.active then
                local exit_theater = (theater.active and theater.auto)
                cleanup_replay(w, 'user_stop')
                if exit_theater then
                    stop_theater(w)
                    play.notice = 'REPLAY + THEATER STOPPED'
                else
                    play.notice = 'REPLAY STOPPED'
                end
                play.notice_until = now + 3.0
            else
                local shift = is_down(kb, get_key_id(kb, 'left shift'))
                    or is_down(kb, get_key_id(kb, 'right shift'))
                    or is_down(kb, get_key_id(kb, 'shift'))
                if shift then
                    start_replay(w, now, 'anchor')
                elseif theater.active then
                    start_replay(w, now, 'theater')
                elseif is_ship_world() then
                    if start_theater(w) then
                        theater.auto = true
                        start_replay(w, now, 'theater')
                    else
                        start_replay(w, now, 'anchor')
                    end
                else
                    start_replay(w, now, 'original')
                end
            end
        elseif f8_id and kb.pressed(f8_id) == true and play.active then
            play.paused = not play.paused
        elseif f10_id and kb.pressed(f10_id) == true then
            play.spawn_static = not play.spawn_static
            play.notice = play.spawn_static and 'STATIC PROPS: ON (NEXT F7)' or 'STATIC PROPS: OFF'
            play.notice_until = now + 3.0
        elseif up_id and kb.pressed(up_id) == true and play.active then
            play.speed_idx = min(#SPEEDS, play.speed_idx + 1)
        elseif down_id and kb.pressed(down_id) == true and play.active then
            play.speed_idx = max(1, play.speed_idx - 1)
        end

        if play.active then
            if theater.active then
                for slot = 1, 4 do
                    local kid = get_key_id(kb, tostring(slot))
                    if kid and kb.pressed(kid) == true then
                        local divers = get_active_divers()
                        if divers[slot] then
                            theater.follow_slot = slot
                            theater.follow_uid = divers[slot].u.id
                            if theater.pitch > 0.2 then theater.pitch = -0.25 end
                        else
                            play.notice = 'NO PLAYER ' .. slot .. ' IN FRAME'
                            play.notice_until = now + 2.0
                        end
                    end
                end
                local k5 = get_key_id(kb, '5')
                if k5 and kb.pressed(k5) == true and theater.follow_slot ~= nil then
                    theater.follow_slot = nil
                    theater.follow_uid = nil
                    play.notice = 'FREE-CAM'
                    play.notice_until = now + 2.0
                end
            end
            local ld = left_id and is_down(kb, left_id)
            local rd = right_id and is_down(kb, right_id)
            if (ld or rd) and now >= next_scrub_rep then
                next_scrub_rep = now + 0.18
                play.t = max(0, min(play.max_t, play.t + (rd and 3.0 or -3.0)))
            elseif not (ld or rd) then
                next_scrub_rep = 0
            end
        end
    end

    if play.active then
        local ok_sp, err_sp = pcall(step_playback, w, dt)
        if not ok_sp and not play.step_err_logged then
            play.step_err_logged = true
            plog('ERR step_playback: ' .. tostring(err_sp))
        end
        if theater.active then pcall(step_theater_cam, dt, kb) end
        local mode_lbl = play.anchor_mode == 'theater'
            and (theater.follow_slot and ('THEATER P' .. theater.follow_slot) or 'THEATER')
            or (play.anchor_mode == 'original' and 'ORIG' or 'ANCHOR')
        local banner = fmt('%s %s/%s | %.2fX | %d/%dU %dP [%s]',
            play.paused and 'PAUSE' or 'PLAY',
            fmt_clock(play.t), fmt_clock(play.max_t),
            SPEEDS[play.speed_idx],
            #play.puppets, play.total_units, #play.static_handles, mode_lbl)
        pcall(draw_toast, w, banner, play.paused and 'pause' or 'play')
    else
        if theater.active then pcall(step_theater_cam, dt, kb) end
        if play.notice and now < play.notice_until then
            pcall(draw_toast, w, play.notice, 'info')
        end
    end
end

local function shutdown(w)
    local ww = w or active_world
    stop_theater(ww)
    cleanup_replay(ww, 'shutdown')
    drop_gui(ww)
end

local function on_world_reset(w)
    stop_theater(nil, true)
    cleanup_replay(nil, 'world_reset')
    cached_gui = nil
end

local function is_busy()
    return play.active or theater.active or (play.notice ~= nil and clock() < play.notice_until)
end

local function render()
    if theater.active then
        pcall(apply_theater_cam)
    end
    if play.active and active_world then
        pcall(repin_drifting_puppets, active_world)
    end
end

local _env = getfenv(1)
_env.init = function() end
_env.update = update
_env.render = render
_env.shutdown = shutdown

return {
    update = update,
    render = render,
    shutdown = shutdown,
    on_world_reset = on_world_reset,
    is_busy = is_busy,
}
