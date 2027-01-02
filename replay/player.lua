-- ============================================================================
-- HD2 IN-ENGINE 3D MATCH REPLAY PLAYER (Stingray / Plain Lua 5.1)
-- Loaded via loader.lua (F6 -> hot-reload).
-- Entry point & playback loop; implementation split under replay\player\.
--
-- Controls:
--   F7         -> Play / Stop latest replay (auto +500m Theater on Ship, Orig on Planet)
--   Shift + F7 -> Play / Stop Anchored 6m in front of your diver
--   F8 / P     -> Play / Pause
--   F9         -> Toggle +500m Clean Space Theater + 6-DOF Free-Cam
--   F10        -> Toggle static prop spawning (PROPS: OFF / ON)
--   F11        -> Cycle Theater light brightness
--   1-4 / 5    -> Follow active Helldiver 1-4 in Theater (W/S zoom, RMB look) / Exit follow
--   Left/Right -> Rewind -3s / Skip +3s (or , / . on 60% keyboards)
--   Up/Down    -> Speed cycle (0.25x, 0.5x, 1.0x, 2.0x; or U / O on 60% keyboards)
-- ============================================================================

local MAX_SPAWNS_PER_FRAME = 16   -- Non-diver stream spawns per frame to prevent hitches
local MAX_INMEM_BYTES      = 80 * 1024 * 1024 -- Guard Lua 5.1 heap if unindexed .hd2r exceeds 80 MB
local SPEEDS = { 0.25, 0.5, 1.0, 2.0 }

local DIVER_HASH = '4d1c334d294dfa97'
local GAMEPLAY_CAM_HASH = '465f4895f3dc98d1'
local MISSING_UNIT_HASH = 'a441ca86ac27360b'

local G = _G
local S = rawget(G, 'stingray') or {}
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local table_ = rawget(G, 'table') or {}
local os_ = rawget(G, 'os')
local io_ = rawget(G, 'io')

local type, tostring, pcall = type, tostring, pcall
local min, max, abs = math_.min, math_.max, math_.abs
local sub, upper, lower, fmt = string_.sub, string_.upper, string_.lower, string_.format
local sort = table_.sort
local clock = (type(os_) == 'table' and type(os_.clock) == 'function') and os_.clock or function() return 0 end

local MOD_ROOT = type(HD2_MOD_ROOT) == 'string' and HD2_MOD_ROOT or ''

-- Stingray require() reads only packed archives. Load loose files from HD2_MOD_ROOT.
local function load_submod(rel_path, err_log)
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return nil end
    local full = (MOD_ROOT ~= '') and (MOD_ROOT .. '\\' .. rel_path) or rel_path
    local ok_f, f = pcall(io_.open, full, 'r')
    if not (ok_f and f) then
        if err_log then err_log('WARN: missing ' .. full) end
        return nil
    end
    local src = f:read('*a')
    pcall(f.close, f)
    if type(src) ~= 'string' or #src == 0 then return nil end
    local chunk, cerr = G.loadstring(src, '@' .. rel_path)
    if not chunk then
        if err_log then err_log('WARN: syntax error in ' .. rel_path .. ': ' .. tostring(cerr)) end
        return nil
    end
    local ok_r, res = pcall(chunk)
    if not ok_r then
        if err_log then err_log('WARN: failed running ' .. rel_path .. ': ' .. tostring(res)) end
        return nil
    end
    return res
end

local ui = load_submod('replay\\player\\ui.lua')
local plog = (ui and ui.plog) or function() end
local DUMP_DIR = (ui and ui.DUMP_DIR) or ''
local GIZMO_HASHES = load_submod('replay\\unit_filters.lua', plog) or {}

local parser_mod = load_submod('replay\\player\\parser.lua', plog)
local theater_mod_cls = load_submod('replay\\player\\theater.lua', plog)
local puppets_mod_cls = load_submod('replay\\player\\puppets.lua', plog)

local parser = parser_mod and parser_mod.new({
    dump_dir = DUMP_DIR,
    max_inmem_bytes = MAX_INMEM_BYTES,
    plog = plog,
}) or nil

