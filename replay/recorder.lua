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
local TICK_HZ           = 15    -- Animation sample rate (15 Hz -> smooth full-FPS slerp in-engine)
local MAX_TRACKED_UNITS = 600   -- Max concurrent animated units tracked (sorted nearest to divers)
local MAX_BONED_ENEMIES = 150   -- Nearest N animated units get full skeletal bones; rest get root pos+rot
local MAX_ENEMY_BONES   = 28    -- Core skeleton joints per animated unit
local MAX_PROJ_UNITS    = 40    -- Max concurrent mid-match physical projectiles (grenades/rockets/beacons)
local STATIC_PER_FRAME  = 300   -- Static map props dumped per frame on start (zero hitch)
local SCAN_PER_FRAME    = 750   -- World units inspected per frame during discovery sweeps
local SCAN_INTERVAL     = 1.0   -- Seconds between enemy discovery sweeps
local TRACK_RADIUS      = 220.0 -- Enter tracking bubble around any active Helldiver (440m diameter)
local RELEASE_RADIUS    = 260.0 -- Exit hysteresis radius to drop distant non-diver units cleanly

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
local sub, upper, lower, fmt = string_.sub, string_.upper, string_.lower, string_.format
local sort, concat = table_.sort, table_.concat
local clock = (type(os_) == 'table' and type(os_.clock) == 'function') and os_.clock or function() return 0 end

local DUMP_DIR = ''
if type(os_) == 'table' and type(os_.getenv) == 'function' then
    local ok, d = pcall(os_.getenv, 'LOCALAPPDATA')
    if ok and type(d) == 'string' and d ~= '' then
        DUMP_DIR = d .. '\\hd2dumps\\'
    end
end

