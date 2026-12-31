-- ============================================================================
-- HD2 REPLAY PLAYER - PUPPET SPAWNING, ATTACHMENT RIGGING & BONE INTERPOLATION
-- ============================================================================

local M = {}

local G = _G
local S = rawget(G, 'stingray') or {}
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local table_ = rawget(G, 'table') or {}

local type, tostring, pcall = type, tostring, pcall
local min, abs = math_.min, math_.abs
local fmt = string_.format
local sort, concat = table_.sort, table_.concat

local DIVER_GIBS_MAT_HASH = 'a781f50f508ed81b'

local function unit_has_material(u, target_hex)
    if not (u and target_hex and S.Unit and S.Mesh and S.Material and S.IdString64) then return false end
    if type(S.Unit.num_meshes) ~= 'function' or type(S.Unit.mesh) ~= 'function'
        or type(S.Mesh.num_materials) ~= 'function' or type(S.Mesh.material) ~= 'function'
        or type(S.Material.id64) ~= 'function' or type(S.IdString64.to_hex) ~= 'function' then
        return false
    end
    local ok_nm, nm = pcall(S.Unit.num_meshes, u)
    if not (ok_nm and type(nm) == 'number') then return false end
    for mi = 1, nm do
        local ok_m, m = pcall(S.Unit.mesh, u, mi)
        if ok_m and m then
            local ok_mc, mc = pcall(S.Mesh.num_materials, m)
            if ok_mc and type(mc) == 'number' then
                for ki = 1, mc do
                    local ok_mt, mat = pcall(S.Mesh.material, m, ki)
                    if ok_mt and mat then
                        local ok_id, mid = pcall(S.Material.id64, mat)
                        if ok_id and mid then
                            local ok_hx, hs = pcall(S.IdString64.to_hex, mid)
                            if ok_hx and type(hs) == 'string' and hs:lower() == target_hex then return true end
                        end
                    end
                end
            end
        end
    end
    return false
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

-- Align an attachment without a hips bone to parent bone h_ni in parent-local space.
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

-- Move the cape cloth node from the live h_ref_ni pose into the cloth parent space.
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

