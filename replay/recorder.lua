-- ============================================================================
-- HD2 3D MATCH & STATIC MAP RECORDER (Stingray / Plain Lua 5.1)
-- Loaded on demand via loader.lua (zero overhead when idle).
--
-- Controls:
--   F12         -> Start / Stop Recording + automatic top-down terrain capture
--   Shift + F12 -> Standalone top-down terrain capture
--
-- Features:
--   * Captures whole static map layout from World.levels (time-sliced over ~1s)
--   * Auto-discovers all 1-4 Helldivers + all animated enemies/vehicles on the map
--   * Records 15 Hz root transforms + exact bone local_rotation & local_position
--     (including Helldiver cape1..cape6!) for 1:1 in-engine playback in player.lua
--   * Captures clean top-down GPU depth + albedo (top_bare, local_top_bare, top_full)
--   * Writes latest_replay.txt pointer on start so player.lua finds newest match instantly
-- ============================================================================

-- ============================================================================
-- TUNABLE SETTINGS (edit & hit F6 in-game to apply immediately)
-- ============================================================================
local TICK_HZ             = 15    -- Animation sample rate (15 Hz -> smooth full-FPS slerp in-engine)
local STATIC_PER_FRAME    = 150   -- Initial static map props per frame (auto-tunes via 0.8 ms budget)
local SCAN_PER_FRAME      = 750   -- Initial world units inspected per discovery slice (auto-tunes)
local SCAN_INTERVAL       = 1.5   -- Seconds between enemy discovery sweeps
local BONE_RECHECK_INTERVAL = 2.0 -- Seconds between per-hash inactive-bone self-healing checks
local STATIC_BATCH_MIN, STATIC_BATCH_MAX = 50, 400
local SCAN_BATCH_MIN, SCAN_BATCH_MAX     = 250, 1200
local BG_ADAPT_WIN        = 8     -- Slices per moving-average window (smooths 1 ms os.clock ticks)
local TRACK_RADIUS        = 220.0 -- Enter tracking bubble around any active Helldiver (440m diameter)
local RELEASE_RADIUS      = 260.0 -- Exit hysteresis radius to drop distant non-diver units cleanly

-- ============================================================================
-- SECTION 1: ENGINE IMPORTS & CACHED LOCALS
-- ============================================================================
local G = _G
local S = rawget(G, 'stingray') or {}
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local table_ = rawget(G, 'table') or {}
local os_ = rawget(G, 'os')
local io_ = rawget(G, 'io')

local type, tostring, tonumber, pcall, pairs, ipairs = type, tostring, tonumber, pcall, pairs, ipairs
local floor, min, max, abs = math_.floor, math_.min, math_.max, math_.abs
local sub, upper, lower, fmt, char = string_.sub, string_.upper, string_.lower, string_.format, string_.char
local sort, concat, unpack = table_.sort, table_.concat, rawget(G, 'unpack') or table_.unpack
local clock = (type(os_) == 'table' and type(os_.clock) == 'function') and os_.clock or function() return 0 end

local DUMP_DIR = ''
if type(os_) == 'table' and type(os_.getenv) == 'function' then
    local ok, d = pcall(os_.getenv, 'LOCALAPPDATA')
    if ok and type(d) == 'string' and d ~= '' then
        DUMP_DIR = d .. '\\hd2dumps\\'
    end
end

local DIVER_HASH = '4d1c334d294dfa97'
local DIVER_GIBS_MAT_HASH = 'a781f50f508ed81b'
local GAMEPLAY_CAM_HASH = '465f4895f3dc98d1'
local BAD_HASHES = { ['46cab355bd8d4d37'] = true }
local IGNORE_STATIC_HASHES = {
    ['4d1c334d294dfa97'] = true, -- helldiver
    ['469668de0855e413'] = true, -- plane_primitive (terrain mesh slot)
    ['abe96764d020cb9a'] = true, -- isosphere_planet (skybox planet)
}

-- Non-character animated props to ignore during enemy discovery
local IGNORE_ANIM_HASHES = {
    ['d0cf4d493ca08bed'] = true, -- fp_cha_avatar (first-person arms)
    ['0c6567f9e37920e1'] = true, -- se_destroyer_spacebattle (orbit ships)
    ['004865a7e5da5b2c'] = true, -- weather vane
    ['107e29339dc7f3d0'] = true, -- generic_cache_button
    ['3cc6b2f7ab762fda'] = true, -- cctv camera
    ['de2ebef32f024b3d'] = true, -- windmill
    ['b9f56ab1115b44ee'] = true, -- rotating warning lamp
    ['5e04d526646ff79f'] = true, -- bunker door
    ['a9936cbe561e8180'] = true, -- salute pod lid
    ['31fe436fbf7ba57f'] = true, -- map banner/flag
    ['f07e7977619b7399'] = true, -- map banner/flag
    ['b7b61b590457bc0a'] = true, -- map banner/flag
    ['ca2ed7daabb10003'] = true, -- animated factory line
    ['bf0b3a224cabc6ed'] = true, -- animated factory line
    ['a1b5c785a363bd44'] = true, -- animated factory piston
    ['3db1cb0ed81f8896'] = true, -- animated factory cog
    ['da8101548e6afdbb'] = true, -- animated bot tower
}

-- Leading position-translating bones + verified core Helldiver rotation bones (28 joints incl. cape1..6)
local POS_BONE_SET = { root = true, boss = true, hips = true, pelvis = true }
local DIVER_BONES = {
    'root', 'boss', 'hips',
    'spine1', 'spine2', 'chest', 'neck', 'head',
    'l_clavicle', 'l_shoulder', 'l_elbow', 'l_hand',
    'r_clavicle', 'r_shoulder', 'r_elbow', 'r_hand',
    'l_thigh', 'l_knee', 'l_foot',
    'r_thigh', 'r_knee', 'r_foot',
    'cape1', 'cape2', 'cape3', 'cape4', 'cape5', 'cape6', 'cape7', 'cape8'
}

-- ============================================================================
-- SECTION 2: RLE BITMAP FONT & REC TOAST BANNER
-- ============================================================================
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

-- ============================================================================
-- SECTION 3: WORLD & RECORDER STATE
-- ============================================================================
local active_world = nil
local last_world_time = -1
local last_num_units = 0
local next_unit_check = 0
local cached_gui = nil
local cached_cam_unit = nil
local cached_camera = nil
local next_cam_search = 0

local rec = {
    mod_root = type(HD2_MOD_ROOT) == 'string' and HD2_MOD_ROOT or '',
    terrain = nil,
    on = false,
    file = nil,
    path = nil,
    fname = nil,
    wrote_latest = false,
    static_pending = false,
    start_t = 0,
    bytes = 0,
    ticks = 0,
    last_tick_ms = 0,
    last_units = 0,
    last_boned = 0,
    next_tick = 0,
    next_scan = 0,
    next_id = 1,
    rigs = {},          -- hash -> { names = {...}, nodes = {...}, n_pos }
    tracked = {},       -- unit_handle -> { id, hash, is_diver, nodes = {...}, attach_seen = {} }
    tracked_list = {},  -- array mirror of tracked for fast iteration
    attached_units = {}, -- unit_handle -> true (diver armor/helmet/cape driven by parent diver)
    seen_static = {},   -- non-animated distant unit handles cached across sweeps
    seen_static_n = 0,
    proj_watch = {},    -- candidate units waiting one sweep to confirm movement
    scan_job = nil,     -- { units, ui, anim_cands }
    first_scan_done = false,
    active_divers = {}, -- { { u, entry, x, y, z }, ... }
    proj_count = 0,
    diver_entries = {},
    static_job = nil,   -- { levels, li, units, ui, seen, count }
    static_done = 0,
    ema_dt = 1.0 / 60.0, -- smoothed frame time for dynamic tick splitting
    prof_on = false,
    err_logged = 0,
    notice = nil,
    notice_until = 0,
}

local function log_rec_err(tag, err)
    if (rec.err_logged or 0) >= 10 then return end
    rec.err_logged = (rec.err_logged or 0) + 1
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ok, f = pcall(io_.open, DUMP_DIR .. 'recorder_err.txt', 'a')
    if ok and f then
        local ts = (type(os_) == 'table' and os_.date) and os_.date('%H:%M:%S') or '??:??:??'
        pcall(f.write, f, '[' .. ts .. '] ' .. tostring(tag) .. ': ' .. tostring(err) .. '\n')
        pcall(f.flush, f)
        pcall(f.close, f)
    end
end

local temp_probe_done = false
local temp_count_fn, set_temp_count_fn = nil, nil

local function init_temp_pool()
    if temp_probe_done then return end
    temp_probe_done = true
    local sc = S.Script
    if type(sc) ~= 'table' then return end
    local has_tc = (type(sc.temp_count) == 'function' and type(sc.set_temp_count) == 'function')
    local has_tb = (type(sc.temp_byte_count) == 'function' and type(sc.set_temp_byte_count) == 'function')
    local ok_tc0, tc0 = false, nil
    if has_tc then ok_tc0, tc0 = pcall(sc.temp_count) end
    local ok_tb0, tb0 = false, nil
    if has_tb then ok_tb0, tb0 = pcall(sc.temp_byte_count) end
    if S.Vector3 then pcall(S.Vector3, 0, 0, 0) end
    if S.Quaternion and type(S.Quaternion.identity) == 'function' then pcall(S.Quaternion.identity) end
    local ok_tc1, tc1 = false, nil
    if has_tc then ok_tc1, tc1 = pcall(sc.temp_count) end
    local ok_tb1, tb1 = false, nil
    if has_tb then ok_tb1, tb1 = pcall(sc.temp_byte_count) end
    if ok_tc0 and ok_tc1 and type(tc0) == 'number' and type(tc1) == 'number' and tc1 > tc0 then
        local ok_s = pcall(sc.set_temp_count, tc0)
        if ok_s then
            temp_count_fn = sc.temp_count
            set_temp_count_fn = sc.set_temp_count
        end
    elseif ok_tb0 and ok_tb1 and type(tb0) == 'number' and type(tb1) == 'number' and tb1 > tb0 then
        local ok_s = pcall(sc.set_temp_byte_count, tb0)
        if ok_s then
            temp_count_fn = sc.temp_byte_count
            set_temp_count_fn = sc.set_temp_byte_count
        end
    end
end

function rec.log_terrain_err(msg)
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ok, f = pcall(io_.open, DUMP_DIR .. 'terrain_capture_err.txt', 'a')
    if ok and f then
        local ts = (type(os_) == 'table' and os_.date) and os_.date('%H:%M:%S') or '??:??:??'
        pcall(f.write, f, '[' .. ts .. '] ' .. tostring(msg) .. '\n')
        pcall(f.flush, f)
        pcall(f.close, f)
    end
end

function rec.abort_terrain()
    if rec.terrain and type(rec.terrain.abort) == 'function' then
        pcall(rec.terrain.abort)
    end
    rec.terrain = nil
end

