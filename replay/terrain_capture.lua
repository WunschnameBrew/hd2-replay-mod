-- terrain_capture.lua
-- Clean top-down-only offscreen GPU terrain capture (no angled ring shots).
-- Uses independent cam2 + Viewport + ShadingEnvironment inside on_render() (1 shot/frame).
-- Never moves gameplay cam1. Plain Lua 5.1, plain ASCII only.
--
-- Shots (in order, so gbuffer0 never has stale angled bleed):
--   1. top_bare       (0, 0, rz+1350), top-down, bare=true
--   2. local_top_bare (rx, ry, rz+280), top-down, bare=true
--   3..6. grid_bare_0..3 (+/-280, +/-280, rz+550), top-down, bare=true
--   7. top_full       (0, 0, rz+1350), top-down, bare=false (unless opts.include_top_full == false)
--
-- Outputs (%LOCALAPPDATA%\hd2dumps\):
--   terrain_capture.txt        - Timestamped log (flushed per line)
--   terrain_meta.txt           - Exact pose + basis + DDS w/h per shot
--   terrain_<name>_depth.dds   - R32_FLOAT linear_depth (view-space meters)
--   terrain_<name>_gb0.dds     - RGBA8 header / BGRA8 linear gbuffer0 albedo

local G = _G
local S = rawget(G, 'stingray') or {}
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local os_ = rawget(G, 'os')
local io_ = rawget(G, 'io')

local type, pcall = type, pcall
local max = math_.max
local sub, fmt = string_.sub, string_.format
local clock = (type(os_) == 'table' and type(os_.clock) == 'function') and os_.clock or function() return 0 end

local DIVER_HASH = '4d1c334d294dfa97'
local GAMEPLAY_CAM_HASH = '465f4895f3dc98d1'
local S45 = 0.7071067811865476
local MAX_FRAMES = 300
local PREP_PER_FRAME = 1500
local SHOT_GAP_FRAMES = 4

local M = {}

function M.get_dump_dir()
  if type(os_) == 'table' and type(os_.getenv) == 'function' then
    local ok, d = pcall(os_.getenv, 'LOCALAPPDATA')
    if ok and type(d) == 'string' and d ~= '' then
      return d .. '\\hd2dumps\\'
    end
  end
  return ''
end

function M.is_finite(v)
  return type(v) == 'number' and v == v and v > -1e9 and v < 1e9
end

function M.open_file(path, mode)
  if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return nil end
  local ok, f = pcall(io_.open, path, mode)
  if ok and f ~= nil then return f end
  return nil
end

function M.safe_val(v)
  if v == nil then return 'nil' end
  local tv = type(v)
  if tv == 'string' or tv == 'number' or tv == 'boolean' then
    return v == true and 'true' or (v == false and 'false' or '' .. v)
  end
  return '<' .. tv .. '>'
end

function M.u32(s, off)
  local b1, b2, b3, b4 = string_.byte(s, off, off + 3)
  if not b4 then return -1 end
  return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

function M.dds_dims_info(path)
  local f = M.open_file(path, 'rb')
  if not f then return 0, 0, 'missing' end
  local ok_s, sz = pcall(f.seek, f, 'end')
  pcall(f.seek, f, 'set', 0)
  local ok_r, hdr = pcall(f.read, f, 148)
  pcall(f.close, f)
  if not (ok_s and type(sz) == 'number') then return 0, 0, 'exists' end
  if ok_r and type(hdr) == 'string' and #hdr >= 128 and sub(hdr, 1, 4) == 'DDS ' then
    local h = M.u32(hdr, 13)
    local w = M.u32(hdr, 17)
    local fourcc = sub(hdr, 85, 88)
    if fourcc == 'DX10' and #hdr >= 132 then
      local dxgi = M.u32(hdr, 129)
      return w, h, fmt('%dB DDS %dx%d DX10 dxgi=%d', sz, w, h, dxgi)
    end
    return w, h, fmt('%dB DDS %dx%d fourcc=%s', sz, w, h, fourcc)
  end
  return 0, 0, fmt('%dB non-DDS', sz)
