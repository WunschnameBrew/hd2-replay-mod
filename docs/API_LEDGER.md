# HD2 Stingray Lua 5.1 API Ledger

Updated: 2026-12-31

Single source of truth for Stingray Lua 5.1 API behavior observed live in Helldivers 2, including verified working APIs, missing globals, and C++ crash traps.

## 1. Status Legend

| Tag | Meaning |
|---|---|
| `WORKS` | Verified working live in game logs / active mods |
| `WORKS (CAVEAT)` | Works live, with a documented constraint or trap |
| `FAILS` | Returned error, `nil`, or deprecated message when called live |
| `CRASHES` | Verified native C++ crash in live run |
| `MISSING` | Absent from HD2's Lua VM (`stingray_api_live.txt`) |
| `UNTESTED` | Present in `stingray_api_live.txt`, never executed on a target world yet |
| `UNCERTAIN` | Partially inspected or ambiguous result; needs a clean live check |

## 3. At-a-Glance: Stop Re-Testing vs Still Untested

### Confirmed Dead Ends / Traps (do NOT re-test)
- `PhysicsWorld.*` (including `raycast`) - `MISSING` from HD2 Lua VM
- `Actor.*` - `MISSING` from HD2 Lua VM
- `World.raycast` - `MISSING` from HD2 Lua VM
- `Unit.num_nodes`, `Unit.num_actors` - `MISSING` (use `Unit.alive` + `Unit.num_scene_graph_items`)
- `Level.name` - `MISSING`
- `Level.object_set_names` - `FAILS` (deprecated error; use `LevelResource.object_set_names`)
- `Light.enabled` - `MISSING` (`Light.set_enabled` works)
- `Light.set_local_position` / `Light.set_color` / `Light.set_box_min` on Ship lights - `CRASHES` C++
- `Unit.has_terrain(u)` (1-arg) - `CRASHES` (`cpp_terrain_trace.txt`: `> unit_has_terrain`; expects 2nd arg like `Unit.has_mesh(u, name)`; use `Unit.num_terrains(u)` instead)
- `ScatterSystem.offset_with_terrain(ss, Vector3)` - `CRASHES` (`cpp_terrain_trace.txt`: `> ss_v3_z0`; NOT a point height query)
- `tostring(Renderer.resource(...))` on raw RT lightuserdata - `CRASHES` (`cpp_terrain_trace.txt`: `< rt_gbuffer_depth`; `Renderer.resource("gbuffer_depth")` returned cleanly, then `tostring()` on the returned pointer crashed C++; compare handles with `rawequal` / table keys only)
- `Application.save_render_target()` (0-arg) - `CRASHES` (`cpp_terrain_trace.txt`: `> srt_0arg`; release build dereferences arg 1 without arg-count check)
- `Application.save_render_target` on invalid/unverified RT names (e.g. `"hiz_depth"`, `"gbuffer1"`) - `CRASHES` (`cpp_terrain_trace.txt`: `> srt_hiz_depth`; `lidar_api_trace.txt`: `> gb_1`; ONLY call on verified RT names `"back_buffer"`, `"linear_depth"`, and `"gbuffer0"`)
- `Application.export_mesh_geometry(mesh/unit, path)` - `CRASHES` (`lidar_api_trace.txt`: `> emg_mesh_obj`, `> emg_unit_obj`)
- `Quaternion.look(Vector3(0, 0, -1), ...)` - **NaN SINGULARITY**: produces `NaN` quaternion when direction is parallel to world `+Z`, rendering pitch black and poisoning HDR auto-exposure (pure whiteout); use `Quaternion.from_elements(-0.70710678, 0, 0, 0.70710678)` for straight-down `-Z`
- Caching raw `Vector3` / `Quaternion` / `Matrix4x4` across frames - **DANGLING TEMP POOL / NaN**: Stingray wipes its temp math pool every frame; reusing a `Quaternion` from Frame 0 on Frame 1+ writes `NaN`/garbage into transforms (`cpp_terrain_probe.txt`: Frame 0 `q=(-0.707,0,0,0.707)` -> Frame 5 `quat_valid=false`). Always store plain Lua numbers and construct fresh `Vector3`/`Quaternion` inside per-frame functions.
- Calling any `World.*` / `Application.destroy_viewport` on a cached `World` handle after `Application.main_world()` switches to a new world (Ship <-> Planet drop/extract) - **DANGLING POINTER CRASH**: Stingray destroys the old `World*` immediately; dereferencing it crashes C++ even inside `pcall`. On `w ~= active_world`, reset Lua state only (`gui = nil`, clear tables) and never call `World.*` on the old world.
- `Unit.bones(u)` on non-animated units (`has_animation_state_machine == false`) - `CRASHES` C++ (`diver_gear_trace.txt`: `> Unit.bones(nosm #1) hash=465f4895f3dc98d1 nsg=2 nm=1`); ONLY call `Unit.bones(u)` when `has_animation_state_machine(u) == true` (or probe specific names with `Unit.has_node`).
- `Unit.animation_layer_info(u, 0)` - `CRASHES` C++ (`> diver_layer_info_0`; layer index is 1-based).
- `World.link_unit(w, child, 1, parent, 1)` on 1-node static-physics props (e.g. `4669a2530c3ca4b7`, `matched=1/13`) - `CRASHES` C++ (`player_log.txt`: ends right after `Attach bones 4669a2530c3ca4b7: matched=1/13`); guard with `u.is_diver or matched >= 2`.
- Stingray per-frame temp math pool overflow (~380-415+ units per frame in 4-player loops) - `CRASHES` C++; `Script.temp_count()` returns 1 number (byte offset of unified temp math buffer, identical to `Script.temp_byte_count()`), NOT 3 numbers `(v, q, m)`. Rewind per unit with `Script.set_temp_count(tc)` in heavy loops.
- `Unit.terrain` / `Terrain.*` / `TerrainOffset.sample` - **UNREACHABLE on live planets**: verified `num_terrains=0` and `num_landscapes=0` across all `7` worlds, `529` levels, `1,913` prefabs, and `5,903` unique alive units (`cpp_terrain_probe.txt`); large meshes are only background vistas (`moor_vista_prime_01_6km` / `02_6km`) and distant ships (`se_destroyer_spacebattle`)
- `Wwise` / `WwiseWorld` globals - `MISSING`
- `Float32Array.new` - `MISSING` (call `Float32Array()` or `Float32Array(n)` directly)
- `RenderBuffer.create_buffer()` (0-arg) - `CRASHES` (`ship_gpu_skip.txt`)
- `ProceduralMesh.create()` (0-arg) and `ProceduralMesh.create(world)` - `CRASHES` (`ship_gpu_skip.txt`)
- `Renderer.update_texture_base64('custom/...', 'AAAA')` - `CRASHES` C++ (`sideways_api_trace.txt`: `> renderer_update_tex_probe`)
- `Renderer.save_captured_frame(path)` - `CRASHES` C++ (`stream_capture_probe.txt`: `> save_captured_frame`)
- `LODObject` 1-arg `get_screen_size(lo)` / `set_static_select(lo, 0/-1)` on planet units (`sideways_api_trace.txt`: `> lod_object_probe` at `num_units=22024`) - `CRASHES` C++; use `Unit.set_unit_visibility(u, false)` instead.
- `package.loadlib` on unsigned custom DLL - `FAILS` (`system error 577`)
- `PluginManager.load_plugin` on custom DLL (`hd2_terrain_pluginw64_release.dll`) - `FAILS` (returned `nil`, no DllMain log)
- `#Application.worlds() >= 5` as a "is Ship" check - **WRONG** (`11` worlds on Ship, `7` worlds on planet!)