function rec.start_terrain(now)
    rec.abort_terrain()
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then
        rec.log_terrain_err('io.open unavailable')
        return false
    end
    local path = (rec.mod_root ~= '') and (rec.mod_root .. '\\replay\\terrain_capture.lua') or 'replay\\terrain_capture.lua'
    local ok_f, f = pcall(io_.open, path, 'r')
    if not (ok_f and f) then
        rec.log_terrain_err('cannot open ' .. path)
        return false
    end
    local src = f:read('*a')
    pcall(f.close, f)
    if type(src) ~= 'string' or #src == 0 then
        rec.log_terrain_err('empty ' .. path)
        return false
    end
    local chunk, cerr = G.loadstring(src, '@terrain_capture')
    if not chunk then
        rec.log_terrain_err('SYNTAX: ' .. tostring(cerr))
        return false
    end
    local env = G.setmetatable({ HD2_MOD_ROOT = rec.mod_root }, { __index = G })
    G.setfenv(chunk, env)
    local ok_r, factory = pcall(chunk)
    if not ok_r or type(factory) ~= 'function' then
        rec.log_terrain_err('LOAD: ' .. tostring(factory))
        return false
    end
    local ok_s, runner = pcall(factory, { include_top_full = true })
    if not ok_s or type(runner) ~= 'table' then
        rec.log_terrain_err('START: ' .. tostring(runner))
        return false
    end
    rec.terrain = runner
    return true
end

local function drop_gui(w)
    if cached_gui then
        if w and S.World and type(S.World.destroy_gui) == 'function' then
            pcall(S.World.destroy_gui, w, cached_gui)
        end
        cached_gui = nil
    end
end

local function write_latest_ptr(fname)
    if not fname or type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ok_l, lf = pcall(io_.open, DUMP_DIR .. 'latest_replay.txt', 'w')
    if ok_l and lf then
        lf:write(fname, '\n')
        pcall(lf.flush, lf)
        pcall(lf.close, lf)
        rec.wrote_latest = true
    end
end

local function write_line(s)
    if not rec.file then return end
    rec.file:write(s, '\n')
    rec.bytes = rec.bytes + #s + 1
end

local function stop_recording(now, reason)
    if not rec.on then return end
    if rec.file then
        if not rec.wrote_latest and rec.fname and rec.ticks >= 2 then
            write_latest_ptr(rec.fname)
        end
        local dur = max(0, now - rec.start_t)
        write_line(fmt('STOP|%.3f|%d|%d|%s', dur, rec.ticks, rec.static_done, tostring(reason or 'user')))
        pcall(rec.file.flush, rec.file)
        pcall(rec.file.close, rec.file)
    end
    local mb = rec.bytes / (1024 * 1024)
    rec.on = false
    rec.file = nil
    rec.fname = nil
    rec.wrote_latest = false
    rec.static_pending = false
    rec.tracked = {}
    rec.tracked_list = {}
    rec.attached_units = {}
    rec.seen_static = {}
    rec.seen_static_n = 0
    rec.proj_watch = {}
    rec.scan_job = nil
    rec.first_scan_done = false
    rec.active_divers = {}
    rec.proj_count = 0
    rec.diver_entries = {}
    rec.rigs = {}
    rec.static_job = nil
    rec.tick_job = nil
    rec.bone_prof = {}
    rec.notice = fmt('SAVED %.1fMB (%d TICKS, %d PROPS)', mb, rec.ticks, rec.static_done)
    rec.notice_until = now + 6.0
end

local function check_world(now)
    local app, world_api = S.Application, S.World
    if not (app and world_api) then return nil, 0 end
    local ok_w, w = pcall(app.main_world)
    if not (ok_w and w) then
        rec.abort_terrain()
        if rec.on then stop_recording(now, 'world_gone') end
        active_world, cached_gui, cached_cam_unit, cached_camera, last_world_time, last_num_units = nil, nil, nil, nil, -1, 0
        return nil, 0
    end
    local wt = nil
    if type(world_api.time) == 'function' then
        local ok_t, t = pcall(world_api.time, w)
        if ok_t and type(t) == 'number' then wt = t end
    end
    if w ~= active_world or (wt and last_world_time >= 0 and wt < last_world_time) then
        rec.abort_terrain()
        if rec.on then stop_recording(now, 'world_changed') end
        active_world = w
        cached_gui, cached_cam_unit, cached_camera = nil, nil, nil
        last_world_time = -1
        last_num_units = 0
        next_unit_check = 0
    end
    if wt then last_world_time = wt end

    if now >= next_unit_check and type(world_api.num_units) == 'function' then
        next_unit_check = now + 1.0
        local ok_n, n = pcall(world_api.num_units, w)
        if ok_n and type(n) == 'number' then
            if last_num_units >= 1000 and n < 500 then
                rec.abort_terrain()
                if rec.on then stop_recording(now, 'scene_transition') end
                cached_gui, cached_cam_unit, cached_camera = nil, nil, nil
            end
            last_num_units = n
        end
    end
    return w, last_num_units
end

-- ============================================================================
-- SECTION 4: CAMERA HELPER
-- ============================================================================
local function get_camera_pose(w, now)
    local unit_api, cam_api, v3_api, quat_api = S.Unit, S.Camera, S.Vector3, S.Quaternion
    if not (unit_api and cam_api and v3_api) then return nil end

    if cached_cam_unit and cached_camera then
        local ok_a, alive = pcall(unit_api.alive, cached_cam_unit)
        if ok_a and alive then
            local v = cam_api.world_position(cached_camera)
            if v then
                local x, y, z = v3_api.to_elements(v)
                if type(x) == 'number' then
                    local fx, fy, fz = 0, 1, 0
                    if quat_api and type(cam_api.world_rotation) == 'function' then
                        local ok_r, rot = pcall(cam_api.world_rotation, cached_camera)
                        if ok_r and rot then
                            local ok_f, fwd = pcall(quat_api.forward, rot)
                            if ok_f and fwd then
                                local tx, ty, tz = v3_api.to_elements(fwd)
                                if type(tx) == 'number' then fx, fy, fz = tx, ty, tz end
                            end
                        end
                    end
                    return x, y, z, fx, fy, fz
                end
            end
        end
    end

    if now < next_cam_search then return nil end
    next_cam_search = now + 2.0
    cached_cam_unit, cached_camera = nil, nil

    local ok_u, units = pcall(S.World.units, w)
    if not (ok_u and type(units) == 'table') then return nil end
    local fallback_u, fallback_c = nil, nil
    for i = 1, #units do
        local u = units[i]
        local ok_a, alive = pcall(unit_api.alive, u)
        if ok_a and alive then
            local ok_nc, nc = pcall(unit_api.num_cameras, u)
            if ok_nc and type(nc) == 'number' and nc > 0 then
                local ok_c, c = pcall(unit_api.camera, u, 1)
                if ok_c and c then
                    local ok_dn, dn = pcall(unit_api.debug_name, u)
                    if type(dn) == 'string' and lower(dn):find(GAMEPLAY_CAM_HASH, 1, true) then
                        cached_cam_unit, cached_camera = u, c
                        return get_camera_pose(w, now)
                    elseif not fallback_u then
                        fallback_u, fallback_c = u, c
                    end
                end
            end
        end
    end
    if fallback_u then
        cached_cam_unit, cached_camera = fallback_u, fallback_c
        return get_camera_pose(w, now)
    end
    return nil
end

-- ============================================================================
-- SECTION 5: SKELETON SELECTION & RIG REGISTRATION
-- ============================================================================
local function bone_priority(name)
    local ln = lower(name)
    if ln:find('fbx') or ln:find('stingray') or ln:find('collision') or ln:find('jiggle')
        or ln:find('finger') or ln:find('thumb') or ln:find('pinky') or ln:find('attach_')
        or ln:find('twist') or ln:find('ball') or ln:find('toe') or ln:find('rubble')
        or ln:find('game_mesh') or ln:find('navigation') then
        return 0
    end
    if ln == 'hips' or ln == 'pelvis' or ln == 'root' or ln == 'boss' then return 100 end
    if ln:find('thigh') or ln:find('knee') or ln:find('foot') or ln:find('leg') or ln:find('shin') or ln:find('ankle') then return 95 end
    if ln:find('plate') or ln:find('guard') or ln:find('pad') then return 50 end
    if ln:find('spine') or ln:find('chest') or ln:find('torso') or ln:find('neck') or ln:find('head') then return 90 end
    if ln:find('shoulder') or ln:find('elbow') or ln:find('hand') or ln:find('arm') or ln:find('clavicle') then return 80 end
    if ln:find('rotator') or ln:find('gun_mount') or ln:find('gun_yaw') or ln:find('gun_pitch')
        or ln:find('horizontal_axis') or ln:find('vertical_axis') or ln:find('gunhousing')
        or ln:find('barrel') or ln:find('muzzle') or ln:find('steering_wheel') or ln:find('wheel')
        or ln:find('chassi') or ln:find('hatch') or ln:find('door') or ln:find('landing_gear')
        or ln:find('lid') or ln:find('bolt') or ln:find('trigger') then return 75 end
    if ln:find('turret') or ln:find('cannon') or ln:find('wing') or ln:find('tail') or ln:find('jaw') or ln:find('thruster') then return 70 end
    return 30
end

