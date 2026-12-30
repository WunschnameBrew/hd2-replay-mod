# replay/player/ Submodules

Modular components loaded from disk by `replay\player.lua` via `HD2_MOD_ROOT`.
Each `.new(deps)` module keeps its own Lua 5.1 upvalue budget and owns one subsystem.

| File | Constructor / Exports | Owns | Dependencies (`deps`) |
|---|---|---|---|
| `ui.lua` | `{ DUMP_DIR, plog, draw_toast, drop_gui, reset_gui, fmt_clock }` | `player_log.txt` writer, 5x7 RLE toast UI, safe GUI teardown/reset | None |
| `parser.lua` | `M.new(deps)` -> `{ find_latest_replay, load_replay_file, load_replay_index, read_stream_tick, find_bracket, ensure_stream_bracket, load_replay_terrain_meta, load_unit_aliases }` | `.hd2r` RAM loader, `.hd2i` streaming tick reader + 2-slot cache, terrain/alias metadata | `dump_dir`, `max_inmem_bytes`, `plog` |
| `theater.lua` | `M.new(deps)` -> `{ state, is_ship_world, apply_cam, cycle_light, start, stop, get_active_divers, step_cam }` | `+500m` Clean Space hide/restore, `F11` 4-light omni canopy lighting, 6-DOF free-cam, `1`-`4` / `5` diver follow | `plog`, `play`, `cleanup_replay`, `has_nodes`, `find_gameplay_camera`, `get_key_id`, `is_down` |
| `puppets.lua` | `M.new(deps)` -> `{ destroy_puppet, safe_spawn_unit, spawn_puppet_for_unit, update_puppet, step_stream_playback, repin_drifting_puppets }` | Safe unit spawning, `World.link_unit` / `unlink_unit`, bone slerp/lerp, `align_att_bone`, `align_cape_cloth`, Havok drift repin | `play`, `plog`, `gizmo_hashes`, `diver_hash`, `missing_unit_hash`, `max_spawns_per_frame`, `parser` |

## Entry Point (`..\player.lua`)

`replay\player.lua` loads the submodules above via `load_submod()`, owns the `play` state table, orchestrates `start_replay()` / `step_playback()` (terrain + bounds-clipped static prop spawning), handles playback hotkeys (`F7`, `F8`, `F9`, `F10`, `F11`, `1`-`5`, arrow keys), and implements `update`, `render`, `shutdown`, `on_world_reset`, and `is_busy`.