### Verified Rendering & Offscreen Capture APIs
- `Application.save_render_target` (`WORKS` on `"back_buffer"`, `"linear_depth"` `R32_FLOAT` meters, and `"gbuffer0"` opaque-only fog/cloud/HUD-free PBR albedo - NOT cleared on sky/water pixels so always gate on `linear_depth`)
- `Application.render_world` (`WORKS` cleanly inside `on_render()`: 4 full `3440x1440` shots + 8 DDS dumps in `203.0ms` with 0 artifacts; calling inside `update(dt)` explodes triangles!) + `ShadingEnvironment.apply` (`WORKS`) + `Viewport.set_rect` (`WORKS`, CAVEAT: clears depth outside the rect on each call so cannot multi-tile into one depth atlas)
- `Speedtree.get_speedtree_instance_position` / `speedtree_instance_oobb`
- `EntityManager.*` / component APIs
- `Math.ray_box_intersection`

## 4. Complete API Ledger by Namespace

### Application
| API | Status | Notes / Evidence |
|---|---|---|
| `Application.main_world` | `WORKS` | Verified live in all scripts |
| `Application.worlds` | `WORKS (CAVEAT)` | Returns `11` worlds on Ship (`ship_stage_test.txt`), `7` on planet (`scatter_probe.txt`). Do NOT use `#ws >= 5` to detect Ship |
| `Application.back_buffer_size` | `WORKS` | Used in HUD/replay/sim/probe; returns `(w, h)` |
| `Application.build` | `WORKS` | Returned `"release"` (`scatter_probe.txt`) |
| `Application.build_identifier` | `WORKS` | Returned `"stingray:47662 ..."` (`meta.json`) |
| `Application.platform` | `WORKS` | Returned `"win32"` (`scatter_probe.txt`) |
| `Application.process_id` | `WORKS` | Returned PID integer (`scatter_probe.txt`) |
| `Application.can_get` | `WORKS` | `can_get('package', id64)` and `can_get('unit', id64)` verified (`ship_gpu_test.txt`, `player_log.txt`) |
| `Application.export_mesh_geometry` | `CRASHES` | Both `(mesh, path)` (`> emg_mesh_obj`) and `(unit, path)` (`> emg_unit_obj`) crashed C++ (`lidar_api_trace.txt`). |
| `Application.save_render_target` | `WORKS (CAVEAT)` | Synchronous raw DDS+DX10 dump in `~28ms`: `"back_buffer"` (RGBA8, `19.8MB`), `"linear_depth"` (`dxgi=41` `R32_FLOAT` exact meters, `19.8MB` native / `11.8MB` FSR3, `65504`=sky), and `"gbuffer0"` (`dxgi=28` RGBA8, opaque-only fog/cloud/HUD-free PBR albedo; NOT cleared on sky/water pixels so stale pixels remain outside opaque geometry - always gate on `linear_depth`). 0-arg (`> srt_0arg`), `"hiz_depth"` (`> srt_hiz_depth`), and `"gbuffer1"` (`> gb_1`) `CRASH` C++. |
| `Application.create_viewport` | `WORKS` | `create_viewport(main_w, "default")` returned non-nil `Viewport` userdata (`lidar_api_probe.txt`) |
| `Application.destroy_viewport` | `WORKS` | `destroy_viewport(main_w, vp)` returned `ok=true` cleanly (`lidar_api_probe.txt`) |
| `Viewport.set_rect` | `WORKS (CAVEAT)` | `Viewport.set_rect(vp, 0, 0, 0.25, 0.25)` renders a clean sub-view (`860x360` top-left tile in `cam2_C_rect25_gb0.dds`), BUT clears `linear_depth` outside the rect on each call (tile-grid pattern in `cam2_C_rect25_depth.dds`), so cannot accumulate multiple tiles into one depth atlas. |
| `Application.render_world` | `WORKS (CAVEAT)` | **MUST be called inside `on_render()`** (calling inside `update(dt)` explodes stretched triangles). Verified live on planet inside `on_render()` (`cam2_freecam.txt`: 4 full `3440x1440` shots + 8 DDS dumps in `203.0ms`, 0 artifacts, `cam2` Shot A == `cam1` Shot D). Calling every frame halves FPS and smears FSR3 because it runs before HD2's main pass; single-shot capture per frame stays invisible. |
| `Viewport.set_output_render_target` | `UNTESTED` | Present in `stingray_api_live.txt`; next gate for routing offscreen viewport to custom RT |
| `Application.create_render_target` | `CRASHES` | Verified native C++ crash on `("hd2_probe_rt", 512, 512, "rgba8")` (`rt_probe_trace.txt`: `> crt_wh_fmt`) |
| `Application.new_world` | `UNTESTED` | Present in `stingray_api_live.txt` |