local play = {
    active = false,
    paused = false,
    t = 0,
    max_t = 0,
    speed_idx = 3, -- 1.0x
    anchor_mode = 'anchor',
    spawn_static = true,
    ox = 0, oy = 0, oz = 0,
    puppets = {},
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
    notice = nil,
    notice_until = 0,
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

local puppets = puppets_mod_cls and puppets_mod_cls.new({
    play = play,
    plog = plog,
    gizmo_hashes = GIZMO_HASHES,
    diver_hash = DIVER_HASH,
    missing_unit_hash = MISSING_UNIT_HASH,
    max_spawns_per_frame = MAX_SPAWNS_PER_FRAME,
    parser = parser,
}) or nil

-- Define cleanup_replay before theater_mod.new. theater.stop calls this function.
local theater_mod
local function cleanup_replay(w, reason)
    if play.stream and play.stream.f then
        pcall(play.stream.f.close, play.stream.f)
    end
    local world_api, unit_api = S.World, S.Unit
    if w and world_api and unit_api and type(world_api.destroy_unit) == 'function' then
        if puppets then
            for i = 1, #play.puppets do
                puppets.destroy_puppet(w, play.puppets[i])
            end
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
    if theater_mod then
        theater_mod.state.follow_slot = nil
        theater_mod.state.follow_uid = nil
    end
end

theater_mod = theater_mod_cls and theater_mod_cls.new({
    plog = plog,
    play = play,
    cleanup_replay = cleanup_replay,
    has_nodes = has_nodes,
    find_gameplay_camera = find_gameplay_camera,
    get_key_id = get_key_id,
    is_down = is_down,
}) or nil
local theater = theater_mod and theater_mod.state or {}

local function start_replay(w, now, anchor_mode)
    if not (parser and puppets) then
        play.notice = 'PLAYER SUBMODULES MISSING'
        play.notice_until = now + 5.0
        return
    end
    cleanup_replay(w, 'restart')

    local path, label_or_err = parser.find_latest_replay()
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
            data, perr = parser.load_replay_index(idx_path, path)
        end
    end
    if not data and not perr then
        data, perr = parser.load_replay_file(path)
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
            tick_bin = data.tick_bin, tick_kf = data.tick_kf,
            units_by_id = data.units_by_id,
            k0 = nil, k1 = nil, snap0 = nil, snap1 = nil, seek_warned = false,
        }
        snap1 = parser.read_stream_tick(strm, 1)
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

    local unit_aliases, n_aliases = parser.load_unit_aliases()
    if n_aliases > 0 then
        plog(fmt('Loaded %d HKIK replay unit aliases', n_aliases))
    end
    play.unit_aliases = unit_aliases
    play.skip_cache = {}
    play.logged_hashes = {}

    local terrain_handles = {}
    local tmeta = parser.load_replay_terrain_meta()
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
            local th = puppets.safe_spawn_unit(w, tile.hash, tx_p + tile.lx, ty_p + tile.ly, tz_p + tile.lz,
                0, 0, 0, 1, play.skip_cache, 'terrain', play.logged_hashes)
            if th then
                terrain_handles[#terrain_handles + 1] = th
            end
        end
        plog(fmt('Spawned %d/%d terrain tiles at (%.2f,%.2f,%.2f) anchor=(%.2f,%.2f,%.2f)',
            #terrain_handles, #tmeta.tiles, tx_p, ty_p, tz_p, ax_rec, ay_rec, az_rec))
    end
    play.terrain_handles = terrain_handles

    local spawn_list = {}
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
            for i = 1, #order do
                local it = order[i]
                local u, f0 = it.u, it.f0
                local p, ac = puppets.spawn_puppet_for_unit(w, u, f0.rx + ox, f0.ry + oy, f0.rz + oz,
                    f0.qx, f0.qy, f0.qz, f0.qw)
                if p then
                    spawn_list[#spawn_list + 1] = p
                    puppets_by_id[u.id] = p
                    attach_count = attach_count + ac
                else
                    skipped_units = skipped_units + 1
                end
            end
        end
        plog(fmt('Initial stream puppets: %d spawned (%d skipped, %d attachments)',
            #spawn_list, skipped_units, attach_count))
    else
        local candidates = {}
        for i = 1, #data.units do
            if #data.units[i].frames > 0 then candidates[#candidates + 1] = data.units[i] end
        end
        sort(candidates, function(a, b)
            if a.is_diver ~= b.is_diver then return a.is_diver end
            return #a.frames > #b.frames
        end)
        total_candidates = #candidates
        for i = 1, #candidates do
            local u = candidates[i]
            local p, ac = puppets.spawn_puppet_for_unit(w, u, u.rx[1] + ox, u.ry[1] + oy, u.rz[1] + oz,
                u.qx[1], u.qy[1], u.qz[1], u.qw[1])
            if p then
                spawn_list[#spawn_list + 1] = p
                puppets_by_id[u.id] = p
                attach_count = attach_count + ac
            else
                skipped_units = skipped_units + 1
            end
        end
        plog(fmt('Puppets done: %d/%d spawned (%d skipped, %d attachments)', #spawn_list, #candidates, skipped_units, attach_count))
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
        -- Skip props outside the shrunk terrain bounds (+/-5m). This prevents floating buildings.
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
        local has_set_scale = (type(unit_api.set_local_scale) == 'function')
        local sc = S.Script
        local tc_fn = (type(sc) == 'table' and type(sc.temp_count) == 'function'
            and type(sc.set_temp_count) == 'function') and sc.temp_count or nil
        local stc_fn = tc_fn and sc.set_temp_count or nil
        local tc = tc_fn and tc_fn() or nil
        for i = 1, #s_list do
            local sp = s_list[i]
            if not att_hashes[sp[1]] then
                local static_hash = unit_aliases[sp[1]] or sp[1]
                local sh = puppets.safe_spawn_unit(w, static_hash, sp[2] + ox, sp[3] + oy, sp[4] + oz,
                    sp[5], sp[6], sp[7], sp[8], play.skip_cache, 'static', play.logged_hashes)
                if sh then
                    if has_set_scale and sp[9] and (abs(sp[9] - 1) > 0.005 or abs(sp[10] - 1) > 0.005 or abs(sp[11] - 1) > 0.005) then
                        pcall(unit_api.set_local_scale, sh, 1, S.Vector3(sp[9], sp[10], sp[11]))
                    end
                    static_handles[#static_handles + 1] = sh
                end
            end
            if tc then stc_fn(tc) end
        end
        plog(fmt('Spawned %d/%d static props (%d out-of-bounds clipped).', #static_handles, #data.statics, clipped))
    end
    play.static_handles = static_handles

    plog(fmt('Started playback: %d/%d units active (%d skipped), max_t=%.2fs',
        #spawn_list, total_candidates, skipped_units, data.max_t))

    if not data.streaming and #spawn_list == 0 then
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
    play.puppets = spawn_list
    play.puppets_by_id = puppets_by_id
    play.static_handles = static_handles
    play.terrain_handles = terrain_handles
    play.skipped_hashes = skipped_units
    play.total_units = total_candidates
end

local function step_playback(w, dt)
    if not (play.active and puppets) then return end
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
        puppets.step_stream_playback(ctx, play.t)
        return
    end

    local t = play.t
    local alive_puppets = {}
    for i = 1, #play.puppets do
        local p = play.puppets[i]
        local ok_a, alive = pcall(unit_api.alive, p.handle)
        if ok_a and alive then
            alive_puppets[#alive_puppets + 1] = p
            local ok_up, err_up = pcall(puppets.update_puppet, ctx, p, t)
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

local next_scrub_rep = 0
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
            if theater_mod then theater_mod.stop(nil, true) end
            cleanup_replay(nil, 'world_reset')
            if ui then ui.reset_gui() end
        end
        active_world = w
    end

    local kb = S.Keyboard

    if not (w and n_units >= 150) then
        if theater.active and theater_mod then theater_mod.stop(w) end
        if play.active then cleanup_replay(w, 'world_inactive') end
        if ui then ui.drop_gui(w) end
        return
    end

    if type(kb) == 'table' and type(kb.pressed) == 'function' then
        local f7_id = get_key_id(kb, 'f7', kb.F7 or 20)
        local f8_id = get_key_id(kb, 'f8', kb.F8 or 21)
        local f9_id = get_key_id(kb, 'f9', kb.F9 or 22)
        local f10_id = get_key_id(kb, 'f10', kb.F10 or 23)
        local f11_id = get_key_id(kb, 'f11', kb.F11 or 24)
        local up_id = get_key_id(kb, 'up', kb.UP or 3)
        local down_id = get_key_id(kb, 'down', kb.DOWN or 4)
        local left_id = get_key_id(kb, 'left', kb.LEFT or 1)
        local right_id = get_key_id(kb, 'right', kb.RIGHT or 2)
        local p_id = get_key_id(kb, 'p')
        local spd_dn_id = get_key_id(kb, 'u')
        local spd_up_id = get_key_id(kb, 'o')
        local sc_l_id = get_key_id(kb, 'comma') or get_key_id(kb, ',')
        local sc_r_id = get_key_id(kb, 'period') or get_key_id(kb, '.')

        if f9_id and kb.pressed(f9_id) == true then
            if theater.active and theater_mod then
                theater_mod.stop(w)
                play.notice = 'THEATER STAGE: OFF'
                play.notice_until = now + 3.0
            elseif theater_mod and theater_mod.start(w) then
                theater.auto = false
                play.notice = 'THEATER STAGE +500M (WASD + RMB LOOK)'
                play.notice_until = now + 4.0
            end
        elseif f7_id and kb.pressed(f7_id) == true then
            if play.active then
                local exit_theater = (theater.active and theater.auto)
                cleanup_replay(w, 'user_stop')
                if exit_theater and theater_mod then
                    theater_mod.stop(w)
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
                elseif theater_mod and theater_mod.is_ship_world() then
                    if theater_mod.start(w) then
                        theater.auto = true
                        start_replay(w, now, 'theater')
                    else
                        start_replay(w, now, 'anchor')
                    end
                else
                    start_replay(w, now, 'original')
                end
            end
        elseif ((f8_id and kb.pressed(f8_id) == true) or (p_id and kb.pressed(p_id) == true)) and play.active then
            play.paused = not play.paused
        elseif f10_id and kb.pressed(f10_id) == true then
            play.spawn_static = not play.spawn_static
            play.notice = play.spawn_static and 'STATIC PROPS: ON (NEXT F7)' or 'STATIC PROPS: OFF'
            play.notice_until = now + 3.0
        elseif f11_id and kb.pressed(f11_id) == true and theater.active and theater_mod and theater_mod.cycle_light then
            play.notice = theater_mod.cycle_light()
            play.notice_until = now + 3.0
        elseif ((up_id and kb.pressed(up_id) == true) or (spd_up_id and kb.pressed(spd_up_id) == true)) and play.active then
            play.speed_idx = min(#SPEEDS, play.speed_idx + 1)
        elseif ((down_id and kb.pressed(down_id) == true) or (spd_dn_id and kb.pressed(spd_dn_id) == true)) and play.active then
            play.speed_idx = max(1, play.speed_idx - 1)
        end

        if play.active then
            if theater.active and theater_mod then
                for slot = 1, 4 do
                    local kid = get_key_id(kb, tostring(slot))
                    if kid and kb.pressed(kid) == true then
                        local divers = theater_mod.get_active_divers()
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
            local ld = (left_id and is_down(kb, left_id)) or (sc_l_id and is_down(kb, sc_l_id))
            local rd = (right_id and is_down(kb, right_id)) or (sc_r_id and is_down(kb, sc_r_id))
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
        if theater.active and theater_mod then pcall(theater_mod.step_cam, dt, kb) end
        if ui then
            local mode_lbl = play.anchor_mode == 'theater'
                and (theater.follow_slot and ('THEATER P' .. theater.follow_slot) or 'THEATER')
                or (play.anchor_mode == 'original' and 'ORIG' or 'ANCHOR')
            local banner = (play.notice and now < play.notice_until) and play.notice or fmt('%s %s/%s | %.2fX | %d/%dU %dP [%s]',
                play.paused and 'PAUSE' or 'PLAY',
                ui.fmt_clock(play.t), ui.fmt_clock(play.max_t),
                SPEEDS[play.speed_idx],
                #play.puppets, play.total_units, #play.static_handles, mode_lbl)
            pcall(ui.draw_toast, w, banner, play.paused and 'pause' or 'play')
        end
    else
        if theater.active and theater_mod then pcall(theater_mod.step_cam, dt, kb) end
        if ui and play.notice and now < play.notice_until then
            pcall(ui.draw_toast, w, play.notice, 'info')
        end
    end
end

local function shutdown(w)
    local ww = w or active_world
    if theater_mod then theater_mod.stop(ww) end
    cleanup_replay(ww, 'shutdown')
    if ui then ui.drop_gui(ww) end
end

local function on_world_reset(w)
    if theater_mod then theater_mod.stop(nil, true) end
    cleanup_replay(nil, 'world_reset')
    if ui then ui.reset_gui() end
end

local function is_busy()
    return play.active or theater.active or (play.notice ~= nil and clock() < play.notice_until)
end

local function render()
    if theater.active and theater_mod then
        pcall(theater_mod.apply_cam)
    end
    if play.active and active_world and puppets then
        pcall(puppets.repin_drifting_puppets, active_world)
    end
end

local _env = getfenv(1)
_env.init = function() end
_env.update = update
_env.render = render
_env.shutdown = shutdown

local player_mod = {
    update = update,
    render = render,
    shutdown = shutdown,
    on_world_reset = on_world_reset,
    is_busy = is_busy,
    mod_root = MOD_ROOT,
    set_notice = function(msg, secs)
        play.notice = msg
        play.notice_until = clock() + (secs or 4.0)
    end,
}

-- Optional opt-in dev hook slot (gitignored under hooks/).
if type(HD2_MOD_ROOT) == 'string' and type(io_) == 'table' and type(io_.open) == 'function' then
    local ok_h, hf = pcall(io_.open, HD2_MOD_ROOT .. '\\hooks\\player_hook.lua', 'r')
    if ok_h and hf then
        local hsrc = hf:read('*a')
        hf:close()
        local hchunk = loadstring(hsrc, '@PLAYER_HOOK')
        if hchunk then
            local ok_m, hmod = pcall(hchunk)
            if ok_m and type(hmod) == 'table' then
                if type(hmod.wrap) == 'function' then
                    pcall(hmod.wrap, player_mod)
                elseif type(hmod.run) == 'function' then
                    pcall(hmod.run, player_mod)
                end
            end
        end
    end
end

_env.update = player_mod.update
_env.render = player_mod.render
_env.shutdown = player_mod.shutdown

return player_mod