local DIVER_HASH = '4d1c334d294dfa97'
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
    scan_job = nil,     -- { units, ui, anim_cands }
    first_scan_done = false,
    active_divers = {}, -- { { u, entry, x, y, z }, ... }
    proj_count = 0,
    diver_entries = {},
    static_job = nil,   -- { levels, li, units, ui, seen, count }
    static_done = 0,
    notice = nil,
    notice_until = 0,
}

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
    rec.scan_job = nil
    rec.first_scan_done = false
    rec.active_divers = {}
    rec.proj_count = 0
    rec.diver_entries = {}
    rec.rigs = {}
    rec.static_job = nil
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
            local lim = min(#scored, MAX_ENEMY_BONES)
            for i = 1, lim do names[#names + 1] = scored[i].name end
        end
    end

    -- Partition so leading position bones come first; skip node index 1 (root world pose)
    local pos_names, pos_nodes = {}, {}
    local rot_names, rot_nodes = {}, {}
    local max_node = 1
    for i = 1, #names do
        local bn = names[i]
        local ok_n, ni = pcall(unit_api.node, u, bn)
        if ok_n and type(ni) == 'number' and ni > 1 then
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

    local id = rec.next_id
    rec.next_id = id + 1
    local entry = {
        u = u, id = id, hash = hash, is_diver = is_diver, is_local = is_local,
        is_proj = (is_proj == true), still_since = nil,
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
    local processed = 0
    local out_buf = {}

    while processed < STATIC_PER_FRAME do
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
            else
                break
            end
        end
        local lu = job.units
        while job.ui <= #lu and processed < STATIC_PER_FRAME do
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
                                                        if type(x) == 'number' and type(qx) == 'number' then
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

local function step_discovery_sweep(w, cx, cy, cz, now)
    local job = rec.scan_job
    if not job then
        if now >= rec.next_scan then
            start_discovery_sweep(w, cx, cy, cz, now - rec.start_t)
            job = rec.scan_job
        end
        if not job then return end
    end

    local unit_api, v3_api = S.Unit, S.Vector3
    local DIVER_PROBE_NODES = { 'hips', 'spine1', 'head', 'cape1', 'r_hand' }
    local ENEMY_PROBE_NODES = { 'root', 'boss', 'pelvis', 'hips', 'turret', 'chest', 'chassi', 'spine1' }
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
    local stop_i = min(n_units, job.ui + SCAN_PER_FRAME - 1)
    local want_anim = (#rec.tracked_list < MAX_TRACKED_UNITS)

    for i = job.ui, stop_i do
        local u = units[i]
        if not rec.tracked[u] and not rec.attached_units[u] and not rec.seen_static[u] then
            local ok_a, alive = pcall(alive_fn, u)
            if ok_a and alive and has_root_node(unit_api, u) then
                local ok_sm, has_sm = pcall(sm_fn, u)
                if ok_sm and has_sm then
                    if want_anim then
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
                                                    if not best_d.entry.attach_seen[hex_l] then
                                                        best_d.entry.attach_seen[hex_l] = true
                                                        write_line(fmt('ATTACH|%d|%s', best_d.entry.id, hex_l))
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
                                        if has_node_api then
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
                                                        and abs(ux - e.rx) < 0.35 and abs(uy - e.ry) < 0.35 and abs(uz - e.rz) < 1.5 then
                                                        local shares_bone = false
                                                        for bi = 1, #ENEMY_PROBE_NODES do
                                                            local ok_hn, has_n = pcall(unit_api.has_node, u, ENEMY_PROBE_NODES[bi])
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
                                                                if not e.attach_seen[hex_l] then
                                                                    e.attach_seen[hex_l] = true
                                                                    write_line(fmt('ATTACH|%d|%s', e.id, hex_l))
                                                                end
                                                                break
                                                            end
                                                        end
                                                    end
                                                end
                                            end
                                        end
                                        if not attached and rec.first_scan_done and best_d2 <= 10000.0
                                            and rec.proj_count < MAX_PROJ_UNITS and #rec.tracked_list < MAX_TRACKED_UNITS then
                                            local ok_bx, _, hext = pcall(unit_api.box, u)
                                            if ok_bx and hext then
                                                local ex, ey, ez = v3_elems(hext)
                                                local bsum = (type(ex) == 'number') and (ex + ey + ez) or 0
                                                if bsum > 0.12 and bsum < 2.2 then
                                                    local ok_dn, dn = pcall(unit_api.debug_name, u)
                                                    local hex = type(dn) == 'string' and dn:match('#ID%[(%x+)%]') or nil
                                                    local hex_l = hex and lower(hex) or nil
                                                    if hex_l and not BAD_HASHES[hex_l] and not IGNORE_STATIC_HASHES[hex_l] then
                                                        track_unit(u, hex_l, false, false, now - rec.start_t, true)
                                                        rec.proj_count = rec.proj_count + 1
                                                        tracked_as_proj = true
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                            if best_d2 > 4.0 and not attached and not tracked_as_proj then
                                rec.seen_static[u] = true
                                rec.seen_static_n = rec.seen_static_n + 1
                            end
                        end
                    end
                end
            end
        end
    end

    job.ui = stop_i + 1
    if job.ui > n_units then
        rec.scan_job = nil
        rec.first_scan_done = true
        rec.next_scan = now + SCAN_INTERVAL
        local cands = job.anim_cands
        if #cands > 0 and #rec.tracked_list < MAX_TRACKED_UNITS then
            sort(cands, by_dist2)
            local cur_t = now - rec.start_t
            for i = 1, #cands do
                if #rec.tracked_list >= MAX_TRACKED_UNITS then break end
                local c = cands[i]
                local ok_a, alive = pcall(alive_fn, c.u)
                if ok_a and alive then
                    track_unit(c.u, c.hash, false, false, cur_t)
                end
            end
        end
    end
end

local function record_tick(w, now, cx, cy, cz, fx, fy, fz)
    local t0 = clock()
    local t_rel = now - rec.start_t
    local unit_api, v3_api, q_api = S.Unit, S.Vector3, S.Quaternion
    local alive_fn = unit_api.alive
    local nsg_fn = unit_api.num_scene_graph_items
    local wpos_fn = unit_api.world_position
    local wrot_fn = unit_api.world_rotation
    local lpos_fn = unit_api.local_position
    local lrot_fn = unit_api.local_rotation
    local v3_elems = v3_api.to_elements
    local q_elems = q_api.to_elements
    local has_nsg_fn = (type(nsg_fn) == 'function')
    local release_r2 = RELEASE_RADIUS * RELEASE_RADIUS

    -- Pass 1: Read transforms for tracked units and gather active diver positions.
    local cand_list = {}
    local diver_pos = {}
    for i = 1, #rec.tracked_list do
        local e = rec.tracked_list[i]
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
                if type(rx) == 'number' and type(qx) == 'number' then
                    e.rx, e.ry, e.rz = rx, ry, rz
                    e.qx, e.qy, e.qz, e.qw = qx, qy, qz, qw
                    e.can_bones = (nsg >= (e.max_node or 1))
                    e.want_bones = (e.is_diver and e.can_bones)
                    if e.is_diver then
                        diver_pos[#diver_pos + 1] = { u = e.u, entry = e, x = rx, y = ry, z = rz }
                    end
                end
                cand_list[#cand_list + 1] = e
            else
                rec.tracked[e.u] = nil
                write_line(fmt('END|%.3f|%d', t_rel, e.id))
            end
        else
            rec.tracked[e.u] = nil
            write_line(fmt('END|%.3f|%d', t_rel, e.id))
        end
    end
    if #diver_pos > 0 then
        rec.active_divers = diver_pos
    end

    -- Pass 2: Measure diver-bubble distance, release far non-diver units, and rank enemies for bones.
    local alive_list = {}
    local enemies = {}
    local live_proj = 0
    local n_div = #diver_pos
    for i = 1, #cand_list do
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
            write_line(fmt('END|%.3f|%d', t_rel, e.id))
        else
            alive_list[#alive_list + 1] = e
            if e.is_proj then
                live_proj = live_proj + 1
            elseif not e.is_diver and e.can_bones then
                enemies[#enemies + 1] = e
            end
        end
    end
    rec.tracked_list = alive_list
    rec.proj_count = live_proj

    -- Nearest MAX_BONED_ENEMIES get full skeletal bone rotations; rest get root pos+rot
    sort(enemies, by_dist2)
    local boned_count = 0
    local boned_lim = min(#enemies, MAX_BONED_ENEMIES)
    for i = 1, boned_lim do enemies[i].want_bones = true end

    local u_parts = {}
    for i = 1, #alive_list do
        local e = alive_list[i]
        if e.rx then
            if e.want_bones and #e.nodes > 0 then
                boned_count = boned_count + 1
                local b_parts = {}
                local n_pos = e.n_pos or 0
                for j = 1, n_pos do
                    local ok_lp, lp = pcall(lpos_fn, e.u, e.nodes[j])
                    if ok_lp and lp then
                        local px, py, pz = v3_elems(lp)
                        if type(px) == 'number' then
                            b_parts[#b_parts + 1] = fmt('%.3f,%.3f,%.3f', px, py, pz)
                        else
                            b_parts[#b_parts + 1] = '0,0,0'
                        end
                    else
                        b_parts[#b_parts + 1] = '0,0,0'
                    end
                end
                for j = 1, #e.nodes do
                    local ok_lr, lr = pcall(lrot_fn, e.u, e.nodes[j])
                    if ok_lr and lr then
                        local bqx, bqy, bqz, bqw = q_elems(lr)
                        if type(bqx) == 'number' then
                            b_parts[#b_parts + 1] = fmt('%.4f,%.4f,%.4f,%.4f', bqx, bqy, bqz, bqw)
                        else
                            b_parts[#b_parts + 1] = '0,0,0,1'
                        end
                    else
                        b_parts[#b_parts + 1] = '0,0,0,1'
                    end
                end
                u_parts[#u_parts + 1] = fmt('%d,%.2f,%.2f,%.2f,%.4f,%.4f,%.4f,%.4f,%s',
                    e.id, e.rx, e.ry, e.rz, e.qx, e.qy, e.qz, e.qw, concat(b_parts, ','))
            else
                local cr = e.cached_root_str
                if cr and abs(e.rx - e.lrx) + abs(e.ry - e.lry) + abs(e.rz - e.lrz) < 0.005
                    and abs(e.qx - e.lqx) + abs(e.qy - e.lqy) + abs(e.qz - e.lqz) + abs(e.qw - e.lqw) < 0.002 then
                    u_parts[#u_parts + 1] = cr
                else
                    cr = fmt('%d,%.2f,%.2f,%.2f,%.4f,%.4f,%.4f,%.4f',
                        e.id, e.rx, e.ry, e.rz, e.qx, e.qy, e.qz, e.qw)
                    e.cached_root_str = cr
                    e.lrx, e.lry, e.lrz = e.rx, e.ry, e.rz
                    e.lqx, e.lqy, e.lqz, e.lqw = e.qx, e.qy, e.qz, e.qw
                    u_parts[#u_parts + 1] = cr
                end
            end
        end
    end

    if #u_parts > 0 then
        write_line(fmt('T|%.3f|%s', t_rel, concat(u_parts, ';')))
    end

    rec.ticks = rec.ticks + 1
    if not rec.wrote_latest and rec.fname and rec.ticks >= 15 then
        write_latest_ptr(rec.fname)
    end
    rec.last_units = #alive_list
    rec.last_boned = boned_count
    rec.last_tick_ms = (clock() - t0) * 1000
end

local function start_recording(w, now)
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ts = (type(os_) == 'table' and os_.date) and os_.date('%Y%m%d_%H%M%S') or tostring(floor(now))
    local fname = 'replay_' .. ts .. '.hd2r'
    local path = DUMP_DIR .. fname
    local ok, f = pcall(io_.open, path, 'w')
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
    rec.next_tick = now
    rec.next_scan = now
    rec.next_id = 1
    rec.rigs = {}
    rec.tracked = {}
    rec.tracked_list = {}
    rec.attached_units = {}
    rec.seen_static = {}
    rec.seen_static_n = 0
    rec.scan_job = nil
    rec.first_scan_done = false
    rec.active_divers = {}
    rec.proj_count = 0
    rec.diver_entries = {}
    rec.static_done = 0
    rec.notice = nil

    write_line(fmt('INIT|%d|%s', TICK_HZ, ts))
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

function update(dt)
    local now = clock()
    local w, n_units = check_world(now)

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
        pcall(step_discovery_sweep, w, cx, cy, cz, now)

        -- Defer static level snapshot until terrain capture completes and initial attachments are registered.
        if rec.static_pending and not rec.terrain and rec.first_scan_done then
            rec.static_pending = false
            pcall(start_static_snapshot, w)
        end
        if rec.static_job then
            pcall(step_static_snapshot)
        end

        if now >= rec.next_tick then
            rec.next_tick = now + (1.0 / TICK_HZ)
            pcall(record_tick, w, now, cx, cy, cz, fx, fy, fz)
        end

        local elapsed = floor(now - rec.start_t)
        local mins = floor(elapsed / 60)
        local secs = elapsed % 60
        local mb = rec.bytes / (1024 * 1024)
        local banner = fmt('REC %02d:%02d | %dU (%dB) | %.1fMS | %.1fMB',
            mins, secs, rec.last_units, rec.last_boned, rec.last_tick_ms, mb)
        pcall(draw_toast, w, banner, true)
    elseif w and n_units >= 1000 and rec.terrain then
        pcall(draw_toast, w, 'CAPTURING TOP-DOWN TERRAIN...', false)
    elseif w and rec.notice and now < rec.notice_until then
        pcall(draw_toast, w, rec.notice, false)
    elseif cached_gui then
        drop_gui(w)
    end
end

return {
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
}