### World
| API | Status | Notes / Evidence |
|---|---|---|
| `World.units` | `WORKS` | Used everywhere (`4998` on planet in `scatter_probe.txt`, `2336` on Ship) |
| `World.num_units` | `WORKS` | Used everywhere (`15601` in `terrain_capture.log`) |
| `World.units_by_resource` | `WORKS` | O(1) lookup by `IdString64` (`recorder.lua`, `player.lua`) |
| `World.levels` | `WORKS` | Returned `549` levels on planet (`scatter_probe.txt`); used by `recorder.lua` |
| `World.num_levels` | `WORKS` | Returned `549` on planet, `0` on empty secondary worlds (`scatter_probe.txt`) |
| `World.entities` | `WORKS` | Returned `222` entities on planet main world (`scatter_probe.txt`) |
| `World.time` | `WORKS` | Float world clock (`scatter_probe.txt`, `recorder.lua`) |
| `World.scatter_system` | `WORKS` | Returns `[ScatterSystem]` userdata (`scatter_probe.txt`, `ship_stage_test.txt`) |
| `World.spawn_unit` | `WORKS (CAVEAT)` | Works with complete `.package` closures. Must keep `TYPE_RPR` and zero `Header.StateMachine` ONLY on `HKIK` units (else crashes e.g. `75f7e96af7dcd303`); force-mounting incomplete non-boot `.state_machine` (e.g. `1e74865fc212d07b` `sm=71543cb6a38c7bc3`) crashes C++ (`player_log.txt`) |
| `World.destroy_unit` | `WORKS` | Verified across `player.lua` and probes |
| `World.update_unit` | `WORKS` | Used after moving theater camera (`player.lua`) |
| `World.set_particles_visible` | `WORKS` | Used in Theater hide/restore |
| `World.create_shading_environment` | `WORKS` | `create_shading_environment(main_w)` (1-arg) returned non-nil userdata (`offscreen_cam_probe.txt`) |
| `World.destroy_shading_environment` | `WORKS` | Cleanly destroyed `se` (`offscreen_cam_probe.txt`) |
| `ShadingEnvironment.apply` | `WORKS` | `ShadingEnvironment.apply(se)` returned `ok=true r1=nil` (`cam2_freecam.txt`, Shot B); not required to avoid exploded triangles when `render_world` is inside `on_render()`. |
| `ShadingEnvironment.scalar` / `vector3` | `WORKS` | Verified global keys `sun_color`, `sun_direction`, `exposure`, and `fog_enabled` on `World.create_shading_environment(w)`; `set_vector3`/`set_scalar` run cleanly. |
| `World.set_shading_environment` | `CRASHES` | 2-arg `World.set_shading_environment(w, se)` crashes C++ live; use `Application.render_world(w, cam, vp, se)` inside `on_render()` instead. |
| `ShadingEnvironment.material` | `CRASHES` | 1-arg `ShadingEnvironment.material(se)` crashed C++ live. |
| `ShadingEnvironmentBlendComponent.instances` | `CRASHES` | Calling `ShadingEnvironmentBlendComponent.instances(w)` with `World*` crashed C++ live. |
| `World.link_unit` / `World.unlink_unit` | `WORKS (CAVEAT)` | Links `child` to `parent` natively (`World.link_unit(w, ah, 1, h, 1)`). Child node 1 moves in parent-local space afterward; unlink before `World.destroy_unit`. `CRASHES` C++ on 1-node static-physics props (`4669a2530c3ca4b7`, `matched=1/13`); guard with `u.is_diver or matched >= 2`. |
| `World.animation_event_stream_get` | `WORKS` | Returns cleanly (`0` on Ship; planet combat untested). |
| `World.create_particles` / `link_particles` / `move_particles` / `destroy_particles` / `set_particles_variable` | `WORKS (CAVEAT)` | All 5 functions present and `Application.can_get('particles', id64)` works cleanly. |
| `World.replay` | `WORKS (CAVEAT)` | Calls cleanly without crashing; returns `nil` on normal `main_world()`. |
| `World.create_screen_gui` | `WORKS` | `'immediate'` mode used by toast banners |
| `World.destroy_gui` | `WORKS` | Verified across scripts |
| `World.create_line_object` | `WORKS` | Works for 3D debug lines |
| `World.destroy_line_object` | `WORKS` | Used alongside `create_line_object` |
| `World.clear_permanent_lines` | `WORKS` | Clears persistent lines in world |
| `World.load_level` / `load_prefab` | `UNTESTED` | Present in `stingray_api_live.txt` |
| `World.raycast` | `MISSING` | Absent from `stingray_api_live.txt` |

