-- ============================================================================
-- HD2 REPLAY PLAYER - CLEAN SPACE THEATER & 6-DOF FREE-CAM / DIVER FOLLOW
-- ============================================================================

local M = {}

local G = _G
local S = rawget(G, 'stingray') or {}
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local table_ = rawget(G, 'table') or {}

local type, tostring, pcall = type, tostring, pcall
local min, max, sin, cos = math_.min, math_.max, math_.sin, math_.cos
local fmt = string_.format
local sort = table_.sort

local THEATER_LIGHT_HASH = '74915d42174457c4'
local LIGHT_PRESETS = {
    { i = 400000,  label = 'LIGHT: DAY' },
    { i = 750000,  label = 'LIGHT: BRIGHT' },
    { i = 1200000, label = 'LIGHT: HIGH' },
    { i = 250000,  label = 'LIGHT: SOFT' },
    { i = 150000,  label = 'LIGHT: DIM' },
    { i = 0,       label = 'LIGHT: OFF' },
}

function M.new(deps)
    local plog = deps.plog or function() end
    local play = deps.play
    local cleanup_replay = deps.cleanup_replay
    local has_nodes = deps.has_nodes
    local find_gameplay_camera = deps.find_gameplay_camera
    local get_key_id = deps.get_key_id
    local is_down = deps.is_down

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
        lights = {},
        light_preset_idx = 1,
    }

    local function is_ship_world()
        -- The Ship has 11 worlds. A planet mission has 7 worlds.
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
        pcall(S.Unit.set_local_position, theater.cam_u, theater.cam_node,
            S.Vector3(theater.px, theater.py, theater.pz))
        if S.Quaternion and type(S.Quaternion.look) == 'function' then
            local ok_l, q = pcall(S.Quaternion.look, S.Vector3(fx, fy, fz), S.Vector3(0, 0, 1))
            if ok_l and q then
                pcall(S.Unit.set_local_rotation, theater.cam_u, theater.cam_node, q)
            end
        end
        pcall(S.World.update_unit, theater.w, theater.cam_u)
    end

    local function apply_theater_light()
        if not (theater.active and theater.w and S.Unit and #theater.lights > 0) then return end
        local p = LIGHT_PRESETS[theater.light_preset_idx] or LIGHT_PRESETS[1]
        local lz = max(theater.pz + 55.0, theater.stage_z + 65.0)
        for li = 1, #theater.lights do
            local item = theater.lights[li]
            local lu = item.u
            local ok_a, alive = false, false
            if lu then
                ok_a, alive = pcall(S.Unit.alive, lu)
            end
            if ok_a and alive then
                if S.Vector3 then
                    pcall(S.Unit.set_local_position, lu, 1,
                        S.Vector3(theater.px + item.dx, theater.py + item.dy, lz))
                end
                if item.l and S.Light then
                    if type(S.Light.set_enabled) == 'function' then
                        pcall(S.Light.set_enabled, item.l, p.i > 0)
                    end
                    if p.i > 0 and type(S.Light.set_intensity) == 'function' then
                        pcall(S.Light.set_intensity, item.l, p.i * item.mult)
                    end
                end
                if S.World and type(S.World.update_unit) == 'function' then
                    pcall(S.World.update_unit, theater.w, lu)
                end
            end
        end
    end

    local function cycle_light()
        theater.light_preset_idx = (theater.light_preset_idx % #LIGHT_PRESETS) + 1
        local p = LIGHT_PRESETS[theater.light_preset_idx]
        if theater.active then
            apply_theater_light()
        end
        return p.label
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
            if #theater.lights > 0 and S.World and type(S.World.destroy_unit) == 'function' then
                for li = 1, #theater.lights do
                    local lu = theater.lights[li].u
                    if lu then
                        local ok_la, lalive = pcall(S.Unit.alive, lu)
                        if ok_la and lalive then
                            pcall(S.World.destroy_unit, ww, lu)
                        end
                    end
                end
            end
        end
        theater.active = false
        theater.auto = false
        theater.w = nil
        theater.worlds = {}
        theater.hidden = {}
        theater.scatter_was = nil
        theater.cam_u = nil
        theater.lights = {}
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
                        -- Keep large sky domes (>= 4000m) visible in Theater.
                        local is_sky = false
                        local ok_bx, _, hext = pcall(S.Unit.box, u)
                        if ok_bx and hext then
                            local hx, hy, hz = S.Vector3.to_elements(hext)
                            if type(hx) == 'number' and max(hx, hy, hz) >= 4000 then is_sky = true end
                        end
                        if not is_sky then
                            -- Per-mesh visibility avoids unhiding unit-hidden Ship modules on restore.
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

        theater.lights = {}
        if S.IdString64 and type(S.IdString64.from_hex) == 'function'
            and S.Application and type(S.Application.can_get) == 'function'
            and S.Vector3 and S.Quaternion then
            local ok_h, h64 = pcall(S.IdString64.from_hex, THEATER_LIGHT_HASH)
            local ok_cg, can_get = false, false
            if ok_h and h64 then
                ok_cg, can_get = pcall(S.Application.can_get, 'unit', h64)
            end
            if ok_cg and can_get then
                -- Keep canopy >=65m above stage while staying inside the clustered light grid (~110m from camera).
                local lz = max(theater.pz + 55.0, theater.stage_z + 65.0)
                local specs = {
                    { role = 'key',     mult = 1.00, dx =  65.0, dy = -65.0 },
                    { role = 'fill_nw', mult = 0.55, dx = -65.0, dy =  65.0 },
                    { role = 'fill_ne', mult = 0.45, dx =  65.0, dy =  65.0 },
                    { role = 'fill_sw', mult = 0.45, dx = -65.0, dy = -65.0 },
                }
                for si = 1, #specs do
                    local sp = specs[si]
                    local ok_sp, lu = pcall(S.World.spawn_unit, w, h64,
                        S.Vector3(theater.px + sp.dx, theater.py + sp.dy, lz),
                        S.Quaternion.from_elements(0, 0, 0, 1))
                    if ok_sp and lu then
                        -- Hide the light unit's wireframe editor gizmo meshes.
                        local ok_nm, nm = pcall(S.Unit.num_meshes, lu)
                        if ok_nm and type(nm) == 'number' and nm > 0 then
                            for mi = 1, nm do
                                pcall(S.Unit.set_mesh_visibility, lu, mi, false)
                            end
                        end
                        local ll = nil
                        if type(S.Unit.num_lights) == 'function' and type(S.Unit.light) == 'function' then
                            local ok_nl, nl = pcall(S.Unit.num_lights, lu)
                            if ok_nl and type(nl) == 'number' and nl > 0 then
                                local ok_l, lobj = pcall(S.Unit.light, lu, 1)
                                if ok_l and lobj then
                                    ll = lobj
                                    if S.Light then
                                        -- On HD2 omni lights, falloff_start is the effective radius.
                                        if type(S.Light.set_falloff_start) == 'function' then
                                            pcall(S.Light.set_falloff_start, ll, 500.0)
                                        end
                                        if type(S.Light.set_fade_distance) == 'function' then
                                            pcall(S.Light.set_fade_distance, ll, 2000.0)
                                        end
                                        if type(S.Light.set_cull_distance) == 'function' then
                                            pcall(S.Light.set_cull_distance, ll, 3000.0)
                                        end
                                    end
                                end
                            end
                        end
                        theater.lights[#theater.lights + 1] = {
                            u = lu, l = ll, role = sp.role, mult = sp.mult,
                            dx = sp.dx, dy = sp.dy,
                        }
                    end
                end
                if #theater.lights > 0 then
                    apply_theater_light()
                end
                plog('theater_light_spawn: ok count=' .. tostring(#theater.lights))
            else
                plog('theater_light_spawn: skipped (run build_replay to pack)')
            end
        end

        apply_theater_cam()
        return true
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

            local ms = S.Mouse
            if ms and type(ms.button) == 'function' and type(ms.button_index) == 'function' then
                local ok_i, r_id = pcall(ms.button_index, 'right')
                if ok_i and type(r_id) == 'number' and r_id >= 0 then
                    local ok_b, down = pcall(ms.button, r_id)
                    if ok_b and type(down) == 'number' and down > 0.5
                        and type(ms.axis_index) == 'function' and type(ms.axis) == 'function' then
                        local ok_ai, m_id = pcall(ms.axis_index, 'mouse')
                        if ok_ai and type(m_id) == 'number' and m_id >= 0 then
                            local ok_a, mv = pcall(ms.axis, m_id)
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
        if #theater.lights > 0 then apply_theater_light() end
    end

    return {
        state = theater,
        is_ship_world = is_ship_world,
        apply_cam = apply_theater_cam,
        cycle_light = cycle_light,
        start = start_theater,
        stop = stop_theater,
        get_active_divers = get_active_divers,
        step_cam = step_theater_cam,
    }
end

return M