end

function M.read_vec3(v)
  if v == nil or not S.Vector3 or type(S.Vector3.to_elements) ~= 'function' then return nil, nil, nil end
  local ok, x, y, z = pcall(S.Vector3.to_elements, v)
  if ok and M.is_finite(x) and M.is_finite(y) and M.is_finite(z) then return x, y, z end
  return nil, nil, nil
end

function M.has_nodes(u, need)
  if u == nil or not S.Unit then return false end
  local ok_a, alive = pcall(S.Unit.alive, u)
  if not (ok_a and alive) then return false end
  if type(S.Unit.num_scene_graph_items) == 'function' then
    local ok_n, n = pcall(S.Unit.num_scene_graph_items, u)
    if not (ok_n and type(n) == 'number' and n >= (need or 1)) then return false end
  end
  return true
end

-- Straight-down -Z quaternion constructed fresh per frame (Quaternion.look has a +Z singularity).
function M.make_topdown_quat()
  return S.Quaternion.from_elements(-S45, 0.0, 0.0, S45)
end

local function start_terrain_capture(opts)
  if not S or not S.Application then S = rawget(G, 'stingray') or {} end
  local include_top_full = not (type(opts) == 'table' and opts.include_top_full == false)

  local C = {
    t_start = clock(),
    dump_dir = M.get_dump_dir(),
    rx = 0.0, ry = 0.0, rz = 0.0,
    has_diver = false,
    shot_idx = 1,
    frames = 0,
    ok_shots = 0,
    done = false,
    hidden = {},
    hide_list = {},
    prep_done = false,
    prep_units = nil,
    prep_i = 1,
    prep_meshes = 0,
    cooldown = 0,
    is_hidden = false,
    scatter_was = nil,
    vfov = 0.96,
    shots = {},
    reason = 'pending',
  }
  C.log_path = C.dump_dir .. 'terrain_capture.txt'
  C.meta_path = C.dump_dir .. 'terrain_meta.txt'
  C.lf = M.open_file(C.log_path, 'w')

  function C.log(msg)
    if C.lf == nil then return end
    pcall(function()
      C.lf:write(M.safe_val(msg) .. '\n')
      C.lf:flush()
    end)
  end

  function C.close_files()
    if C.mf ~= nil then
      pcall(function() C.mf:flush(); C.mf:close() end)
      C.mf = nil
    end
    if C.lf ~= nil then
      pcall(function() C.lf:flush(); C.lf:close() end)
      C.lf = nil
    end
  end

  C.log('==================================================')
  C.log('HD2 Top-Down Offscreen GPU Terrain Capture')
  if type(os_) == 'table' and type(os_.date) == 'function' then
    local ok_d, ds = pcall(os_.date, '%Y-%m-%d %H:%M:%S')
    if ok_d then C.log('Time: ' .. M.safe_val(ds)) end
  end
  C.log('==================================================')

  local function fail_runner(why)
    C.done = true
    C.reason = why
    C.log('ERR: ' .. M.safe_val(why))
    C.close_files()
    return {
      is_terrain_capture = true,
      on_render = function() end,
      step = function() return true end,
      abort = function() end,
      is_done = function() return true end,
      summary = function() return { ok = 0, total = 0, reason = C.reason } end,
    }
  end

  if not (S.Application and S.World and S.Unit and S.Camera and S.Vector3 and S.Quaternion) then
    return fail_runner('missing core Stingray tables')
  end

  if type(S.Application.render_world) ~= 'function' or type(S.Application.save_render_target) ~= 'function' then
    return fail_runner('Application.render_world or save_render_target unavailable')
  end

  local ok_mw, main_w = pcall(S.Application.main_world)
  if not (ok_mw and main_w ~= nil) then
    return fail_runner('Application.main_world() unavailable')
  end
  C.main_w = main_w

  -- Locate gameplay cam1 first so multiplayer diver selection picks the local diver.
  do
    local fallback_u, fallback_c = nil, nil
    local fallback_x, fallback_y, fallback_z = nil, nil, nil
    local c1x, c1y, c1z
    local ok_wu, wus = pcall(S.World.units, C.main_w)
    if ok_wu and type(wus) == 'table' then
      for i = 1, #wus do
        local u = wus[i]
        if M.has_nodes(u, 1) then
          local ok_nc, nc = pcall(S.Unit.num_cameras, u)
          if ok_nc and type(nc) == 'number' and nc > 0 then
            local ok_c, c = pcall(S.Unit.camera, u, 1)
            if ok_c and c ~= nil then
              local ok_p, cp = pcall(S.Camera.world_position, c)
              local px, py, pz
              if ok_p and cp ~= nil then px, py, pz = M.read_vec3(cp) end
              local ok_dn, dn = pcall(S.Unit.debug_name, u)
              if type(dn) == 'string' and string_.lower(dn):find(GAMEPLAY_CAM_HASH, 1, true) then
                C.cam1_u, C.cam1 = u, c
                c1x, c1y, c1z = px, py, pz
                break
              elseif fallback_u == nil then
                fallback_u, fallback_c = u, c
                fallback_x, fallback_y, fallback_z = px, py, pz
              end
            end
          end
        end
      end
    end

    if C.cam1_u == nil and fallback_u ~= nil then
      C.cam1_u, C.cam1 = fallback_u, fallback_c
      c1x, c1y, c1z = fallback_x, fallback_y, fallback_z
    end
    if C.cam1_u == nil or C.cam1 == nil then
      return fail_runner('no gameplay camera unit found')
    end

    if S.IdString64 and type(S.IdString64.from_hex) == 'function' and type(S.World.units_by_resource) == 'function' then
      local ok_h, h64 = pcall(S.IdString64.from_hex, DIVER_HASH)
      if ok_h and h64 ~= nil then
        local ok_d, divers = pcall(S.World.units_by_resource, C.main_w, h64)
        if ok_d and type(divers) == 'table' then
          local best_d2 = 1e18
          for i = 1, #divers do
            local du = divers[i]
            if M.has_nodes(du, 1) then
              local ok_p, vp = pcall(S.Unit.world_position, du, 1)
              if ok_p and vp ~= nil then
                local dx, dy, dz = M.read_vec3(vp)
                if dx ~= nil then
                  local d2 = (c1x ~= nil)
                    and ((dx - c1x)^2 + (dy - c1y)^2 + (dz - c1z)^2)
                    or 0.0
                  if not C.has_diver or d2 < best_d2 then
                    best_d2 = d2
                    C.rx, C.ry, C.rz, C.has_diver = dx, dy, dz, true
                    if c1x == nil then break end
                  end
                end
              end
            end
          end
        end
      end
    end

    if not C.has_diver and c1x ~= nil then
      C.rx, C.ry, C.rz = c1x, c1y, c1z
    end

    local ok_dn, dn = pcall(S.Unit.debug_name, C.cam1_u)
    local cam1_dn = (ok_dn and type(dn) == 'string') and dn or '?'
    local cam_hex = cam1_dn:match('#ID%[(%x+)%]')
    local cam_id64
    if cam_hex and S.IdString64 and type(S.IdString64.from_hex) == 'function' then
      local ok_id, id = pcall(S.IdString64.from_hex, cam_hex)
      if ok_id and id ~= nil then cam_id64 = id end
    end
    if cam_id64 == nil and type(S.Unit.name_hash) == 'function' then
      local ok_nh, nh = pcall(S.Unit.name_hash, C.cam1_u)
      if ok_nh and nh ~= nil then cam_id64 = nh end
    end
    if cam_id64 == nil then
      return fail_runner('could not resolve cam_id64 from ' .. cam1_dn)
    end
    C.cam_id64 = cam_id64
    C.log(fmt('Diver ref: (%.3f, %.3f, %.3f) has_diver=%s cam1=%s',
      C.rx, C.ry, C.rz, M.safe_val(C.has_diver), cam1_dn))
  end

  -- Build top-down-only shot list (plain numbers only).
  do
    local rx, ry, rz = C.rx, C.ry, C.rz
    local shots = {
      { name = 'top_bare',       x = 0.0,    y = 0.0,    z = rz + 1350.0, topdown = true, bare = true },
      { name = 'local_top_bare', x = rx,     y = ry,     z = rz + 280.0,  topdown = true, bare = true },
      { name = 'grid_bare_0',    x = -280.0, y = -280.0, z = rz + 550.0,  topdown = true, bare = true },
      { name = 'grid_bare_1',    x = 280.0,  y = -280.0, z = rz + 550.0,  topdown = true, bare = true },
      { name = 'grid_bare_2',    x = -280.0, y = 280.0,  z = rz + 550.0,  topdown = true, bare = true },
      { name = 'grid_bare_3',    x = 280.0,  y = 280.0,  z = rz + 550.0,  topdown = true, bare = true },
    }
    if include_top_full then
      shots[#shots + 1] = { name = 'top_full', x = 0.0, y = 0.0, z = rz + 1350.0, topdown = true, bare = false }
    end
    C.shots = shots
  end

  -- Spawn independent cam2 + Viewport + ShadingEnvironment.
  do
    local s0 = C.shots[1]
    local ok_sp, cam2_u = pcall(
      S.World.spawn_unit,
      C.main_w,
      C.cam_id64,
      S.Vector3(s0.x, s0.y, s0.z),
      M.make_topdown_quat()
    )
    if not (ok_sp and cam2_u ~= nil) then
      return fail_runner('World.spawn_unit(cam2) failed')
    end
    C.cam2_u = cam2_u

    local ok_nc, nc = pcall(S.Unit.num_cameras, C.cam2_u)
    if ok_nc and type(nc) == 'number' and nc >= 1 then
      local ok_c2, c2 = pcall(S.Unit.camera, C.cam2_u, 1)
      if ok_c2 and c2 ~= nil then C.cam2 = c2 end
    end
    if C.cam2 == nil then
      pcall(S.World.destroy_unit, C.main_w, C.cam2_u)
      return fail_runner('spawned cam2_u has no Camera component')
    end

    if type(S.Camera.set_vertical_fov) == 'function' then pcall(S.Camera.set_vertical_fov, C.cam2, C.vfov) end
    if type(S.Camera.set_near_range) == 'function' then pcall(S.Camera.set_near_range, C.cam2, 0.5) end
    if type(S.Camera.set_far_range) == 'function' then pcall(S.Camera.set_far_range, C.cam2, 5000.0) end

    if type(S.Application.create_viewport) == 'function' then
      local ok_vp, v = pcall(S.Application.create_viewport, C.main_w, 'default')
      if ok_vp and v ~= nil then C.vp = v end
    end
    if type(S.World.create_shading_environment) == 'function' then
      local ok_se, se = pcall(S.World.create_shading_environment, C.main_w)
      if ok_se and se ~= nil then C.se = se end
    end

    if C.vp == nil or C.se == nil then
      local why = fmt('vp_ok=%s se_ok=%s', M.safe_val(C.vp ~= nil), M.safe_val(C.se ~= nil))
      if C.vp ~= nil then pcall(S.Application.destroy_viewport, C.main_w, C.vp) end
      if C.se ~= nil then pcall(S.World.destroy_shading_environment, C.main_w, C.se) end
      pcall(S.World.destroy_unit, C.main_w, C.cam2_u)
      return fail_runner(why)
    end
  end

  C.mf = M.open_file(C.meta_path, 'w')
  if C.mf ~= nil then
    pcall(function()
      C.mf:write('# SHOT|name|ax|ay|az|rxx|rxy|rxz|uxx|uxy|uxz|fxx|fxy|fxz|vfov|w|h|drx|dry|drz|bare\n')
      C.mf:flush()
    end)
  end

  function C.step_prep()
    if C.prep_done then return end
    if not C.prep_units then
      local ok_u, units = pcall(S.World.units, C.main_w)
      if not (ok_u and type(units) == 'table') then
        C.prep_done = true
        return
      end
      C.prep_units = units
      C.prep_i = 1
      C.prep_meshes = 0
    end
    local units = C.prep_units
    local total = #units
    local end_i = C.prep_i + PREP_PER_FRAME - 1
    if end_i > total then end_i = total end

    local unit_api = S.Unit
    local mesh_vis = S.Mesh and S.Mesh.visibility
    local alive_fn = unit_api.alive
    local nsg_fn = unit_api.num_scene_graph_items
    local nm_fn = unit_api.num_meshes
    local mesh_fn = unit_api.mesh
    local box_fn = unit_api.box
    local has_nsg = (type(nsg_fn) == 'function')

    for i = C.prep_i, end_i do
      local u = units[i]
      if u ~= C.cam1_u and u ~= C.cam2_u and alive_fn(u) and (not has_nsg or (nsg_fn(u) or 0) >= 1) then
        local ok_nm, nm = pcall(nm_fn, u)
        if ok_nm and type(nm) == 'number' and nm > 0 then
          local is_sky = false
          local ok_bx, _, hext = pcall(box_fn, u)
          if ok_bx and hext ~= nil then
            local hx, hy, hz = M.read_vec3(hext)
            if hx ~= nil and max(hx, hy, hz) >= 4000.0 then is_sky = true end
          end
          if not is_sky then
            local vis = {}
            for mi = 1, nm do
              local m = mesh_fn(u, mi)
              if m ~= nil and mesh_vis and mesh_vis(m) == true then
                vis[#vis + 1] = mi
              end
            end
            if #vis > 0 then
              C.hide_list[#C.hide_list + 1] = { u = u, meshes = vis }
              C.prep_meshes = C.prep_meshes + #vis
            end
          end
        end
      end
    end

    C.prep_i = end_i + 1
    if C.prep_i > total then
      C.prep_done = true
      C.prep_units = nil
      C.log(fmt('  [bare prep] units=%d meshes=%d', #C.hide_list, C.prep_meshes))
    end
  end

  function C.hide_scene_units()
    if C.is_hidden then return end
    C.is_hidden = true
    if S.ScatterSystem and type(S.World.scatter_system) == 'function' then
      local ok_ss, ss = pcall(S.World.scatter_system, C.main_w)
      if ok_ss and ss ~= nil then
        local ok_e, was = pcall(S.ScatterSystem.enabled, ss)
        if ok_e and type(was) == 'boolean' then C.scatter_was = was end
        pcall(S.ScatterSystem.set_enabled, ss, false)
      end
    end
    local unit_api = S.Unit
    local alive_fn = unit_api.alive
    local nsg_fn = unit_api.num_scene_graph_items
    local set_vis_fn = unit_api.set_mesh_visibility
    local has_nsg = (type(nsg_fn) == 'function')
    local list = C.hide_list
    for i = 1, #list do
      local it = list[i]
      local u = it.u
      if alive_fn(u) and (not has_nsg or (nsg_fn(u) or 0) >= 1) then
        local meshes = it.meshes
        for j = 1, #meshes do
          set_vis_fn(u, meshes[j], false)
        end
      end
    end
  end

  function C.restore_scene_units()
    if not C.is_hidden then return end
    local unit_api = S.Unit
    local alive_fn = unit_api.alive
    local nsg_fn = unit_api.num_scene_graph_items
    local set_vis_fn = unit_api.set_mesh_visibility
    local has_nsg = (type(nsg_fn) == 'function')
    local list = C.hide_list
    for i = 1, #list do
      local it = list[i]
      local u = it.u
      if alive_fn(u) and (not has_nsg or (nsg_fn(u) or 0) >= 1) then
        local meshes = it.meshes
        for j = 1, #meshes do
          set_vis_fn(u, meshes[j], true)
        end
      end
    end
    if C.scatter_was ~= nil and S.ScatterSystem and type(S.World.scatter_system) == 'function' then
      local ok_ss, ss = pcall(S.World.scatter_system, C.main_w)
      if ok_ss and ss ~= nil then pcall(S.ScatterSystem.set_enabled, ss, C.scatter_was) end
    end
    C.is_hidden = false
    C.scatter_was = nil
  end

  function C.cleanup(reason)
    if C.done then return end
    C.done = true
    C.reason = tostring(reason or 'done')
    local ok_w, cur_w = pcall(S.Application.main_world)
    local world_alive = (ok_w and cur_w == C.main_w)
    if world_alive then
      C.restore_scene_units()
      if C.vp ~= nil then
        if type(S.Application.destroy_viewport) == 'function' then
          pcall(S.Application.destroy_viewport, C.main_w, C.vp)
        end
      end
      if C.se ~= nil then
        if type(S.World.destroy_shading_environment) == 'function' then
          pcall(S.World.destroy_shading_environment, C.main_w, C.se)
        end
      end
      if C.cam2_u ~= nil then
        if type(S.World.destroy_unit) == 'function' then
          pcall(S.World.destroy_unit, C.main_w, C.cam2_u)
        end
      end
    else
      C.is_hidden = false
      C.scatter_was = nil
    end
    C.hide_list = {}
    C.prep_units = nil
    C.vp = nil
    C.se = nil
    C.cam2_u = nil
    C.cam2 = nil
    C.log(fmt('==== DONE (%s, shots=%d/%d, frames=%d, total=%.1fms) ====',
      M.safe_val(reason), C.ok_shots, #C.shots, C.frames, (clock() - C.t_start) * 1000.0))
    C.close_files()
  end

  function C.capture_current_shot()
    local shot = C.shots[C.shot_idx]
    local dp = C.dump_dir .. 'terrain_' .. shot.name .. '_depth.dds'
    local gp = C.dump_dir .. 'terrain_' .. shot.name .. '_gb0.dds'
    if type(os_) == 'table' and type(os_.remove) == 'function' then
      pcall(os_.remove, dp)
      pcall(os_.remove, gp)
    end

    if shot.bare then
      C.log(fmt('  > shot %d/%d %s hide', C.shot_idx, #C.shots, shot.name))
      C.hide_scene_units()
    end

    pcall(S.Unit.set_local_position, C.cam2_u, 1, S.Vector3(shot.x, shot.y, shot.z))
    pcall(S.Unit.set_local_rotation, C.cam2_u, 1, M.make_topdown_quat())
    pcall(S.World.update_unit, C.main_w, C.cam2_u)

    C.log(fmt('  > shot %d/%d %s render', C.shot_idx, #C.shots, shot.name))
    local ok_rw = pcall(S.Application.render_world, C.main_w, C.cam2, C.vp, C.se)
    local ok_d, ok_g = false, false
    if ok_rw then
      C.log(fmt('  > shot %d/%d %s save', C.shot_idx, #C.shots, shot.name))
      ok_d = pcall(S.Application.save_render_target, 'linear_depth', dp)
      ok_g = pcall(S.Application.save_render_target, 'gbuffer0', gp)
    end

    -- Restore immediately in the same on_render() so the player's cam1 pass sees the full scene.
    if shot.bare then
      C.log(fmt('  > shot %d/%d %s restore', C.shot_idx, #C.shots, shot.name))
      C.restore_scene_units()
      C.log(fmt('  > shot %d/%d %s done', C.shot_idx, #C.shots, shot.name))
    end

    local ax, ay, az
    local rxx, rxy, rxz
    local uxx, uxy, uxz
    local fxx, fxy, fxz
    local ok_p, cp = pcall(S.Camera.world_position, C.cam2)
    if ok_p and cp ~= nil then ax, ay, az = M.read_vec3(cp) end
    local ok_r, cr = pcall(S.Camera.world_rotation, C.cam2)
    if ok_r and cr ~= nil then
      if type(S.Quaternion.right) == 'function' then
        local ok_rv, rv = pcall(S.Quaternion.right, cr)
        if ok_rv and rv ~= nil then rxx, rxy, rxz = M.read_vec3(rv) end
      end
      if type(S.Quaternion.up) == 'function' then
        local ok_uv, uv = pcall(S.Quaternion.up, cr)
        if ok_uv and uv ~= nil then uxx, uxy, uxz = M.read_vec3(uv) end
      end
      if type(S.Quaternion.forward) == 'function' then
        local ok_fv, fv = pcall(S.Quaternion.forward, cr)
        if ok_fv and fv ~= nil then fxx, fxy, fxz = M.read_vec3(fv) end
      end
    end

    local dw, dh, dinfo = M.dds_dims_info(dp)
    local _, _, ginfo = M.dds_dims_info(gp)
    local ok_basis = (ax ~= nil and rxx ~= nil and uxx ~= nil and fxx ~= nil)
    local ok_all = (ok_rw and ok_d and ok_g and ok_basis and dw > 0 and dh > 0)
    if ok_all then C.ok_shots = C.ok_shots + 1 end

    C.log(fmt('SHOT %d/%d %s (bare=%s): rw=%s d=%s g=%s basis=%s',
      C.shot_idx, #C.shots, shot.name, M.safe_val(shot.bare),
      M.safe_val(ok_rw), M.safe_val(ok_d), M.safe_val(ok_g), M.safe_val(ok_basis)))
    C.log('  depth: ' .. dinfo)
    C.log('  gb0:   ' .. ginfo)

    if ok_all and C.mf ~= nil then
      pcall(function()
        C.mf:write(fmt(
          'SHOT|%s|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%.6f|%d|%d|%.4f|%.4f|%.4f|%d\n',
          shot.name, ax, ay, az,
          rxx, rxy, rxz,
          uxx, uxy, uxz,
          fxx, fxy, fxz,
          C.vfov, dw, dh,
          C.rx, C.ry, C.rz,
          shot.bare and 1 or 0
        ))
        C.mf:flush()
      end)
    end
  end

  local runner = { is_terrain_capture = true }

  function runner.on_render()
    if C.done then return end
    local ok_w, cur_w = pcall(S.Application.main_world)
    if not (ok_w and cur_w == C.main_w) then
      C.cleanup('world_changed')
      return
    end
    if not M.has_nodes(C.cam2_u, 1) then
      C.cleanup('cam2_dead')
      return
    end
    if not C.prep_done then return end
    if C.cooldown > 0 then
      C.cooldown = C.cooldown - 1
      return
    end
    if C.shot_idx > #C.shots then
      C.cleanup('complete')
      return
    end
    C.capture_current_shot()
    C.shot_idx = C.shot_idx + 1
    C.cooldown = SHOT_GAP_FRAMES
    if C.shot_idx > #C.shots then
      C.cleanup('complete')
    end
  end

  function runner.step()
    if C.done then return true end
    C.frames = C.frames + 1
    if C.frames > MAX_FRAMES then
      C.cleanup('timeout')
      return true
    end
    if not C.prep_done then
      C.step_prep()
    end
    return false
  end

  function runner.abort()
    C.cleanup('abort')
  end

  function runner.is_done()
    return C.done
  end

  function runner.summary()
    return { ok = C.ok_shots, total = #C.shots, reason = C.reason }
  end

  C.log('READY: capturing ' .. #C.shots .. ' top-down shots inside on_render() (1 shot/frame, cam1 untouched).')
  return runner
end

return start_terrain_capture