### Level, Prefab & LevelResource
| API | Status | Notes / Evidence |
|---|---|---|
| `Level.units` | `WORKS` | Returned `342, 327, 75, 26` units on planet level samples (`scatter_probe.txt`); used by `recorder.lua` |
| `Level.prefabs` | `WORKS` | Returned `34, 40, 8, 16` prefabs on planet level samples (`scatter_probe.txt`) |
| `Level.nested_levels` | `WORKS` | Returned table (`#=0` in 4 samples, `scatter_probe.txt`) |
| `Level.speedtrees` | `WORKS` | Returned `42` speedtrees in level sample 1 (`scatter_probe.txt`) |
| `Level.object_set_names` | `FAILS` | Deprecated: `"Use LevelResource.object_set_names instead."` (`scatter_probe.txt`) |
| `Level.name` | `MISSING` | Absent from `stingray_api_live.txt` |
| `Prefab.units` | `WORKS` | Traversed across all `529` planet levels with zero crash (`cpp_terrain_probe.txt`) |
| `Prefab.nested_prefabs` | `WORKS` | Traversed across all `529` planet levels with zero crash (`cpp_terrain_probe.txt`) |
| `LevelResource.*` | `UNTESTED` | `data`, `get_data`, `get_unit_data`, `unit_data`, `unit_indices`, `unit_position`, `unit_rotation` all present |