local function build_rig(u, hash, is_diver, no_bones)
    if no_bones then
        write_line(fmt('RIG|%s|0|0|', hash))
        local rig = { names = {}, nodes = {}, n_pos = 0, max_node = 1 }
        rec.rigs[hash] = rig
        return rig
    end
    local unit_api = S.Unit
    local names = {}
    if is_diver then
        for i = 1, #DIVER_BONES do
            local bn = DIVER_BONES[i]
            local ok_h, has = pcall(unit_api.has_node, u, bn)
            if ok_h and has then names[#names + 1] = bn end
        end
    else
        local ok_b, all_bones = pcall(unit_api.bones, u)
        if ok_b and type(all_bones) == 'table' then
            local scored = {}
            for i = 1, #all_bones do
                local bn = tostring(all_bones[i])
                local pri = bone_priority(bn)
                if pri > 0 then
                    local ok_h, has = pcall(unit_api.has_node, u, bn)
                    if ok_h and has then
                        scored[#scored + 1] = { name = bn, pri = pri, ord = i }
                    end
                end
            end
            sort(scored, function(a, b)
                if a.pri ~= b.pri then return a.pri > b.pri end
                return a.ord < b.ord
            end)
            for i = 1, #scored do names[#names + 1] = scored[i].name end
        end
    end

    -- Partition so leading position bones come first; skip node index 1 (root world pose)
    local pos_names, pos_nodes = {}, {}
    local rot_names, rot_nodes = {}, {}
    local max_node = 1
    local fbx_node = nil
    if not is_diver and type(unit_api.scene_graph_parent) == 'function' then
        local ok_fh, has_f = pcall(unit_api.has_node, u, 'FbxAxisSystem_ConvertNode')
        if ok_fh and has_f then
            local ok_fn, fni = pcall(unit_api.node, u, 'FbxAxisSystem_ConvertNode')
            if ok_fn and type(fni) == 'number' and fni >= 1 then fbx_node = fni end
        end
    end
    for i = 1, #names do
        local bn = names[i]
        local ok_n, ni = pcall(unit_api.node, u, bn)
        if ok_n and type(ni) == 'number' and ni > 1 then
            local skip_fbx = false
            if fbx_node then
                -- Skip direct children of FbxAxisSystem_ConvertNode so bind-pose axis conversion stays intact.
                local ok_sp, sp = pcall(unit_api.scene_graph_parent, u, ni)
                if ok_sp and sp == fbx_node then skip_fbx = true end
            end
            if not skip_fbx then
                if ni > max_node then max_node = ni end
                local clean_bn = bn:gsub('[|;,%s]', '')
                if POS_BONE_SET[lower(bn)] then
                    pos_names[#pos_names + 1] = clean_bn
                    pos_nodes[#pos_nodes + 1] = ni
                else
                    rot_names[#rot_names + 1] = clean_bn
                    rot_nodes[#rot_nodes + 1] = ni
                end
            end
        end
    end

    local clean_names, nodes = {}, {}
    for i = 1, #pos_names do
        clean_names[#clean_names + 1] = pos_names[i]
        nodes[#nodes + 1] = pos_nodes[i]
    end
    local n_pos = #pos_names
    for i = 1, #rot_names do
        clean_names[#clean_names + 1] = rot_names[i]
        nodes[#nodes + 1] = rot_nodes[i]
    end

    write_line(fmt('RIG|%s|%d|%d|%s', hash, is_diver and 1 or 0, n_pos, concat(clean_names, ',')))

    local rig = { names = clean_names, nodes = nodes, n_pos = n_pos, max_node = max_node }
    rec.rigs[hash] = rig
    return rig
end

local function track_unit(u, hash, is_diver, is_local, t_rel, is_proj)
    if rec.tracked[u] then return end
    local rig = rec.rigs[hash] or build_rig(u, hash, is_diver, is_proj == true)

    local rx, ry, rz = nil, nil, nil
    if S.Unit and type(S.Unit.world_position) == 'function' then
        local ok_p, vp = pcall(S.Unit.world_position, u, 1)
        if ok_p and vp and S.Vector3 then
            local tx, ty, tz = S.Vector3.to_elements(vp)
            if type(tx) == 'number' then rx, ry, rz = tx, ty, tz end
        end
    end

    local id = rec.next_id
    rec.next_id = id + 1
    local entry = {
        u = u, id = id, hash = hash, is_diver = is_diver, is_local = is_local,
        is_proj = (is_proj == true), still_since = nil,
        rx = rx, ry = ry, rz = rz,
        nodes = rig.nodes, n_pos = rig.n_pos, max_node = rig.max_node or 1,
        dist2 = 0, attach_seen = {}
    }
    rec.tracked[u] = entry
    rec.tracked_list[#rec.tracked_list + 1] = entry
    write_line(fmt('SPAWN|%.3f|%d|%s|%d|%d', t_rel, id, hash, is_diver and 1 or 0, is_local and 1 or 0))
end

-- ============================================================================
-- SECTION 6: TIME-SLICED STATIC MAP SNAPSHOT (World.levels + World.units)
-- ============================================================================
local function start_static_snapshot(w)
    local world_api = S.World
    if not world_api then return end
    local lvls = {}
    if type(world_api.levels) == 'function' then
        local ok_l, res = pcall(world_api.levels, w)
        if ok_l and type(res) == 'table' then lvls = res end
    end
    rec.static_job = { w = w, levels = lvls, li = 1, units = nil, ui = 1, did_world = false, seen = {}, count = 0 }
end

local function step_static_snapshot()
    local job = rec.static_job
    if not job then return end
    local unit_api, lvl_api, world_api = S.Unit, S.Level, S.World
    local m4_api, v3_api, q_api = S.Matrix4x4, S.Vector3, S.Quaternion
    local has_nsg = type(unit_api.num_scene_graph_items) == 'function'
    local has_ncam = type(unit_api.num_cameras) == 'function'
    local has_node_fn = (type(unit_api.has_node) == 'function') and unit_api.has_node or nil
    local has_wpose = type(unit_api.world_pose) == 'function'
    local has_lscale = type(unit_api.local_scale) == 'function'
    local has_mscale = (m4_api and type(m4_api.scale) == 'function')
    local limit = rec.static_batch or STATIC_PER_FRAME
    local processed = 0
    local out_buf = {}

    while processed < limit do
        if not job.units then
            if job.li <= #job.levels then
                local ok_u, lu = pcall(lvl_api.units, job.levels[job.li])
                job.units = (ok_u and type(lu) == 'table') and lu or {}
                job.ui = 1
            elseif not job.did_world and job.w and type(world_api.units) == 'function' then
                job.did_world = true
                local ok_wu, wu = pcall(world_api.units, job.w)
                job.units = (ok_wu and type(wu) == 'table') and wu or {}
                job.ui = 1
                -- Isolate the World.units allocation to its own frame before scanning props.
                break
            else
                break
            end
        end
        local lu = job.units
        local tc = temp_count_fn and temp_count_fn() or nil
        while job.ui <= #lu and processed < limit do
            local u = lu[job.ui]
            job.ui = job.ui + 1
            processed = processed + 1
            if not job.seen[u] and not rec.attached_units[u] then
                job.seen[u] = true
                local ok_a, alive = pcall(unit_api.alive, u)
                if ok_a and alive then
                    local ok_nm, nm = pcall(unit_api.num_meshes, u)
                    if ok_nm and type(nm) == 'number' and nm > 0 then
                        local has_cam = false
                        if has_ncam then
                            local ok_nc, nc = pcall(unit_api.num_cameras, u)
                            if ok_nc and type(nc) == 'number' and nc > 0 then has_cam = true end
                        end
                        local root_ok = true
                        if has_nsg then
                            local ok_sg, nsg = pcall(unit_api.num_scene_graph_items, u)
                            root_ok = ok_sg and type(nsg) == 'number' and nsg >= 1
                        end
                        if not has_cam and root_ok then
                            local any_vis = true
                            if S.Mesh and type(unit_api.mesh) == 'function' and type(S.Mesh.visibility) == 'function' then
                                any_vis = false
                                for mi = 1, nm do
                                    local ok_m, m = pcall(unit_api.mesh, u, mi)
                                    if ok_m and m then
                                        local ok_v, v = pcall(S.Mesh.visibility, m)
                                        if ok_v and v == true then any_vis = true; break end
                                    end
                                end
                            end
                            if any_vis then
                                local ok_sm, has_sm = pcall(unit_api.has_animation_state_machine, u)
                                if not (ok_sm and has_sm) then
                                    local is_diver_gear = false
                                    if has_node_fn then
                                        local ok1, h1 = pcall(has_node_fn, u, 'hips')
                                        if ok1 and h1 then
                                            is_diver_gear = true
                                        else
                                            local ok2, h2 = pcall(has_node_fn, u, 'spine1')
                                            if ok2 and h2 then
                                                is_diver_gear = true
                                            else
                                                local ok3, h3 = pcall(has_node_fn, u, 'cape1')
                                                if ok3 and h3 then is_diver_gear = true end
                                            end
                                        end
                                    end
                                    if not is_diver_gear then
                                        local ok_dn, dn = pcall(unit_api.debug_name, u)
                                        local hex = type(dn) == 'string' and dn:match('#ID%[(%x+)%]') or nil
                                        local hex_l = hex and lower(hex) or nil
                                        if hex_l and not BAD_HASHES[hex_l] and not IGNORE_STATIC_HASHES[hex_l] then
                                            -- Use Unit.box only for size filtering (drop dust/scope markers and 6km domes).
                                            local ok_bx, _, hext = pcall(unit_api.box, u)
                                            if ok_bx and hext then
                                                local ex, ey, ez = v3_api.to_elements(hext)
                                                if type(ex) == 'number' and (ex + ey + ez) > 0.25 and max(ex, ey, ez) < 2000 then
                                                    local ok_p, vp = pcall(unit_api.world_position, u, 1)
                                                    local ok_r, qr = pcall(unit_api.world_rotation, u, 1)
                                                    if ok_p and vp and ok_r and qr then
                                                        local x, y, z = v3_api.to_elements(vp)
                                                        local qx, qy, qz, qw = q_api.to_elements(qr)
                                                        local near_enemy_part = false
                                                        if job.did_world and type(x) == 'number' and (ex + ey + ez) < 4.0 then
                                                            -- Skip small world units near a tracked enemy so sub-units do not freeze in STATIC.
                                                            local tl = rec.tracked_list
                                                            for ei = 1, #tl do
                                                                local e = tl[ei]
                                                                if not e.is_diver and not e.is_proj and e.rx
                                                                    and abs(x - e.rx) < 1.5 and abs(y - e.ry) < 1.5
                                                                    and (z - e.rz) > -0.5 and (z - e.rz) < 3.5 then
                                                                    near_enemy_part = true
                                                                    break
                                                                end
                                                            end
                                                        end
                                                        if not near_enemy_part and type(x) == 'number' and type(qx) == 'number' then
                                                            local sx, sy, sz = 1, 1, 1
                                                            local got_s = false
                                                            if has_wpose and has_mscale then
                                                                local ok_wp, wp = pcall(unit_api.world_pose, u, 1)
                                                                if ok_wp and wp then
                                                                    local ok_sc, sv = pcall(m4_api.scale, wp)
                                                                    if ok_sc and sv then
                                                                        local tx, ty, tz = v3_api.to_elements(sv)
                                                                        if type(tx) == 'number' then sx, sy, sz = tx, ty, tz; got_s = true end
                                                                    end
                                                                end
                                                            end
                                                            if not got_s and has_lscale then
                                                                local ok_ls, sv = pcall(unit_api.local_scale, u, 1)
                                                                if ok_ls and sv then
                                                                    local tx, ty, tz = v3_api.to_elements(sv)
                                                                    if type(tx) == 'number' then sx, sy, sz = tx, ty, tz end
                                                                end
                                                            end
                                                            job.count = job.count + 1
                                                            if math_.abs(sx - 1) > 0.005 or math_.abs(sy - 1) > 0.005 or math_.abs(sz - 1) > 0.005 then
                                                                out_buf[#out_buf + 1] = fmt(
                                                                    '%s,%.2f,%.2f,%.2f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f',
                                                                    hex_l, x, y, z, qx, qy, qz, qw, sx, sy, sz)
                                                            else
                                                                out_buf[#out_buf + 1] = fmt(
                                                                    '%s,%.2f,%.2f,%.2f,%.3f,%.3f,%.3f,%.3f',
                                                                    hex_l, x, y, z, qx, qy, qz, qw)
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
            if tc then set_temp_count_fn(tc) end
        end
        if job.ui > #lu then
            if job.li <= #job.levels then
                job.li = job.li + 1
            end
            job.units = nil
        end
    end

    if #out_buf > 0 then
        write_line('STATIC|' .. concat(out_buf, ';'))
        rec.static_done = job.count
    end
    if job.li > #job.levels and job.did_world and not job.units then
        rec.static_job = nil
    end
    return processed
end

-- ============================================================================
-- SECTION 7: CHARACTER DISCOVERY & 15 HZ TELEMETRY TICK
-- ============================================================================
local function by_dist2(a, b) return a.dist2 < b.dist2 end

local function has_root_node(unit_api, u)
    if type(unit_api.num_scene_graph_items) ~= 'function' then return true end
    local ok, n = pcall(unit_api.num_scene_graph_items, u)
    return ok and type(n) == 'number' and n >= 1
end

local function refresh_divers(w, cx, cy, cz, t_rel)
    local world_api, id64_api, unit_api, v3_api = S.World, S.IdString64, S.Unit, S.Vector3
    local active_divers = {}
    local ok_id, h64 = pcall(id64_api.from_hex, DIVER_HASH)
    if ok_id and h64 then
        local ok_d, divers = pcall(world_api.units_by_resource, w, h64)
        if ok_d and type(divers) == 'table' then
            local best_u, best_d2 = nil, 1e12
            if cx then
                for i = 1, #divers do
                    local u = divers[i]
                    if unit_api.alive(u) and has_root_node(unit_api, u) then
                        local v = unit_api.world_position(u, 1)
                        if v then
                            local x, y, z = v3_api.to_elements(v)
                            if type(x) == 'number' then
                                local d2 = (x - cx)^2 + (y - cy)^2 + (z - cz)^2
                                if d2 < best_d2 then best_d2 = d2; best_u = u end
                            end
                        end
                    end
                end
            end
            for i = 1, #divers do
                local u = divers[i]
                if unit_api.alive(u) and has_root_node(unit_api, u) then
                    track_unit(u, DIVER_HASH, true, u == best_u, t_rel)
                    local de = rec.tracked[u]
                    local vp = unit_api.world_position(u, 1)
                    if de and vp then
                        local dx, dy, dz = v3_api.to_elements(vp)
                        if type(dx) == 'number' then
                            active_divers[#active_divers + 1] = { u = u, entry = de, x = dx, y = dy, z = dz }
                        end
                    end
                end
            end
        end
    end
    rec.active_divers = active_divers
    return active_divers
end

local function start_discovery_sweep(w, cx, cy, cz, t_rel)
    refresh_divers(w, cx, cy, cz, t_rel)
    if rec.seen_static_n > 40000 then
        rec.seen_static = {}
        rec.seen_static_n = 0
    end
    local ok_all, all_units = pcall(S.World.units, w)
    if not (ok_all and type(all_units) == 'table') then return end
    rec.scan_job = { units = all_units, ui = 1, anim_cands = {} }
end

local DIVER_PROBE_NODES = { 'hips', 'spine1', 'head', 'cape1', 'r_hand' }
local ENEMY_PROBE_NODES = { 'root', 'boss', 'pelvis', 'hips', 'turret', 'chest', 'chassi', 'spine1', 'head', 'cabin', 'body', 'weapon', 'backpack' }

local function step_discovery_sweep(w, cx, cy, cz, now)
    local job = rec.scan_job
    if not job then
        if now >= rec.next_scan then
            start_discovery_sweep(w, cx, cy, cz, now - rec.start_t)
        end
        return 0
    end

    local unit_api, v3_api = S.Unit, S.Vector3
    local has_vis_api = (S.Mesh and type(unit_api.mesh) == 'function' and type(S.Mesh.visibility) == 'function')
    local has_node_api = (type(unit_api.has_node) == 'function')
    local has_nsg_api = (type(unit_api.num_scene_graph_items) == 'function')
    local alive_fn = unit_api.alive
    local sm_fn = unit_api.has_animation_state_machine
    local wpos_fn = unit_api.world_position
    local v3_elems = v3_api.to_elements
    local track_r2 = TRACK_RADIUS * TRACK_RADIUS
    local divers = rec.active_divers
    for di = 1, #divers do
        local dd = divers[di]
        local ok_da, dalive = pcall(alive_fn, dd.u)
        if ok_da and dalive then
            local ok_dp, dvp = pcall(wpos_fn, dd.u, 1)
            if ok_dp and dvp then
                local dx, dy, dz = v3_elems(dvp)
                if type(dx) == 'number' then dd.x, dd.y, dd.z = dx, dy, dz end
            end
        end
    end
    local units = job.units
    local n_units = #units
    local limit = rec.scan_batch or SCAN_PER_FRAME
    local start_ui = job.ui
    local stop_i = min(n_units, start_ui + limit - 1)
    local tc = temp_count_fn and temp_count_fn() or nil

    for i = job.ui, stop_i do
        local u = units[i]
        if not rec.tracked[u] and not rec.attached_units[u] and not rec.seen_static[u] then
            local ok_a, alive = pcall(alive_fn, u)
            if ok_a and alive and has_root_node(unit_api, u) then
                local ok_sm, has_sm = pcall(sm_fn, u)
                if ok_sm and has_sm then
                    local ok_dn, dn = pcall(unit_api.debug_name, u)
                    local hex = type(dn) == 'string' and dn:match('#ID%[(%x+)%]') or nil
                    local hex_l = hex and lower(hex) or nil
                    if not hex_l or hex_l == DIVER_HASH or BAD_HASHES[hex_l] or IGNORE_ANIM_HASHES[hex_l] then
                        if hex_l and (BAD_HASHES[hex_l] or IGNORE_ANIM_HASHES[hex_l]) then
                            rec.seen_static[u] = true
                            rec.seen_static_n = rec.seen_static_n + 1
                        end
                    else
                        local d2 = 1e18
                        local ok_p, vp = pcall(wpos_fn, u, 1)
                        if ok_p and vp then
                            local ux, uy, uz = v3_elems(vp)
                            if type(ux) == 'number' then
                                if #divers > 0 then
                                    for di = 1, #divers do
                                        local dd = divers[di]
                                        local dd2 = (ux - dd.x)^2 + (uy - dd.y)^2 + (uz - dd.z)^2
                                        if dd2 < d2 then d2 = dd2 end
                                    end
                                elseif cx then
                                    d2 = (ux - cx)^2 + (uy - cy)^2 + (uz - cz)^2
                                else
                                    d2 = 0
                                end
                            end
                        end
                        if d2 <= track_r2 then
                            local ok_nm, nm = pcall(unit_api.num_meshes, u)
                            if ok_nm and type(nm) == 'number' and nm > 0 then
                                local any_vis = true
                                if has_vis_api then
                                    any_vis = false
                                    for mi = 1, nm do
                                        local ok_m, m = pcall(unit_api.mesh, u, mi)
                                        if ok_m and m then
                                            local ok_v, v = pcall(S.Mesh.visibility, m)
                                            if ok_v and v == true then any_vis = true; break end
                                        end
                                    end
                                end
                                if any_vis then
                                    job.anim_cands[#job.anim_cands + 1] = { u = u, hash = hex_l, dist2 = d2 }
                                end
                            end
                        end
                    end
                elseif #divers > 0 then
                    local ok_p, vp = pcall(wpos_fn, u, 1)
                    if ok_p and vp then
                        local ux, uy, uz = v3_elems(vp)
                        if type(ux) == 'number' then
                            local best_d, best_d2 = nil, 1e18
                            for di = 1, #divers do
                                local d = divers[di]
                                local d2 = (ux - d.x)^2 + (uy - d.y)^2 + (uz - d.z)^2
                                if d2 < best_d2 then
                                    best_d2 = d2
                                    best_d = d
                                end
                            end
                            local attached = false
                            local tracked_as_proj = false
                            local box_sum = nil
                            if best_d2 <= 0.0225 and best_d then
                                local nsg_ok = true
                                if has_nsg_api then
                                    local ok_sg, nsg = pcall(unit_api.num_scene_graph_items, u)
                                    nsg_ok = (ok_sg and type(nsg) == 'number' and nsg >= 4)
                                end
                                if nsg_ok then
                                    local ok_nm, nm = pcall(unit_api.num_meshes, u)
                                    if ok_nm and type(nm) == 'number' and nm > 0 then
                                        local any_vis = true
                                        if has_vis_api then
                                            any_vis = false
                                            for mi = 1, nm do
                                                local ok_m, m = pcall(unit_api.mesh, u, mi)
                                                if ok_m and m then
                                                    local ok_v, v = pcall(S.Mesh.visibility, m)
                                                    if ok_v and v == true then any_vis = true; break end
                                                end
                                            end
                                        end
                                        if any_vis and has_node_api then
                                            local shares_bone = false
                                            for bi = 1, #DIVER_PROBE_NODES do
                                                local ok_hn, has_n = pcall(unit_api.has_node, u, DIVER_PROBE_NODES[bi])
                                                if ok_hn and has_n == true then
                                                    shares_bone = true
                                                    break
                                                end
                                            end
                                            if shares_bone then
                                                local ok_dn, dn = pcall(unit_api.debug_name, u)
                                                local hex = type(dn) == 'string' and dn:match('#ID%[(%x+)%]') or nil
                                                local hex_l = hex and lower(hex) or nil
                                                if hex_l and not BAD_HASHES[hex_l] and not IGNORE_STATIC_HASHES[hex_l] then
                                                    rec.attached_units[u] = true
                                                    attached = true
                                                    -- Skip undergarment dismemberment gib units attached to live Helldivers.
                                                    local has_gibs = false
                                                    if S.IdString64 and S.Mesh and S.Material
                                                        and type(S.Material.id64) == 'function'
                                                        and type(S.Mesh.num_materials) == 'function'
                                                        and type(S.Mesh.material) == 'function'
                                                        and type(S.IdString64.to_hex) == 'function' then
                                                        for mi = 1, nm do
                                                            local ok_m, m = pcall(unit_api.mesh, u, mi)
                                                            if ok_m and m then
                                                                local ok_mc, mc = pcall(S.Mesh.num_materials, m)
                                                                if ok_mc and type(mc) == 'number' then
                                                                    for ki = 1, mc do
                                                                        local ok_mt, mat = pcall(S.Mesh.material, m, ki)
                                                                        if ok_mt and mat then
                                                                            local ok_id, mid = pcall(S.Material.id64, mat)
                                                                            if ok_id and mid then
                                                                                local ok_hx, hs = pcall(S.IdString64.to_hex, mid)
                                                                                if ok_hx and type(hs) == 'string' and lower(hs) == DIVER_GIBS_MAT_HASH then
                                                                                    has_gibs = true
                                                                                    break
                                                                                end
                                                                            end
                                                                        end
                                                                    end
                                                                end
                                                            end
                                                            if has_gibs then break end
                                                        end
                                                    end
                                                    if not has_gibs and not best_d.entry.attach_seen[hex_l] then
                                                        best_d.entry.attach_seen[hex_l] = true
                                                        write_line(fmt('ATTACH|%d|%s', best_d.entry.id, hex_l))
                                                    elseif has_gibs then
                                                        best_d.entry.attach_seen[hex_l] = true
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            elseif best_d2 <= track_r2 then
                                local ok_nm, nm = pcall(unit_api.num_meshes, u)
                                if ok_nm and type(nm) == 'number' and nm > 0 then
                                    local any_vis = true
                                    if has_vis_api then
                                        any_vis = false
                                        for mi = 1, nm do
                                            local ok_m, m = pcall(unit_api.mesh, u, mi)
                                            if ok_m and m then
                                                local ok_v, v = pcall(S.Mesh.visibility, m)
                                                if ok_v and v == true then any_vis = true; break end
                                            end
                                        end
                                    end
                                    if any_vis then
                                        local ok_bx, _, hext = pcall(unit_api.box, u)
                                        if ok_bx and hext then
                                            local ex, ey, ez = v3_elems(hext)
                                            if type(ex) == 'number' then box_sum = ex + ey + ez end
                                        end
                                        local nsg_ok = true
                                        if has_nsg_api then
                                            local ok_sg, nsg = pcall(unit_api.num_scene_graph_items, u)
                                            nsg_ok = (ok_sg and type(nsg) == 'number' and nsg >= 2)
                                        end
                                        if nsg_ok then
                                            local tl = rec.tracked_list
                                            for ei = 1, #tl do
                                                local e = tl[ei]
                                                if not e.is_diver and not e.is_proj and e.rx and #e.nodes >= 4
                                                    and abs(ux - e.rx) < 0.85 and abs(uy - e.ry) < 0.85
                                                    and (uz - e.rz) > -0.5 and (uz - e.rz) < 3.2 then
                                                    local shares_bone = false
                                                    if has_node_api then
                                                        for bi = 1, #ENEMY_PROBE_NODES do
                                                            local ok_hn, has_n = pcall(unit_api.has_node, u, ENEMY_PROBE_NODES[bi])
                                                            if ok_hn and has_n == true then
                                                                shares_bone = true
                                                                break
                                                            end
                                                        end
                                                    end
                                                    -- Match small sub-units near an enemy even if bone names differ.
                                                    local small_coloc = (not shares_bone) and (box_sum ~= nil and box_sum < 3.0)
                                                        and abs(ux - e.rx) < 0.6 and abs(uy - e.ry) < 0.6
                                                        and (uz - e.rz) > -0.2 and (uz - e.rz) < 2.6
                                                    if shares_bone or small_coloc then
                                                        local ok_dn, dn = pcall(unit_api.debug_name, u)
                                                        local hex = type(dn) == 'string' and dn:match('#ID%[(%x+)%]') or nil
                                                        local hex_l = hex and lower(hex) or nil
                                                        if hex_l and not BAD_HASHES[hex_l] and not IGNORE_STATIC_HASHES[hex_l] then
                                                            rec.attached_units[u] = true
                                                            attached = true
                                                            if not e.attach_seen[hex_l] then
                                                                e.attach_seen[hex_l] = true
                                                                local ox, oy, oz = 0, 0, 0
                                                                local m4_api = S.Matrix4x4
                                                                if m4_api and type(m4_api.inverse) == 'function'
                                                                    and type(m4_api.transform) == 'function'
                                                                    and type(unit_api.world_pose) == 'function' then
                                                                    local ok_ea, ealive = pcall(alive_fn, e.u)
                                                                    if ok_ea and ealive then
                                                                        local ok_ep, epose = pcall(unit_api.world_pose, e.u, 1)
                                                                        if ok_ep and epose then
                                                                            local ok_inv, pinv = pcall(m4_api.inverse, epose)
                                                                            if ok_inv and pinv then
                                                                                local ok_lp, lp = pcall(m4_api.transform, pinv, vp)
                                                                                if ok_lp and lp then
                                                                                    local tx, ty, tz = v3_elems(lp)
                                                                                    if type(tx) == 'number' then ox, oy, oz = tx, ty, tz end
                                                                                end
                                                                            end
                                                                        end
                                                                    end
                                                                end
                                                                if (abs(ox) + abs(oy) + abs(oz)) > 0.05 then
                                                                    write_line(fmt('ATTACH|%d|%s|%.3f,%.3f,%.3f', e.id, hex_l, ox, oy, oz))
                                                                else
                                                                    write_line(fmt('ATTACH|%d|%s', e.id, hex_l))
                                                                end
                                                            end
                                                            break
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                        if not attached and rec.first_scan_done and best_d2 <= 10000.0 then
                                            if box_sum and box_sum > 0.12 and box_sum < 2.2 then
                                                local ok_dn, dn = pcall(unit_api.debug_name, u)
                                                local hex = type(dn) == 'string' and dn:match('#ID%[(%x+)%]') or nil
                                                local hex_l = hex and lower(hex) or nil
                                                if hex_l and not BAD_HASHES[hex_l] and not IGNORE_STATIC_HASHES[hex_l] then
                                                    local pw = rec.proj_watch[u]
                                                    if not pw then
                                                        -- Wait one sweep so stationary props are not tracked as projectiles.
                                                        rec.proj_watch[u] = { x = ux, y = uy, z = uz }
                                                    else
                                                        rec.proj_watch[u] = nil
                                                        if (abs(ux - pw.x) + abs(uy - pw.y) + abs(uz - pw.z)) > 0.05 then
                                                            track_unit(u, hex_l, false, false, now - rec.start_t, true)
                                                            rec.proj_count = rec.proj_count + 1
                                                            tracked_as_proj = true
                                                        else
                                                            rec.seen_static[u] = true
                                                            rec.seen_static_n = rec.seen_static_n + 1
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                            -- Do not mark small units static until this sweep adds new enemy parents.
                            if best_d2 > 4.0 and not attached and not tracked_as_proj
                                and not rec.seen_static[u] and not rec.proj_watch[u]
                                and rec.first_scan_done and (#job.anim_cands == 0 or (box_sum ~= nil and box_sum >= 3.0)) then
                                rec.seen_static[u] = true
                                rec.seen_static_n = rec.seen_static_n + 1
                            end
                        end
                    end
                end
            end
        end
        if tc then set_temp_count_fn(tc) end
    end

    job.ui = stop_i + 1
    if job.ui > n_units then
        rec.scan_job = nil
        rec.first_scan_done = true
        rec.next_scan = now + SCAN_INTERVAL
        local cands = job.anim_cands
        if #cands > 0 then
            sort(cands, by_dist2)
            local cur_t = now - rec.start_t
            for i = 1, #cands do
                local c = cands[i]
                local ok_a, alive = pcall(alive_fn, c.u)
                if ok_a and alive then
                    track_unit(c.u, c.hash, false, false, cur_t)
                end
            end
        end
    end
    return max(0, stop_i - start_ui + 1)
end

local function make_arr(n)
    local sc = S.Script
    if sc and type(sc.new_array) == 'function' then
        local ok, a = pcall(sc.new_array, n)
        if ok and type(a) == 'table' then return a end
    end
    return {}
end

-- Persistent scratch arrays reused across 15 Hz ticks to avoid Lua GC churn.
local SCR = {
    cand = make_arr(512),
    diver_pos = make_arr(8),
    list_a = make_arr(512),
    list_b = make_arr(512),
    u_parts = make_arr(512),
    b_parts = make_arr(1024),
    rot_f = make_arr(1024),
    bytes = make_arr(32),
}
local Q16_Z = '\0\0'
local Q16_MIN = char(1, 128)
local Q16_MAX = char(255, 127)
local Q16_LUT, U16_LUT = nil, nil

local function ensure_luts()
    if Q16_LUT then return Q16_LUT, U16_LUT end
    local q = make_arr(65535)
    for idx = 1, 65535 do
        local n = idx - 32768
        local u = (n < 0) and (n + 65536) or n
        local lo = u % 256
        q[idx] = char(lo, (u - lo) / 256)
    end
    local u16 = make_arr(1025)
    for i = 0, 1024 do
        local lo = i % 256
        u16[i] = char(lo, (i - lo) / 256)
    end
    Q16_LUT, U16_LUT = q, u16
    return q, u16
end

local BONE_PROF_SAMPLES = 30
local KEYFRAME_INTERVAL = 30

local function trim_tail(t, n)
    for k = n + 1, #t do
        t[k] = nil
    end
end

local function pack_u32(v)
    v = floor(v)
    if v < 0 then v = 0 end
    local b0 = v % 256; v = (v - b0) / 256
    local b1 = v % 256; v = (v - b1) / 256
    local b2 = v % 256; local b3 = ((v - b2) / 256) % 256
    return char(b0, b1, b2, b3)
end

local function put_root_bytes(buf, off, uid, uflags, rx, ry, rz, qx, qy, qz, qw)
    local u = floor(uid)
    if u < 0 then u = 0 end
    local b0 = u % 256; u = (u - b0) / 256
    local b1 = u % 256; u = (u - b1) / 256
    local b2 = u % 256; local b3 = ((u - b2) / 256) % 256
    buf[off + 1], buf[off + 2], buf[off + 3], buf[off + 4] = b0, b1, b2, b3
    buf[off + 5] = uflags

    local vx = rx * 1000.0
    if vx ~= vx then vx = 0 else vx = floor(vx + 0.5) end
    if vx > 2147483647 then vx = 2147483647 elseif vx < -2147483647 then vx = -2147483647 end
    if vx < 0 then vx = vx + 4294967296 end
    b0 = vx % 256; vx = (vx - b0) / 256
    b1 = vx % 256; vx = (vx - b1) / 256
    b2 = vx % 256; b3 = ((vx - b2) / 256) % 256
    buf[off + 6], buf[off + 7], buf[off + 8], buf[off + 9] = b0, b1, b2, b3

    local vy = ry * 1000.0
    if vy ~= vy then vy = 0 else vy = floor(vy + 0.5) end
    if vy > 2147483647 then vy = 2147483647 elseif vy < -2147483647 then vy = -2147483647 end
    if vy < 0 then vy = vy + 4294967296 end
    b0 = vy % 256; vy = (vy - b0) / 256
    b1 = vy % 256; vy = (vy - b1) / 256
    b2 = vy % 256; b3 = ((vy - b2) / 256) % 256
    buf[off + 10], buf[off + 11], buf[off + 12], buf[off + 13] = b0, b1, b2, b3

    local vz = rz * 1000.0
    if vz ~= vz then vz = 0 else vz = floor(vz + 0.5) end
    if vz > 2147483647 then vz = 2147483647 elseif vz < -2147483647 then vz = -2147483647 end
    if vz < 0 then vz = vz + 4294967296 end
    b0 = vz % 256; vz = (vz - b0) / 256
    b1 = vz % 256; vz = (vz - b1) / 256
    b2 = vz % 256; b3 = ((vz - b2) / 256) % 256
    buf[off + 14], buf[off + 15], buf[off + 16], buf[off + 17] = b0, b1, b2, b3

    -- Normalize sign so qw >= 0, then pack smallest-3 (qx, qy, qz) as int16.
    if qw < 0 then qx, qy, qz = -qx, -qy, -qz end
    local nx = (qx ~= qx) and 0 or floor(qx * 32767.0 + 0.5)
    if nx > 32767 then nx = 32767 elseif nx < -32767 then nx = -32767 end
    if nx < 0 then nx = nx + 65536 end
    local ny = (qy ~= qy) and 0 or floor(qy * 32767.0 + 0.5)
    if ny > 32767 then ny = 32767 elseif ny < -32767 then ny = -32767 end
    if ny < 0 then ny = ny + 65536 end
    local nz = (qz ~= qz) and 0 or floor(qz * 32767.0 + 0.5)
    if nz > 32767 then nz = 32767 elseif nz < -32767 then nz = -32767 end
    if nz < 0 then nz = nz + 65536 end
    local xlo = nx % 256; local ylo = ny % 256; local zlo = nz % 256
    buf[off + 18], buf[off + 19] = xlo, (nx - xlo) / 256
    buf[off + 20], buf[off + 21] = ylo, (ny - ylo) / 256
    buf[off + 22], buf[off + 23] = zlo, (nz - zlo) / 256
    return off + 23
end

local function pack_root_bin(uid, uflags, rx, ry, rz, qx, qy, qz, qw)
    local buf = SCR.bytes
    put_root_bytes(buf, 0, uid, uflags, rx, ry, rz, qx, qy, qz, qw)
    return char(unpack(buf, 1, 23))
end

local function rebuild_prof_indices(prof, n_nodes)
    local aidx = {}
    for j = 1, n_nodes do
        if prof.moved[j] then
            aidx[#aidx + 1] = j
        end
    end
    local canaries = {}
    local na = #aidx
    if na >= 1 then canaries[1] = aidx[1] end
    if na >= 3 then canaries[#canaries + 1] = aidx[floor((na + 1) * 0.5)] end
    if na >= 2 and aidx[na] ~= canaries[#canaries] then canaries[#canaries + 1] = aidx[na] end
    prof.active_idx = aidx
    prof.canaries = canaries
    -- Bump version so sleeping units with stale canary arrays wake up cleanly.
    prof.ver = (prof.ver or 0) + 1
end

local function write_unit_bones(e, u, lpos_fn, lrot_fn, v3_elems, q_elems, rf, is_kf, t_rel)
    local nodes = e.nodes
    local n_nodes = #nodes
    local n_pos = e.n_pos or 0
    local bp = SCR.b_parts
    local q16, u16 = ensure_luts()

    local prof = nil
    if not e.is_diver and e.hash then
        local bp_map = rec.bone_prof
        prof = bp_map[e.hash]
        if not prof then
            prof = { n_nodes = n_nodes, samples = 0, locked = false, moved = {}, active_idx = nil }
            bp_map[e.hash] = prof
        elseif prof.locked and prof.n_nodes == n_nodes and e.bone_init and t_rel and t_rel >= (prof.next_recheck or 0) then
            prof.next_recheck = t_rel + BONE_RECHECK_INTERVAL
            -- Promote any previously static joint that started moving after initial rig lock.
            local bref_rc = e.bone_init
            local added = false
            local r_tc = temp_count_fn and temp_count_fn() or nil
            for j = 1, n_nodes do
                if not prof.moved[j] then
                    local lr = lrot_fn(u, nodes[j])
                    if lr then
                        local bqx, bqy, bqz, bqw = q_elems(lr)
                        if bqx == bqx then
                            local roff = (j - 1) * 4
                            local d = abs(bqx - bref_rc[roff + 1]) + abs(bqy - bref_rc[roff + 2])
                                + abs(bqz - bref_rc[roff + 3]) + abs(bqw - bref_rc[roff + 4])
                            if d > 0.005 then
                                prof.moved[j] = true
                                added = true
                            end
                        end
                    end
                end
            end
            if r_tc then set_temp_count_fn(r_tc) end
            if added then
                rebuild_prof_indices(prof, n_nodes)
            end
        end
    end

    local use_delta = (not is_kf) and (e.has_full_kf == true) and prof and prof.locked
        and prof.n_nodes == n_nodes and prof.active_idx and (#prof.active_idx * 8 + 2 < n_nodes * 6)
    bp[1] = pack_root_bin(e.id, use_delta and 4 or 1, e.rx, e.ry, e.rz, e.qx, e.qy, e.qz, e.qw)
    local np = 1

    for j = 1, n_pos do
        local lp = lpos_fn(u, nodes[j])
        local px, py, pz = 0, 0, 0
        if lp then
            local vx, vy, vz = v3_elems(lp)
            if type(vx) == 'number' and vx == vx and abs(vx) < 1e7 then
                px, py, pz = vx, vy, vz
            end
        end
        if j == 1 then
            e.lp1x, e.lp1y, e.lp1z = px, py, pz
        end
        bp[np + 1] = q16[floor(px * 2000.0 + 32768.5)] or (px > 0 and Q16_MAX or (px < 0 and Q16_MIN or Q16_Z))
        bp[np + 2] = q16[floor(py * 2000.0 + 32768.5)] or (py > 0 and Q16_MAX or (py < 0 and Q16_MIN or Q16_Z))
        bp[np + 3] = q16[floor(pz * 2000.0 + 32768.5)] or (pz > 0 and Q16_MAX or (pz < 0 and Q16_MIN or Q16_Z))
        np = np + 3
    end

    local base_rot = np
    local bref = e.bone_init
    local bref_q = e.bone_init_q
    if use_delta then
        local aidx = prof.active_idx
        local n_act = #aidx
        bp[np + 1] = u16[n_act] or char(n_act % 256, floor(n_act / 256))
        np = np + 1
        for ai = 1, n_act do
            local j = aidx[ai]
            local roff = (j - 1) * 4
            local rx, ry, rz, rw
            local lr = lrot_fn(u, nodes[j])
            if lr then
                local bqx, bqy, bqz, bqw = q_elems(lr)
                if bqx == bqx then
                    rx, ry, rz, rw = bqx, bqy, bqz, bqw
                end
            end
            if not rx then
                if bref then
                    rx, ry, rz, rw = bref[roff + 1], bref[roff + 2], bref[roff + 3], bref[roff + 4]
                else
                    rx, ry, rz, rw = 0, 0, 0, 1
                end
            end
            rf[roff + 1] = rx; rf[roff + 2] = ry; rf[roff + 3] = rz; rf[roff + 4] = rw
            local qx, qy, qz = rx, ry, rz
            if rw < 0 then qx, qy, qz = -qx, -qy, -qz end
            bp[np + 1] = u16[j] or char(j % 256, floor(j / 256))
            bp[np + 2] = q16[floor(qx * 32767.0 + 32768.5)] or (qx > 0 and Q16_MAX or (qx < 0 and Q16_MIN or Q16_Z))
            bp[np + 3] = q16[floor(qy * 32767.0 + 32768.5)] or (qy > 0 and Q16_MAX or (qy < 0 and Q16_MIN or Q16_Z))
            bp[np + 4] = q16[floor(qz * 32767.0 + 32768.5)] or (qz > 0 and Q16_MAX or (qz < 0 and Q16_MIN or Q16_Z))
            np = np + 4
        end
        return concat(bp, '', 1, np), false
    end

    if prof and prof.locked and prof.n_nodes == n_nodes and bref_q then
        local n_rot_q = n_nodes * 3
        for k = 1, n_rot_q do
            bp[base_rot + k] = bref_q[k]
        end
        local aidx = prof.active_idx
        for ai = 1, #aidx do
            local j = aidx[ai]
            local roff = (j - 1) * 4
            local rx, ry, rz, rw
            local lr = lrot_fn(u, nodes[j])
            if lr then
                local bqx, bqy, bqz, bqw = q_elems(lr)
                if bqx == bqx then
                    rx, ry, rz, rw = bqx, bqy, bqz, bqw
                    local qx, qy, qz = rx, ry, rz
                    if rw < 0 then qx, qy, qz = -qx, -qy, -qz end
                    local qoff = base_rot + (j - 1) * 3
                    bp[qoff + 1] = q16[floor(qx * 32767.0 + 32768.5)] or (qx > 0 and Q16_MAX or (qx < 0 and Q16_MIN or Q16_Z))
                    bp[qoff + 2] = q16[floor(qy * 32767.0 + 32768.5)] or (qy > 0 and Q16_MAX or (qy < 0 and Q16_MIN or Q16_Z))
                    bp[qoff + 3] = q16[floor(qz * 32767.0 + 32768.5)] or (qz > 0 and Q16_MAX or (qz < 0 and Q16_MIN or Q16_Z))
                end
            end
            if not rx then
                if bref then
                    rx, ry, rz, rw = bref[roff + 1], bref[roff + 2], bref[roff + 3], bref[roff + 4]
                else
                    rx, ry, rz, rw = 0, 0, 0, 1
                end
            end
            rf[roff + 1] = rx; rf[roff + 2] = ry; rf[roff + 3] = rz; rf[roff + 4] = rw
        end
        return concat(bp, '', 1, base_rot + n_rot_q), true
    end

    local init_now = (not bref)
    if init_now then
        bref = make_arr(n_nodes * 4)
        bref_q = make_arr(n_nodes * 3)
        e.bone_init = bref
        e.bone_init_q = bref_q
    end
    for j = 1, n_nodes do
        local rx, ry, rz, rw = 0, 0, 0, 1
        local lr = lrot_fn(u, nodes[j])
        if lr then
            local bqx, bqy, bqz, bqw = q_elems(lr)
            if bqx == bqx then
                rx, ry, rz, rw = bqx, bqy, bqz, bqw
            end
        end
        local off = (j - 1) * 4
        rf[off + 1] = rx; rf[off + 2] = ry; rf[off + 3] = rz; rf[off + 4] = rw
        local qx, qy, qz = rx, ry, rz
        if rw < 0 then qx, qy, qz = -qx, -qy, -qz end
        local sx = q16[floor(qx * 32767.0 + 32768.5)] or (qx > 0 and Q16_MAX or (qx < 0 and Q16_MIN or Q16_Z))
        local sy = q16[floor(qy * 32767.0 + 32768.5)] or (qy > 0 and Q16_MAX or (qy < 0 and Q16_MIN or Q16_Z))
        local sz = q16[floor(qz * 32767.0 + 32768.5)] or (qz > 0 and Q16_MAX or (qz < 0 and Q16_MIN or Q16_Z))
        bp[np + 1], bp[np + 2], bp[np + 3] = sx, sy, sz
        np = np + 3
        if init_now then
            bref[off + 1] = rx; bref[off + 2] = ry; bref[off + 3] = rz; bref[off + 4] = rw
            local qoff = (j - 1) * 3
            bref_q[qoff + 1], bref_q[qoff + 2], bref_q[qoff + 3] = sx, sy, sz
        elseif prof and not prof.locked and prof.n_nodes == n_nodes then
            local d = abs(rx - bref[off + 1]) + abs(ry - bref[off + 2]) + abs(rz - bref[off + 3]) + abs(rw - bref[off + 4])
            if d > 0.002 and not prof.moved[j] then
                prof.moved[j] = true
            end
        end
    end

    -- Lock rigs after sample window, once per tick, even with 0 moved bones.
    if prof and not prof.locked and prof.n_nodes == n_nodes and not init_now then
        if prof.last_tick ~= rec.ticks then
            prof.last_tick = rec.ticks
            prof.samples = prof.samples + 1
            if prof.samples >= BONE_PROF_SAMPLES then
                rebuild_prof_indices(prof, n_nodes)
                prof.locked = true
                prof.next_recheck = (t_rel or 0) + BONE_RECHECK_INTERVAL
            end
        end
    end
    return concat(bp, '', 1, np), true
end

local function start_tick_job(w, now, cx, cy, cz, fx, fy, fz)
    local t0 = clock()
    local t_rel = now - rec.start_t
    local unit_api, v3_api, q_api = S.Unit, S.Vector3, S.Quaternion
    local alive_fn = unit_api.alive
    local nsg_fn = unit_api.num_scene_graph_items
    local wpos_fn = unit_api.world_position
    local wrot_fn = unit_api.world_rotation
    local v3_elems = v3_api.to_elements
    local q_elems = q_api.to_elements
    local has_nsg_fn = (type(nsg_fn) == 'function')
    local release_r2 = RELEASE_RADIUS * RELEASE_RADIUS

    -- Pass 1: Read transforms for tracked units and gather active diver positions.
    local src_list = rec.tracked_list
    local cand_list = SCR.cand
    local diver_pos = SCR.diver_pos
    local n_cand = 0
    local n_div = 0
    local tc = temp_count_fn and temp_count_fn() or nil
    for i = 1, #src_list do
        local e = src_list[i]
        local ok_a, alive = pcall(alive_fn, e.u)
        local nsg = 999999
        if ok_a and alive and has_nsg_fn then
            local ok_nsg, n = pcall(nsg_fn, e.u)
            nsg = (ok_nsg and type(n) == 'number') and n or 0
        end
        if ok_a and alive and nsg >= 1 then
            local ok_p, vp = pcall(wpos_fn, e.u, 1)
            local ok_r, qr = pcall(wrot_fn, e.u, 1)
            if ok_p and vp and ok_r and qr then
                local rx, ry, rz = v3_elems(vp)
                local qx, qy, qz, qw = q_elems(qr)
                if type(rx) == 'number' and type(qx) == 'number' and rx == rx and qx == qx then
                    e.rx, e.ry, e.rz = rx, ry, rz
                    e.qx, e.qy, e.qz, e.qw = qx, qy, qz, qw
                    e.can_bones = (nsg >= (e.max_node or 1))
                    e.want_bones = (e.is_diver and e.can_bones)
                    if e.is_diver then
                        local dp = e._dpos
                        if not dp then
                            dp = { u = e.u, entry = e }
                            e._dpos = dp
                        end
                        dp.x, dp.y, dp.z = rx, ry, rz
                        n_div = n_div + 1
                        diver_pos[n_div] = dp
                    end
                end
                n_cand = n_cand + 1
                cand_list[n_cand] = e
            else
                rec.tracked[e.u] = nil
                write_line(fmt('END|%.3f|%d', t_rel, e.id))
            end
        else
            rec.tracked[e.u] = nil
            write_line(fmt('END|%.3f|%d', t_rel, e.id))
        end
        if tc then set_temp_count_fn(tc) end
    end
    trim_tail(cand_list, n_cand)
    trim_tail(diver_pos, n_div)
    if n_div > 0 then
        rec.active_divers = diver_pos
    end

    -- Pass 2: Measure diver-bubble distance, release far non-diver units, and rank enemies for bones.
    -- Ping-pong between two backing arrays so track_unit appends never alias next tick's read.
    local alive_list = (src_list == SCR.list_a) and SCR.list_b or SCR.list_a
    local n_alive = 0
    local live_proj = 0
    for i = 1, n_cand do
        local e = cand_list[i]
        local d2 = 0
        if e.rx then
            if n_div > 0 then
                d2 = 1e18
                for di = 1, n_div do
                    local dd = diver_pos[di]
                    local dd2 = (e.rx - dd.x)^2 + (e.ry - dd.y)^2 + (e.rz - dd.z)^2
                    if dd2 < d2 then d2 = dd2 end
                end
            elseif cx then
                d2 = (e.rx - cx)^2 + (e.ry - cy)^2 + (e.rz - cz)^2
            end
        end
        e.dist2 = d2
        local drop_proj = false
        if e.is_proj and e.rx then
            local moved = e.last_px and (abs(e.rx - e.last_px) + abs(e.ry - e.last_py) + abs(e.rz - e.last_pz)) or 1.0
            e.last_px, e.last_py, e.last_pz = e.rx, e.ry, e.rz
            if moved < 0.02 then
                if not e.still_since then e.still_since = t_rel end
            else
                e.still_since = nil
            end
            if e.still_since and (t_rel - e.still_since) > 4.0 then drop_proj = true end
        end
        if drop_proj or (not e.is_diver and e.rx and d2 > release_r2) then
            rec.tracked[e.u] = nil
            if drop_proj then
                rec.seen_static[e.u] = true
                rec.seen_static_n = rec.seen_static_n + 1
            end
            write_line(fmt('END|%.3f|%d', t_rel, e.id))
        else
            n_alive = n_alive + 1
            alive_list[n_alive] = e
            if e.is_proj then
                live_proj = live_proj + 1
            elseif e.can_bones then
                e.want_bones = true
            end
        end
    end
    trim_tail(alive_list, n_alive)
    rec.tracked_list = alive_list
    rec.proj_count = live_proj

    -- Reserve 1 frame for start_tick_job and 1 frame for background sweep/static work when FPS >= 60.
    local total_frames = floor((1.0 / TICK_HZ) / (rec.ema_dt or (1.0 / 60.0)))
    local bg_reserve = (total_frames >= 4) and 1 or 0
    local frames_per_tick = max(1, total_frames - 1 - bg_reserve)
    local dyn_batch = max(1, floor((n_alive + frames_per_tick - 1) / frames_per_tick))

    rec.tick_job = {
        t_rel = t_rel,
        t0 = t0,
        acc_ms = (clock() - t0) * 1000,
        list = alive_list,
        n = n_alive,
        i = 1,
        n_up = 0,
        boned = 0,
        slept = 0,
        is_kf = (rec.ticks % KEYFRAME_INTERVAL) == 0,
        batch = dyn_batch,
    }
end

local function bones_unchanged(e, u, prof, lpos_fn, lrot_fn, v3_elems, q_elems)
    if e.is_diver or not (prof and prof.locked and prof.n_nodes == #e.nodes) then return false end
    if not (e.has_full_kf and e.cached_bone_bin and e.lrx) then return false end
    local nodes = e.nodes
    if (e.n_pos or 0) > 0 then
        local lp = lpos_fn(u, nodes[1])
        if not lp then return false end
        local px, py, pz = v3_elems(lp)
        if type(px) ~= 'number' or px ~= px then return false end
        if abs(px - (e.lp1x or 0)) + abs(py - (e.lp1y or 0)) + abs(pz - (e.lp1z or 0)) >= 0.003 then return false end
    end
    local canaries = prof.canaries
    local cq = e.canary_q
    if canaries and #canaries > 0 then
        if e.canary_ver ~= prof.ver or not cq or #cq < #canaries * 4 then return false end
        for ci = 1, #canaries do
            local lr = lrot_fn(u, nodes[canaries[ci]])
            if not lr then return false end
            local qx, qy, qz, qw = q_elems(lr)
            if type(qx) ~= 'number' or qx ~= qx then return false end
            local off = (ci - 1) * 4
            local c1 = cq[off + 1]
            if not c1 then return false end
            if abs(qx - c1) + abs(qy - cq[off + 2]) + abs(qz - cq[off + 3]) + abs(qw - cq[off + 4]) >= 0.002 then
                return false
            end
        end
    end
    return true
end

local function step_tick_job(w)
    local job = rec.tick_job
    if not job then return end
    local ts0 = clock()
    local unit_api, v3_api, q_api = S.Unit, S.Vector3, S.Quaternion
    local alive_fn = unit_api.alive
    local nsg_fn = unit_api.num_scene_graph_items
    local lpos_fn = unit_api.local_position
    local lrot_fn = unit_api.local_rotation
    local v3_elems = v3_api.to_elements
    local q_elems = q_api.to_elements
    local has_nsg_fn = (type(nsg_fn) == 'function')

    local list = job.list
    local u_parts = SCR.u_parts
    local rf = SCR.rot_f
    local start_i = job.i
    local end_i = min(job.n, start_i + job.batch - 1)
    local n_up = job.n_up
    local boned_count = job.boned
    local slept_count = job.slept
    local is_kf = job.is_kf
    local bp_map = rec.bone_prof
    local tc = temp_count_fn and temp_count_fn() or nil

    for i = start_i, end_i do
        local e = list[i]
        if e and e.rx then
            local nodes = e.nodes
            local do_bones = (e.want_bones and #nodes > 0)
            if do_bones then
                -- Check unit alive state on every batch because start_tick_job runs on an earlier frame.
                if not alive_fn(e.u) then
                    do_bones = false
                elseif has_nsg_fn and (nsg_fn(e.u) or 0) < (e.max_node or 1) then
                    do_bones = false
                end
            end
            if do_bones then
                local prof = (not e.is_diver and e.hash) and bp_map[e.hash] or nil
                local root_same = (e.lrx ~= nil)
                    and abs(e.rx - e.lrx) + abs(e.ry - e.lry) + abs(e.rz - e.lrz) < 0.004
                    and abs(e.qx - e.lqx) + abs(e.qy - e.lqy) + abs(e.qz - e.lqz) + abs(e.qw - e.lqw) < 0.002
                local bsame = bones_unchanged(e, e.u, prof, lpos_fn, lrot_fn, v3_elems, q_elems)
                if bsame and root_same and (not is_kf or e.cached_root_fresh) then
                    slept_count = slept_count + 1
                    n_up = n_up + 1
                    if is_kf then
                        u_parts[n_up] = e.cached_bone_bin
                    else
                        local sb = e.same_bin
                        if not sb then
                            sb = pack_u32(e.id) .. '\2'
                            e.same_bin = sb
                        end
                        u_parts[n_up] = sb
                    end
                elseif bsame and not root_same and not is_kf then
                    slept_count = slept_count + 1
                    n_up = n_up + 1
                    u_parts[n_up] = pack_root_bin(e.id, 3, e.rx, e.ry, e.rz, e.qx, e.qy, e.qz, e.qw)
                    e.lrx, e.lry, e.lrz = e.rx, e.ry, e.rz
                    e.lqx, e.lqy, e.lqz, e.lqw = e.qx, e.qy, e.qz, e.qw
                    e.cached_root_fresh = false
                else
                    boned_count = boned_count + 1
                    local bbin, is_full = write_unit_bones(e, e.u, lpos_fn, lrot_fn, v3_elems, q_elems, rf, is_kf, job.t_rel)
                    if is_full then
                        e.cached_bone_bin = bbin
                        e.has_full_kf = true
                        e.cached_root_fresh = true
                    else
                        e.cached_root_fresh = false
                    end
                    e.lrx, e.lry, e.lrz = e.rx, e.ry, e.rz
                    e.lqx, e.lqy, e.lqz, e.lqw = e.qx, e.qy, e.qz, e.qw
                    if prof and prof.locked and prof.canaries then
                        local canaries = prof.canaries
                        local cq = e.canary_q
                        if not cq then
                            cq = {}
                            e.canary_q = cq
                        end
                        local valid = true
                        for ci = 1, #canaries do
                            local src = (canaries[ci] - 1) * 4
                            local dst = (ci - 1) * 4
                            local r1 = rf[src + 1]
                            if r1 == nil then
                                valid = false
                                break
                            end
                            cq[dst + 1] = r1
                            cq[dst + 2] = rf[src + 2]
                            cq[dst + 3] = rf[src + 3]
                            cq[dst + 4] = rf[src + 4]
                        end
                        e.canary_ver = valid and prof.ver or nil
                    end
                    n_up = n_up + 1
                    u_parts[n_up] = bbin
                end
            else
                local cr = e.cached_root_bin
                if cr and abs(e.rx - e.lrx) + abs(e.ry - e.lry) + abs(e.rz - e.lrz) < 0.005
                    and abs(e.qx - e.lqx) + abs(e.qy - e.lqy) + abs(e.qz - e.lqz) + abs(e.qw - e.lqw) < 0.002 then
                    n_up = n_up + 1
                    if is_kf then
                        u_parts[n_up] = cr
                    else
                        local sb = e.same_bin
                        if not sb then
                            sb = pack_u32(e.id) .. '\2'
                            e.same_bin = sb
                        end
                        u_parts[n_up] = sb
                    end
                else
                    cr = pack_root_bin(e.id, 0, e.rx, e.ry, e.rz, e.qx, e.qy, e.qz, e.qw)
                    e.cached_root_bin = cr
                    e.lrx, e.lry, e.lrz = e.rx, e.ry, e.rz
                    e.lqx, e.lqy, e.lqz, e.lqw = e.qx, e.qy, e.qz, e.qw
                    n_up = n_up + 1
                    u_parts[n_up] = cr
                end
            end
        end
        if tc then set_temp_count_fn(tc) end
    end

    job.i = end_i + 1
    job.n_up = n_up
    job.boned = boned_count
    job.slept = slept_count
    local loop_ms = (clock() - ts0) * 1000
    if rec.prof_on then
        rec.prof_bone_ms = (rec.prof_bone_ms or 0) + loop_ms
    end
    job.acc_ms = job.acc_ms + loop_ms

    if job.i > job.n then
        local tio0 = rec.prof_on and clock() or 0
        if n_up > 0 then
            local payload = concat(u_parts, '', 1, n_up)
            write_line('B' .. char(is_kf and 1 or 0) .. pack_u32(floor(job.t_rel * 1000 + 0.5)) .. pack_u32(#payload) .. payload)
        end
        local io_ms = rec.prof_on and ((clock() - tio0) * 1000) or 0
        rec.prof_io_ms = io_ms
        rec.ticks = rec.ticks + 1
        if not rec.wrote_latest and rec.fname and rec.ticks >= 15 then
            write_latest_ptr(rec.fname)
        end
        rec.last_units = job.n
        rec.last_boned = boned_count
        rec.last_slept = slept_count
        rec.last_tick_ms = job.acc_ms + io_ms
        rec.tick_job = nil
    end
end

local function start_recording(w, now)
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ts = (type(os_) == 'table' and os_.date) and os_.date('%Y%m%d_%H%M%S') or tostring(floor(now))
    local fname = 'replay_' .. ts .. '.hd2r'
    local path = DUMP_DIR .. fname
    -- Binary write mode prevents Windows CRLF translation inside B packets.
    local ok, f = pcall(io_.open, path, 'wb')
    if not (ok and f) then
        rec.notice = 'REC ERR: CANNOT OPEN FILE'
        rec.notice_until = now + 5.0
        return
    end
    -- Large sequential stdio buffer batches small tick lines without holding Lua heap strings.
    pcall(f.setvbuf, f, 'full', 1048576)

    rec.on = true
    rec.file = f
    rec.path = path
    rec.fname = fname
    rec.wrote_latest = false
    rec.static_pending = true
    rec.start_t = now
    rec.bytes = 0
    rec.ticks = 0
    rec.last_tick_ms = 0
    rec.last_units = 0
    rec.last_boned = 0
    rec.last_slept = 0
    rec.next_tick = now
    rec.next_scan = now
    rec.last_bg_t = now
    rec.next_id = 1
    rec.rigs = {}
    rec.tracked = {}
    rec.tracked_list = {}
    rec.attached_units = {}
    rec.seen_static = {}
    rec.seen_static_n = 0
    rec.proj_watch = {}
    rec.scan_job = nil
    rec.first_scan_done = false
    rec.active_divers = {}
    rec.proj_count = 0
    rec.diver_entries = {}
    rec.static_done = 0
    rec.tick_job = nil
    rec.bone_prof = {}
    rec.static_batch = STATIC_PER_FRAME
    rec.scan_batch = SCAN_PER_FRAME
    rec.st_acc_ms, rec.st_acc_n = 0, 0
    rec.sc_acc_ms, rec.sc_acc_n = 0, 0
    rec.ema_dt = 1.0 / 60.0
    rec.err_logged = 0
    rec.notice = nil

    write_line(fmt('INIT|%d|%s|BIN2', TICK_HZ, ts))
    ensure_luts()
    init_temp_pool()
    rec.start_terrain(now)
end

-- ============================================================================
-- SECTION 8: REC BANNER RENDERING & LIFECYCLE
-- ============================================================================
local function draw_toast(w, text, is_rec)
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

    local pad_left = is_rec and 30 or 15
    local bw = pad_left + #text * 12 + 15
    local bh = 34
    local bx = 18
    local by = max(10, screen_h - bh - 18)

    local c_bg = S.Color(225, 12, 10, 14)
    local c_border = is_rec and S.Color(255, 255, 65, 65) or S.Color(255, 95, 220, 60)
    local c_txt = S.Color(255, 255, 255, 255)
    local gui_rect, v3, v2 = S.Gui.rect, S.Vector3, S.Vector2

    gui_rect(gui, v3(bx - 2, by - 2, 950), v2(bw + 4, bh + 4), c_border)
    gui_rect(gui, v3(bx, by, 951), v2(bw, bh), c_bg)

    if is_rec then
        local blink = (floor(clock() * 2) % 2) == 0
        local c_dot = blink and S.Color(255, 255, 45, 45) or S.Color(255, 125, 25, 25)
        gui_rect(gui, v3(bx + 12, by + 12, 952), v2(10, 10), c_dot)
    end

    local cx = bx + pad_left
    for i = 1, #text do
        local spans = get_glyph_spans(sub(text, i, i))
        for j = 1, #spans do
            local sp = spans[j]
            gui_rect(gui, v3(cx + sp.x * 2, by + 10 + sp.y * 2, 952), v2(sp.w * 2, 2), c_txt)
        end
        cx = cx + 12
    end
end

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

function init() end

function shutdown()
    rec.abort_terrain()
    if rec.on then stop_recording(clock(), 'shutdown') end
    drop_gui(active_world)
end

function render()
    if rec.terrain and type(rec.terrain.on_render) == 'function' then
        pcall(rec.terrain.on_render)
    end
end

local function adapt_bg_batch(cur, min_b, max_b, acc_ms, acc_n, dt_ms)
    acc_ms = acc_ms + dt_ms
    acc_n = acc_n + 1
    if acc_n < BG_ADAPT_WIN then
        return cur, acc_ms, acc_n
    end
    local avg = acc_ms / acc_n
    if avg > 1.0 then
        cur = max(min_b, floor(cur * 0.75))
    elseif avg < 0.5 then
        cur = min(max_b, floor(cur * 1.25))
    end
    return cur, 0, 0
end

local function run_bg_work(w, cx, cy, cz, now, prof)
    local tp0 = clock()
    -- Run at most one background step per frame so sweep, static dump, and tick work do not stack.
    if rec.static_pending and not rec.terrain and rec.first_scan_done then
        rec.static_pending = false
        pcall(start_static_snapshot, w)
    elseif rec.scan_job or now >= rec.next_scan then
        local ok_bg, n_done = pcall(step_discovery_sweep, w, cx, cy, cz, now)
        local dt_ms = (clock() - tp0) * 1000.0
        if ok_bg and type(n_done) == 'number' and n_done >= (rec.scan_batch or SCAN_PER_FRAME) then
            rec.scan_batch, rec.sc_acc_ms, rec.sc_acc_n = adapt_bg_batch(
                rec.scan_batch or SCAN_PER_FRAME, SCAN_BATCH_MIN, SCAN_BATCH_MAX, rec.sc_acc_ms or 0, rec.sc_acc_n or 0, dt_ms)
        end
        rec.last_bg_t = now
        if prof then rec.prof_sweep_ms = (rec.prof_sweep_ms or 0) + dt_ms end
        return
    elseif rec.static_job then
        local ok_bg, n_done = pcall(step_static_snapshot)
        local dt_ms = (clock() - tp0) * 1000.0
        if ok_bg and type(n_done) == 'number' and n_done >= (rec.static_batch or STATIC_PER_FRAME) then
            rec.static_batch, rec.st_acc_ms, rec.st_acc_n = adapt_bg_batch(
                rec.static_batch or STATIC_PER_FRAME, STATIC_BATCH_MIN, STATIC_BATCH_MAX, rec.st_acc_ms or 0, rec.st_acc_n or 0, dt_ms)
        end
        rec.last_bg_t = now
        if prof then rec.prof_sweep_ms = (rec.prof_sweep_ms or 0) + dt_ms end
        return
    else
        return
    end
    rec.last_bg_t = now
    if prof then
        rec.prof_sweep_ms = (rec.prof_sweep_ms or 0) + (clock() - tp0) * 1000.0
    end
end

function update(dt)
    local now = clock()
    if type(dt) == 'number' and dt > 0.001 and dt < 0.25 then
        rec.ema_dt = (rec.ema_dt or (1.0 / 60.0)) * 0.9 + dt * 0.1
    end
    local w, n_units = check_world(now)
    local prof = rec.prof_on
    if prof then
        rec.prof_sweep_ms, rec.prof_tick_ms, rec.prof_ui_ms = 0, 0, 0
        rec.prof_p1_ms, rec.prof_bone_ms, rec.prof_io_ms = 0, 0, 0
    end

    if rec.terrain then
        local ok_s, done = pcall(rec.terrain.step)
        if not ok_s or done then
            rec.terrain = nil
            if not rec.on then
                rec.notice = ok_s and 'TERRAIN CAPTURED (TOP-DOWN)' or 'TERRAIN CAPTURE ERR'
                rec.notice_until = now + 4.0
            end
        end
    end

    if rec.on and w then
        local cx, cy, cz, fx, fy, fz = get_camera_pose(w, now)

        if not rec.tick_job and now >= rec.next_tick then
            rec.next_tick = now + (1.0 / TICK_HZ)
            local tp1 = prof and clock() or 0
            local ok_s1, err_s1 = pcall(start_tick_job, w, now, cx, cy, cz, fx, fy, fz)
            if not ok_s1 then log_rec_err('start_tick', err_s1) end
            if prof then
                rec.prof_p1_ms = (clock() - tp1) * 1000.0
                rec.prof_tick_ms = rec.prof_p1_ms
            end
        elseif rec.tick_job then
            local tp1b = prof and clock() or 0
            local ok_st, err_st = pcall(step_tick_job, w)
            if not ok_st then
                log_rec_err('step_tick', err_st)
                rec.tick_job = nil
            end
            if prof then rec.prof_tick_ms = rec.prof_tick_ms + (clock() - tp1b) * 1000.0 end
            -- Starvation fallback when frame rate drops below 60 FPS and no free inter-tick frame exists.
            if now - (rec.last_bg_t or 0) >= 0.25 then
                run_bg_work(w, cx, cy, cz, now, prof)
            end
        else
            run_bg_work(w, cx, cy, cz, now, prof)
        end

        local elapsed = floor(now - rec.start_t)
        local mins = floor(elapsed / 60)
        local secs = elapsed % 60
        local banner = fmt('REC %02d:%02d', mins, secs)
        local tp2 = prof and clock() or 0
        pcall(draw_toast, w, banner, true)
        if prof then rec.prof_ui_ms = (clock() - tp2) * 1000.0 end
    elseif w and n_units >= 1000 and rec.terrain then
        pcall(draw_toast, w, 'CAPTURING TOP-DOWN TERRAIN...', false)
    elseif w and rec.notice and now < rec.notice_until then
        pcall(draw_toast, w, rec.notice, false)
    elseif cached_gui then
        drop_gui(w)
    end
end

local rec_mod = {
    toggle = function(w)
        local now = clock()
        local ww, n_units = check_world(now)
        ww = ww or w
        if rec.on then
            stop_recording(now, 'user')
        elseif ww and n_units >= 1000 then
            start_recording(ww, now)
        else
            rec.notice = 'WAIT FOR MISSION TO START REC'
            rec.notice_until = now + 3.0
        end
    end,
    capture_terrain = function(w)
        local now = clock()
        local ww, n_units = check_world(now)
        ww = ww or w
        if ww and n_units >= 1000 then
            if not rec.start_terrain(now) then
                rec.notice = 'TERRAIN CAPTURE ERR'
                rec.notice_until = now + 4.0
            end
        else
            rec.notice = 'WAIT FOR MISSION TO CAPTURE TERRAIN'
            rec.notice_until = now + 3.0
        end
    end,
    is_recording = function()
        return rec.on or (rec.terrain ~= nil) or (rec.notice ~= nil and clock() < rec.notice_until)
    end,
    update = function(dt, w)
        update(dt)
    end,
    render = function()
        render()
    end,
    stop = function(w)
        shutdown()
    end,
    status_text = function()
        if rec.on then return 'RECORDING' end
        if rec.terrain then return 'TERRAIN_CAPTURE' end
        return rec.notice or 'STOPPED'
    end,
    enable_prof = function(v)
        rec.prof_on = (v == true)
    end,
    get_prof = function()
        return rec.prof_sweep_ms or 0, rec.prof_tick_ms or 0, rec.prof_ui_ms or 0,
            rec.prof_p1_ms or 0, rec.prof_bone_ms or 0, rec.prof_io_ms or 0,
            rec.last_boned or 0, rec.last_slept or 0
    end,
    _bench = {
        rec = rec,
        track_unit = track_unit,
        start_tick = start_tick_job,
        step_tick = step_tick_job,
        init_temp_pool = init_temp_pool,
    },
}

-- Optional opt-in dev hook slot (gitignored under hooks/).
if type(HD2_MOD_ROOT) == 'string' and type(io_) == 'table' and type(io_.open) == 'function' then
    local ok_h, hf = pcall(io_.open, HD2_MOD_ROOT .. '\\hooks\\recorder_hook.lua', 'r')
    if ok_h and hf then
        local hsrc = hf:read('*a')
        hf:close()
        local hchunk = loadstring(hsrc, '@RECORDER_HOOK')
        if hchunk then
            local ok_m, hmod = pcall(hchunk)
            if ok_m and type(hmod) == 'table' then
                rec.prof_on = true
                if type(hmod.wrap) == 'function' then
                    pcall(hmod.wrap, rec_mod)
                elseif type(hmod.run) == 'function' then
                    pcall(hmod.run, rec_mod)
                end
            end
        end
    end
end

return rec_mod