function M.new(deps)
    local play = deps.play
    local plog = deps.plog
    local gizmo_hashes = deps.gizmo_hashes
    local diver_hash = deps.diver_hash
    local missing_unit_hash = deps.missing_unit_hash
    local max_spawns_per_frame = deps.max_spawns_per_frame
    local find_bracket = deps.parser.find_bracket
    local ensure_stream_bracket = deps.parser.ensure_stream_bracket
    local temp_count_fn = (S.Script and type(S.Script.temp_count) == 'function'
        and type(S.Script.set_temp_count) == 'function') and S.Script.temp_count or nil
    local set_temp_count_fn = temp_count_fn and S.Script.set_temp_count or nil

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
                            -- Unlink the child unit before World.destroy_unit to prevent an invalid link on parent h.
                            pcall(world_api.unlink_unit, w, ah)
                        end
                        pcall(world_api.destroy_unit, w, ah)
                    end
                end
            end
        end
    end

    local function safe_spawn_unit(w, hash_hex, x, y, z, qx, qy, qz, qw, skip_cache, log_tag, logged_hashes)
        if skip_cache[hash_hex] then return nil end
        if gizmo_hashes[hash_hex] then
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
        if type(dn) == 'string' and dn:find(missing_unit_hash, 1, true) then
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
        local fbx_node = nil
        if type(unit_api.scene_graph_parent) == 'function' then
            local ok_fh, has_f = pcall(unit_api.has_node, h, 'FbxAxisSystem_ConvertNode')
            if ok_fh and has_f then
                local ok_fn, fni = pcall(unit_api.node, h, 'FbxAxisSystem_ConvertNode')
                if ok_fn and type(fni) == 'number' and fni >= 1 then fbx_node = fni end
            end
        end
        for j = 1, n_bones do
            local bn = u.rig.names[j]
            local ok_hn, has_n = pcall(unit_api.has_node, h, bn)
            if ok_hn and has_n then
                local ok_ni, ni = pcall(unit_api.node, h, bn)
                if ok_ni and type(ni) == 'number' and ni > 1 then
                    local skip_fbx = false
                    if fbx_node then
                        -- Skip direct children of FbxAxisSystem_ConvertNode so bind-pose axis conversion stays intact.
                        local ok_sp, sp = pcall(unit_api.scene_graph_parent, h, ni)
                        if ok_sp and sp == fbx_node then skip_fbx = true end
                    end
                    if not skip_fbx then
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
            else
                node_ids[j] = false
            end
        end

        local att_list = {}
        local att_spawned = 0
        if u.attachments and #u.attachments > 0 then
            for ai = 1, #u.attachments do
                local ahash = play.unit_aliases[u.attachments[ai]] or u.attachments[ai]
                local ah = safe_spawn_unit(w, ahash, rx, ry, rz, qx, qy, qz, qw,
                    play.skip_cache, 'attach', play.logged_hashes)
                if ah and u.is_diver and unit_has_material(ah, DIVER_GIBS_MAT_HASH) then
                    if S.World and type(S.World.destroy_unit) == 'function' then
                        pcall(S.World.destroy_unit, w, ah)
                    end
                    play.skip_cache[ahash] = true
                    if not play.diag_logged['gibs_' .. ahash] then
                        play.diag_logged['gibs_' .. ahash] = true
                        plog('Skipped diver gibs undergarment: ' .. ahash)
                    end
                    ah = nil
                end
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
                    local linked = false
                    local raw_att_hash = u.attachments[ai]
                    local off = u.attach_offsets and (u.attach_offsets[raw_att_hash] or u.attach_offsets[ahash]) or nil
                    -- Only link multi-bone rigged attachments; 1-node static-physics props can crash C++ on link_unit.
                    if (u.is_diver or matched >= 2) and S.World and type(S.World.link_unit) == 'function' then
                        local ok_lnk = pcall(S.World.link_unit, w, ah, 1, h, 1)
                        if ok_lnk then
                            linked = true
                            -- After link_unit, node 1 uses parent-local coordinates. Set bone-matched gear to origin, or rigid parts to their recorded offset.
                            if matched == 0 and off then
                                pcall(unit_api.set_local_position, ah, 1, S.Vector3(off[1], off[2], off[3]))
                            else
                                pcall(unit_api.set_local_position, ah, 1, S.Vector3(0, 0, 0))
                            end
                            pcall(unit_api.set_local_rotation, ah, 1, S.Quaternion.from_elements(0, 0, 0, 1))
                        end
                    end
                    -- Cape cloth meshes (for example, node 42) attach to an unrecorded root node, not cape1.
                    -- Save the bind-pose offset from cape1 as plain Lua numbers. Do not store Stingray math objects across frames.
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
                                end
                            end
                        end
                    end
                    att_list[#att_list + 1] = {
                        handle = ah, hash = ahash, node_ids = a_nodes,
                        top_j = top_j, top_ani = top_ani, top_hni = top_hni, top_pni = top_pni,
                        has_cape = has_cape, cape_node = att_cape_node, cape3_node = att_cape3_node,
                        linked = linked, off = off,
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
        }, att_spawned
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
                        local apos = rpos
                        local off = att.off
                        if off then
                            local ox, oy, oz = off[1], off[2], off[3]
                            local tx = 2 * (qy * oz - qz * oy)
                            local ty = 2 * (qz * ox - qx * oz)
                            local tz = 2 * (qx * oy - qy * ox)
                            local wox = ox + qw * tx + (qy * tz - qz * ty)
                            local woy = oy + qw * ty + (qz * tx - qx * tz)
                            local woz = oz + qw * tz + (qx * ty - qy * tx)
                            apos = v3_api(rx + wox, ry + woy, rz + woz)
                        end
                        if not pcall(set_pos_fn, ah, 1, apos) then
                            pcall(unit_api.set_local_position, ah, 1, apos)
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
        local tc_spawn = temp_count_fn and temp_count_fn() or nil
        for pass = 1, 2 do
            local list = (pass == 1) and miss_boned or miss_root
            for i = 1, #list do
                if spawned >= max_spawns_per_frame then break end
                local it = list[i]
                local p = spawn_puppet_for_unit(ctx.w, it.u, it.f0.rx + ctx.ox, it.f0.ry + ctx.oy, it.f0.rz + ctx.oz,
                    it.f0.qx, it.f0.qy, it.f0.qz, it.f0.qw)
                if p then
                    p.just_spawned = true
                    alive_puppets[#alive_puppets + 1] = p
                    play.puppets_by_id[it.u.id] = p
                    spawned = spawned + 1
                end
                if tc_spawn then set_temp_count_fn(tc_spawn) end
            end
        end

        play.puppets = alive_puppets
        local tc_up = temp_count_fn and temp_count_fn() or nil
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
            if tc_up then set_temp_count_fn(tc_up) end
        end
    end

    -- Run in render() after Havok updates to keep drifting dynamic units at their recorded pose.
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
        local tc = temp_count_fn and temp_count_fn() or nil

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
            if tc then set_temp_count_fn(tc) end
        end
    end

    return {
        destroy_puppet = destroy_puppet,
        safe_spawn_unit = safe_spawn_unit,
        spawn_puppet_for_unit = spawn_puppet_for_unit,
        update_puppet = update_puppet,
        step_stream_playback = step_stream_playback,
        repin_drifting_puppets = repin_drifting_puppets,
    }
end

return M