### Unit
| API | Status | Notes / Evidence |
|---|---|---|
| `Unit.alive` | `WORKS` | Standard guard across all scripts |
| `Unit.debug_name` | `WORKS` | Returns `#ID[<hex>]` string |
| `Unit.resource_name` | `WORKS` | Returns `IdString64` userdata (`scatter_probe.txt`) |
| `Unit.name_hash` | `WORKS` | Returns spawnable hash handle |
| `Unit.world_position` | `WORKS` | Called with `(u, 1)` across all scripts |
| `Unit.world_rotation` | `WORKS` | Called with `(u, 1)` in `recorder.lua` |
| `Unit.local_position` | `WORKS` | Used in `recorder.lua`, `player.lua` |
| `Unit.local_rotation` | `WORKS` | Used in `recorder.lua`, `player.lua` |
| `Unit.set_local_position` | `WORKS` | Used for Theater camera + 3D replay bones/roots |
| `Unit.set_local_rotation` | `WORKS` | Used for Theater camera + 3D replay bones/roots |
| `Unit.teleport_local_position` | `WORKS` | Verified live on diver `4d1c334d294dfa97` (`player_log.txt`: `root_teleport pos=true`) |
| `Unit.teleport_local_rotation` | `WORKS` | Verified live on diver `4d1c334d294dfa97` (`player_log.txt`: `root_teleport rot=true`) |
| `Unit.copy_scene_graph_local_from` | `WORKS (CAVEAT)` | Copies transforms by raw 1-based node index, NOT bone name. Safe only between identical unit rigs; corrupts unrecorded/mismatched nodes (e.g. cape cloth nodes `42`/`48..50`) across different attachment rigs. |
| `Unit.box` | `WORKS` | Returns `(pose Matrix4x4, half_extents Vector3)` |
| `Unit.num_scene_graph_items` | `WORKS` | Safe replacement for missing `Unit.num_nodes` |
| `Unit.is_child` | `WORKS (CAVEAT)` | Calls cleanly without crashing, but returns `nil` on `World.link_unit`-linked units; intra-unit scene graph helper, not a cross-unit parent getter |
| `Unit.scene_graph_link` | `WORKS (CAVEAT)` | Calls cleanly without crashing, but returns `nil` on 1-arg and 2-arg calls on `World.link_unit`-linked units; intra-unit scene graph helper, not a cross-unit getter |
| `Unit.num_meshes` | `WORKS` | Used across `recorder.lua`, `player.lua` |
| `Unit.mesh` | `WORKS` | Returns `Mesh` handle (`1..num_meshes`) |
| `Unit.set_unit_visibility` | `WORKS` | Verified in Theater hide/restore and invisible drop-probes |
| `Unit.set_mesh_visibility` | `WORKS` | Verified in hybrid Theater hide/restore |
| `Unit.num_cameras` | `WORKS` | Used to locate active camera unit |
| `Unit.camera` | `WORKS` | Returns `Camera` handle (`1..num_cameras`) |
| `Unit.bones` | `WORKS (CAVEAT)` | Returns bone name table ONLY when `Unit.has_animation_state_machine(u) == true` (`bones=67`); `CRASHES` C++ on non-animated units (`465f4895f3dc98d1`, `nsg=2`, `nm=1`) |
| `Unit.has_node` | `WORKS` | Used in `recorder.lua`, `player.lua` |
| `Unit.node` | `WORKS` | Returns 1-based node index |
| `Unit.has_animation_state_machine` | `WORKS` | Used in `recorder.lua`, `player.lua` |
| `Unit.disable_animation_state_machine` | `WORKS` | Used on replay puppets |
| `Unit.enable_physics` | `WORKS` | Enables gravity/Havok on dynamic units (`79ccffd281e3f3a9`, `66cb402846eaaa31`) |
| `Unit.disable_physics` | `WORKS (CAVEAT)` | Returns `ok=true` cleanly on spawn/tick 1, but calling it on spawn/tick 1 alone did not stop dynamic physics drift on some vehicles without per-frame re-pinning |
| `Unit.apply_initial_actor_velocities` | `WORKS` | Accepted `Vector3(0,0,-2)` (`terrain_probe.txt`); downward velocity worked on `link_8mm` |
| `Unit.num_terrains` | `WORKS (CAVEAT)` | Verified `0` across ALL `7` worlds / `529` levels / `1,913` prefabs / `5,903` unique alive units; `World.units` already contains all `Level.units` and `Prefab.units` |
| `Unit.num_landscapes` | `WORKS (CAVEAT)` | Verified `0` across ALL `7` worlds / `529` levels / `1,913` prefabs / `5,903` unique alive units |
| `Unit.has_terrain` | `CRASHES` | 1-arg call crashed C++ at `> unit_has_terrain`; likely 2-arg `(u, name)` like `Unit.has_mesh`; use `Unit.num_terrains` |
| `Unit.terrain` | `UNTESTED` | Never invoked yet (no unit with `num_terrains > 0` found in `World.units`) |
| `Unit.landscape` | `UNTESTED` | Never invoked yet (no unit with `num_landscapes > 0` found in `World.units`) |
| `Unit.terrain_update_height_field` | `UNTESTED` | Present in `stingray_api_live.txt` |
| `Unit.num_nodes` | `MISSING` | Absent from `stingray_api_live.txt` |
| `Unit.num_actors` | `MISSING` | Absent from `stingray_api_live.txt` (guard with `type(...) == 'function'`) |

### Terrain & TerrainOffset
| API | Status | Notes / Evidence |
|---|---|---|
| `Terrain.data_id` | `UNCERTAIN` | Unreachable: `num_terrains=0` across all `5,903` planet units / `529` levels / `1,913` prefabs (`cpp_terrain_probe.txt`) |
| `Terrain.get_texture_size` | `UNCERTAIN` | Unreachable: no `Terrain` handle exists on any planet unit (`cpp_terrain_probe.txt`) |
| `Terrain.boundary_min_max` | `UNCERTAIN` | Unreachable: no `Terrain` handle exists on any planet unit (`cpp_terrain_probe.txt`) |
| `Terrain.num_materials` | `UNCERTAIN` | Unreachable: no `Terrain` handle exists on any planet unit (`cpp_terrain_probe.txt`) |
| `Terrain.material` | `UNCERTAIN` | Unreachable: no `Terrain` handle exists on any planet unit (`cpp_terrain_probe.txt`) |
| `Terrain.capture_offset` | `UNCERTAIN` | Unreachable: no `Terrain` handle exists on any planet unit (`cpp_terrain_probe.txt`) |
| `TerrainOffset.sample` | `UNCERTAIN` | Unreachable: no `Terrain` handle exists on any planet unit (`cpp_terrain_probe.txt`) |

### ScatterSystem
| API | Status | Notes / Evidence |
|---|---|---|
| `ScatterSystem.enabled` | `WORKS` | Returned `true` on planet (`scatter_probe.txt`) |
| `ScatterSystem.set_enabled` | `WORKS` | Verified in Theater hide/restore |
| `ScatterSystem.offset_with_terrain` | `CRASHES` | Native C++ crash at `> ss_v3_z0` when called with `(ss, Vector3(x,y,0))` (`cpp_terrain_trace.txt`); NOT a point height query |
| `ScatterSystem.make_brush` / `spawn` / `make_observer` | `UNTESTED` | Present in `stingray_api_live.txt` |

### Camera, Mesh, Material, Light, LineObject & Gui
| API | Status | Notes / Evidence |
|---|---|---|
| `Camera.node` | `WORKS` | Used in Theater free-cam |
| `Camera.world_position` | `WORKS` | Used across replay/terrain capture |
| `Camera.world_rotation` | `WORKS` | Used across replay/terrain capture |
| `Camera.world_to_screen` | `WORKS` | Projects 3D world points to screen coordinates |
| `Camera.vertical_fov` | `WORKS` | Returned `0.959931` rad (`55.0 deg`) on planet (`cpp_terrain_probe.txt`) |
| `Camera.near_range` | `WORKS` | Returned `0.05` on planet (`cpp_terrain_probe.txt`) |
| `Camera.far_range` | `WORKS` | Returned `5000` on planet (`cpp_terrain_probe.txt`) |
| `Camera.set_vertical_fov` / `set_near_range` / `set_far_range` | `WORKS` | Verified on spawned independent camera unit `#ID[465f4895f3dc98d1]` (`offscreen_cam_probe.txt`: `vfov=0.96, far=5000`) |
| `Camera.projection_type` / `Camera.mode` | `WORKS` | Both `cam1` and `cam2` returned `proj=1 mode=0` (`cam2_freecam.txt`) |
| `Mesh.visibility` | `WORKS` | Used in hybrid hide (`ship_stage_test.txt`) and `recorder.lua` |
| `Mesh.num_materials` | `WORKS` | Returned `nmat=1` (`ship_gpu_test.txt`) |
| `Mesh.material` | `WORKS` | Returned `[Material]` (`ship_gpu_test.txt`) |
| `Mesh.get_geometry_stats` | `WORKS` | Returned `(371, 20)` (`ship_gpu_test.txt`) |
| `Material.id64` | `WORKS` | Returned `IdString64` (`ship_gpu_test.txt`) |
| `Material.set_scalar` / `set_vector3` / `set_shader_pass_flag` | `WORKS` | Verified `ok=true` on `plane_primitive` material `29ddde373c760d73` (`sideways_api_log.txt`) |
| `Light.set_local_position` | `CRASHES` | Native C++ crash when called on Ship lights |
| `Light.set_color` | `CRASHES` | Native C++ crash when called on Ship lights |
| `Light.set_box_min` | `CRASHES` | Native C++ crash on live Ship box light `6906ba0515f518d7` (`player_log.txt`: `> box_light_setup`) |
| `Light.set_intensity` | `WORKS` | Verified `ok=true` on Ship directional sun light `6c86c7947576caf8` and spawned omni canopy `74915d42174457c4` (`150K..10M+`) |
| `Light.baked` / `node` / `set_enabled` / `set_cull_distance` / `set_fade_distance` | `WORKS` | Verified `ok=true` (`baked=false`, `node=1`) on `core/units/light_source`; `fade_distance` and `cull_distance` must be positive on omni lights (`0,0` culls at `0m`) |
| `Light.set_falloff_start` | `WORKS (CAVEAT)` | Sets effective radius on HD2 omni lights; `0` turns omni light off |
| `Light.set_falloff_end` | `WORKS (CAVEAT)` | Calls cleanly, but `Light.falloff_end` always reads back `0` on omni lights |
| `Light.set_type` | `WORKS (CAVEAT)` | `Light.set_type(l, 'directional')` succeeds and reads back `'directional'`, but HD2 ignores spawned directional lights (zero visible illumination) |
| `Light.enabled` | `MISSING` | Absent from `stingray_api_live.txt` |
| `LineObject.reset` | `WORKS` | Verified live |
| `LineObject.add_line` | `WORKS` | Verified live |
| `LineObject.add_sphere` | `WORKS` | Verified live |
| `LineObject.dispatch` | `WORKS` | Verified live |
| `Gui.rect` | `WORKS` | Used for RLE bitmap banners |
| `Gui.triangle` | `UNTESTED` | Present in `stingray_api_live.txt` |

### ProceduralMesh, RenderBuffer, Renderer & Float32Array
| API | Status | Notes / Evidence |
|---|---|---|
| `Float32Array()` / `Float32Array(n)` | `WORKS` | Verified live |
| `Float32Array.push` | `WORKS` | Verified live |
| `Float32Array.size` | `WORKS` | Verified live |
| `Float32Array.new` | `MISSING` | Absent from `stingray_api_live.txt` (call `Float32Array(...)` directly) |
| `RenderBuffer.create_buffer()` (0-arg) | `CRASHES` | Auto-skipped (`rb:create_buf_0arg`) |
| `RenderBuffer.format` | `UNCERTAIN` | Present in API index; live creation signature not resolved |
| `RenderBuffer.create_description` | `UNCERTAIN` | Present in API index; live creation signature not resolved |
| `ProceduralMesh.create()` (0-arg) | `CRASHES` | Auto-skipped (`pm:create_0arg`) |
| `ProceduralMesh.create(world)` | `CRASHES` | Auto-skipped (`pm:create_world`) |
| `ProceduralMesh.set_batch_info` / `add_resource` | `UNTESTED` | Blocked on finding a working `ProceduralMesh.create` signature |
| `Renderer.resource` | `WORKS (CAVEAT)` | Returns non-nil lightuserdata even for bogus names (`zz_nonexistent_rt_99999`, `yy_nonexistent_rt_88888`, `eq_dummy1=false`) and reused `PTR_2` across `"heightmap"`, `"bake_terrain_blending_normals"`, and `"gbuffer_depth"` (`cpp_terrain_probe.txt`, 14:39:06, 24ms, no crash). Cannot prove RT existence or read pixels from Lua. Calling `tostring()` on returned lightuserdata `CRASHES` C++ (`< rt_gbuffer_depth`). |
| `Renderer.is_d3d12_supported` | `WORKS` | Returned `false` cleanly (`sideways_api_log.txt`) |
| `Renderer.begin_stream_captures` / `end_stream_captures` | `WORKS (NO-OP)` | Both 0-arg calls returned `ok=true, nil` (`sideways_api_log.txt`), but order-swapped A/B (`stream_capture_probe.txt`: `STR 12.0/5.0` vs `SYNC 5.0/5.0`) proved it does not eliminate `Application.save_render_target`'s initial GPU flush stall |
| `Renderer.update_texture_base64` | `CRASHES` | Crashed C++ on `('custom/hd2_replay_terrain_color', 'AAAA')` (`sideways_api_trace.txt`: `> renderer_update_tex_probe`) |
| `Renderer.save_captured_frame` | `CRASHES` | Crashed C++ on 1-arg DDS path (`stream_capture_probe.txt`: `> save_captured_frame`) |

### Math, Transforms & IDs
| API | Status | Notes / Evidence |
|---|---|---|
| `IdString64.from_hex` | `WORKS` | Used across `recorder.lua` and `player.lua` |
| `IdString64.to_hex` | `WORKS` | Returns 16-char hex string; preferred equality check for `IdString64` (`Material.id64`), since Lua `==` and `IdString64.equal` fail to match reliably |
| `Matrix4x4.translation` | `WORKS` | Used in `recorder.lua` and `player.lua` |
| `Matrix4x4.rotation` | `WORKS` | Used in `recorder.lua` |
| `Quaternion.forward` | `WORKS` | Used in camera/anchor code |
| `Quaternion.from_elements` | `WORKS` | Used in `player.lua` and `terrain_capture.lua` |
| `Quaternion.identity` | `WORKS` | Returns identity quaternion |
| `Quaternion.look` | `WORKS (CAVEAT)` | Used for Theater free-cam; produces `NaN` if direction is parallel to `(0,0,1)` (straight up/down) - use `Quaternion.from_elements` for `-90 deg` pitch. |
| `Quaternion.slerp` | `WORKS` | Used for 15 Hz -> full-FPS bone/root interpolation |
| `Quaternion.to_elements` | `WORKS` | Used in `recorder.lua`, `terrain_capture.lua`, Theater |
| `Vector2.to_elements` | `WORKS` | Converts `Vector2` to plain floats |
| `Vector3.to_elements` | `WORKS` | Used across all scripts |
| `Math.ray_box_intersection` | `UNTESTED` | Present in `stingray_api_live.txt` |

### Input (Keyboard & Mouse)
| API | Status | Notes / Evidence |
|---|---|---|
| `Keyboard.button_index` / `button_id` | `WORKS` | Used across all scripts |
| `Keyboard.pressed` / `button` | `WORKS` | Used across all scripts |
| `Keyboard.F1..F12`, `UP`, `DOWN`, `LEFT`, `RIGHT` | `WORKS` | Constants verified in `stingray_api_live.txt` |
| `Mouse.button_index` / `button` | `WORKS` | RMB free-cam look verified |
| `Mouse.axis_index` / `axis` | `WORKS` | Mouse delta look verified |

### Networking (WebSocket & Http)
| API | Status | Notes / Evidence |
|---|---|---|
| `WebSocket(host, port, path)` | `WORKS` | Connected to `127.0.0.1:8765` in `0.018s` (`ws_probe.txt`) |
| `WebSocket.state` | `WORKS` | Verified `CONNECTING -> OPEN` |
| `WebSocket.send` (1-arg and 2-arg) | `WORKS` | Verified `64B..512KB` + `60 x 4KB` burst (`avg=0.033ms/send, max=1.000ms/send`) |
| `WebSocket.poll` | `WORKS` | Received all `69` ACKs (`ws_probe.txt`) |
| `WebSocket.close` | `WORKS` | Clean close (`ws_probe.txt`) |
| `Http.*` | `UNTESTED` | `get`, `post`, `status`, `response`, `error`, `close` present in `stingray_api_live.txt` |

### Plugins, Packages, Entities, Speedtree & Lua Stdlib
| API | Status | Notes / Evidence |
|---|---|---|
| `PluginManager.loaded_plugins` | `WORKS` | Returned `havok_physics`, `level_generation`, `wwise_plugin` |
| `PluginManager.load_plugin` | `FAILS` | Rejected `hd2_terrain_pluginw64_release.dll` (`nil`, no DllMain log) |
| `ResourcePackage.*` | `UNCERTAIN` | `flush`/`has_loaded`/`load`/`unload` exist; `getmetatable -> nil`; no constructor found |
| `EntityManager.*` | `UNTESTED` | Present in `stingray_api_live.txt` |
| `Speedtree.*` | `UNTESTED` | Present in `stingray_api_live.txt` (`42` speedtrees in level sample 1) |
| `Broadphase.*` / `InfluenceMap.*` | `UNTESTED` | Present in `stingray_api_live.txt` |
| `Script.temp_count` | `WORKS (CAVEAT)` | Returns 1 number (byte offset of unified temp math buffer, identical to `Script.temp_byte_count()`), NOT 3 numbers `(v, q, m)` as in older Stingray; verified live `0 -> 36` after 1 `Vector3` + 1 `Quaternion`. |
| `Script.temp_byte_count` | `WORKS` | Returns identical byte offset to `Script.temp_count()`. |
| `Script.set_temp_count` | `WORKS` | 1-arg `Script.set_temp_count(tc)` rewinds temp math pool cleanly (`36 -> 0`); required per unit in heavy loops to prevent C++ pool overflow at 380+ units. |
| `Script.new_array` / `new_table` | `WORKS` | Pre-allocates Lua array/table cleanly (`sideways_api_log.txt`: `arr=true:42`, `tbl=true:99`) |
| `Script.serialize` / `deserialize` | `WORKS` | Round-trips Lua tables cleanly in C++ (200 floats = `6420B`, `0.000ms`; ~16x larger than `BIN2`) |
| `Script.configure_garbage_collection` | `WORKS` | 0-arg call returned `ok=true, nil` (`sideways_api_log.txt`) |
| `PhysicsWorld.*` / `Actor.*` / `Wwise*` | `MISSING` | Absent from `stingray_api_live.txt` |
| `io.open` / `os.getenv` / `os.clock` / `os.date` | `WORKS` | Full local disk read/write and hot-reload verified |
| `loadstring` / `setfenv` / `debug.getregistry` | `WORKS` | Used by `loader.lua`, `player.lua`, `recorder.lua` |
| `package.loadlib` | `FAILS` | `ok=true fn=nil err=system error 577 where=open` (`terrain_loader.txt`) |

## 5. Tested Physics Drop-Probe Units

Verified Havok collision range on planet: **`r = 680m`** (`terrain_capture.log`: `3,814 hit + 3,287 hit_far` beyond `500m`, `34 out_of_bubble`).

| Hash | Name / Notes | Result | Evidence |
|---|---|---|---|
| `79ccffd281e3f3a9` | Ammo box (`AMMO_RES`, `half_z=0.155`) | `FALLS` | `terrain_capture.log` (`7,101/7,261` hits at `r=680m`), `ground_probe.log` (`24,744/25,899` refine hits) |
| `66cb402846eaaa31` | `link_8mm` casing (dynamic, `mass=0.1kg`) | `FALLS` | Earlier `sim_log.txt` (`dz=-4.158`, `bias=0.342`, `1,077` hits) |
| `a99ee4205a57fa06` | `rock_debris_01_meshparticle` | `STATIC` | Earlier `sim_log.txt` (`dz=0.000`) |
| `3464946b1d81992e` | `burrower_bile_grenade_mesh` | `STATIC` | Earlier `sim_log.txt` (`dz=0.000`) |
| 20 random world units (`38bf7860542e9d01`, `1b798f4f99a0b8c8`, ...) | First 20 sampled units in `terrain_probe.txt` | `STATIC` | `terrain_probe.txt` (all `dz=0.000`) |

## 6. Maintenance Rules

1. Never mark an API `MISSING` or `FAILS` without checking `stingray_api_live.txt` and citing a live log result.
2. Wrap every untested C++ signature in a disk-flushed breadcrumb guard (`> step` / `< step`) so crashes are captured once and auto-skipped on rerun.
