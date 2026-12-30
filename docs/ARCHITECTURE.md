# HD2ReplayMod Architecture

Overview of how the mod records, packs, and plays back Helldivers 2 matches.

---

## 1. End-to-End Pipeline

1. **Hot-Reload Loader (`loader/`, packed as `patch_0`)**
   - `deploy_loader.bat` at the mod root runs `loader\build_loader.py` + `loader\hd2_patch.py` to locate `Helldivers 2\data` from Steam, patch `MOD_ROOT` paths into `loader.lua`, compile/pack it into `9ba626afa44a3aa3.patch_0`, and audit the output (`magic=0xF0000011`, `OOB=0`).
   - `loader\loader.lua` boots `replay\player.lua` and toggles `replay\recorder.lua` on `F12` (`Shift+F12` runs standalone terrain capture). `F6` reloads everything from disk without restarting the game.

2. **In-Mission Capture (`replay\recorder.lua` + `replay\terrain_capture.lua`)**
   - On `F12` during a mission, `terrain_capture.lua` runs inside `on_render()` using an offscreen `cam2` + `Viewport` + `ShadingEnvironment` to dump 7 top-down `linear_depth` (`R32_FLOAT` meters) and `gbuffer0` (unlit PBR albedo) `.dds` shots + `terrain_meta.txt` into `%LOCALAPPDATA%\hd2dumps\`.
   - `recorder.lua` snapshots static map props (`STATIC|`), tracks divers + equipment attachments (`ATTACH|`) + animated units in range, and streams 15 Hz root and bone transforms (`T|`) to `replay_<ts>.hd2r`.

3. **Offline Pack Builder (`builder\`)**
   - `build_replay.bat` at the mod root launches `builder\build_ingame_replay_pack.py`, which builds `<stem>.hd2i` (byte-offset seek index for streaming playback), computes played-area bounds, stitches the `3x3` terrain heightmesh and textures from the `.dds` dumps, extracts referenced unit/rig/material/texture closures from game archives into `9ba626afa44a3aa3.patch_1`, packs the custom Theater omni light unit (`custom/hd2_theater_omni_light`), and clones `HKIK` physics units with zeroed `Header.StateMachine` (`replay_unit_aliases.txt`).

4. **In-Engine Playback (`replay\player.lua` + `replay\player\`)**
   - Streams `.hd2r` frames via `.hd2i` keeping only two tick snapshots in Lua RAM, spawns unit puppets + linked armor/capes, interpolates root and bone poses, provides the `+500m` Clean Space Theater camera (`F9` / auto on Super Destroyer) and `1`-`4` diver follow, and lights the stage with a 4-light omni canopy (`F11` brightness presets).

---

## 2. Module & File Map

| Path | Role |
|---|---|
| `deploy_loader.bat` | Root Windows CLI entrypoint to build and deploy `patch_0` |
| `build_replay.bat` | Root Windows CLI wrapper for `builder/build_ingame_replay_pack.py` |
| `uninstall.bat` | Root Windows CLI entrypoint to remove `patch_0..2` and sidecars cleanly |
| `loader/build_loader.py` | Packs `loader.lua` into `patch_0`, audits it, and handles `--deploy` / `--uninstall` |
| `loader/hd2_patch.py` | Steam library auto-detection and Stingray archive read/write helpers |
| `loader/loader.lua` | Runtime Lua 5.1 hook loaded by HD2; dispatches `F6`, `F12`, and `Shift+F12` |
| `replay/recorder.lua` | In-mission `F12` telemetry recorder and `REC` overlay |
| `replay/terrain_capture.lua` | Offscreen top-down GPU depth + albedo capture (`cam2` inside `on_render()`) |
| `replay/player.lua` | Thin playback entry point, submodule wiring, `start_replay`, hotkeys, `update`/`render` |
| `replay/player/ui.lua` | `player_log.txt` logger, RLE 5x7 font, `draw_toast`, GUI cleanup, clock format |
| `replay/player/parser.lua` | `latest_replay.txt`, `.hd2r`/`.hd2i` parser, sliding tick reader, terrain/alias meta |
| `replay/player/theater.lua` | `+500m` Clean Space hide/restore, 4-light omni canopy (`F11`), 6-DOF free-cam, `1`-`4` diver follow camera |
| `replay/player/puppets.lua` | Safe spawner, `World.link_unit`, bone slerp/lerp, attachment & cape cloth alignment |
| `replay/unit_filters.lua` | Editor gizmo/volume unit hashes skipped by recorder and player |
| `builder/build_ingame_replay_pack.py` | CLI `main()`, HKIK clones, `patch_1` packer, audit, and GPU diagnostics |
| `builder/terrain_builder.py` | Heightmap reconstruction, albedo texturing, normal packing, and 3x3 terrain tiles |
| `builder/replay_index.py` | `.hd2i` seek index builder, hash parser, and `compute_played_bounds` |
| `builder/build_replay_pack.py` | Stingray archive parser, dependency closure walker, and `patch_1` writer |
| `builder/unit_filters.py` | Python mirror of skipped hashes used by `builder/` |
| `docs/GUIDE.md` | Install, recording, building, playback, and uninstall instructions |
| `docs/HOTKEYS.txt` | Quick hotkey cheat sheet |
| `docs/API_LEDGER.md` | Verified Stingray Lua 5.1 API behavior, caveats, and C++ crash traps |

---

## 3. Runtime Hot-Reload (`F6`)

Stingray's `require()` searches only packed `.package` archives, not loose disk files. To support editing without rebuilding `patch_0`:

- `loader.lua` reads `MOD_ROOT` baked in at deploy time and runs `replay\player.lua` inside an environment containing `HD2_MOD_ROOT = MOD_ROOT`.
- `replay\player.lua` defines `load_submod(rel_path)`, which reads each file under `HD2_MOD_ROOT` using `io.open`, compiles it via `loadstring(src, '@' .. rel_path)`, and runs it cleanly.
- Pressing `F6` calls `shutdown()`, reloads `replay\player.lua` and every submodule in `replay\player\` (and `recorder.lua` if loaded) from disk.

---

## 4. Stingray Lua 5.1 Invariants (Read Before Editing)

Check `docs/API_LEDGER.md` before adding new engine calls. Key rules enforced across `replay\`:

- **Lua 5.1 60-upvalue limit:** Keep submodules small and pass explicit `deps` tables to `.new(deps)` instead of huge single-file closures.
- **No cached Stingray math objects across frames:** Stingray wipes its temporary math allocator every frame; reusing a `Vector3`, `Quaternion`, or `Matrix4x4` from an earlier frame writes `NaN` or garbage. Always store plain Lua numbers and construct math objects inside per-frame functions.
- **Never touch a dead `World*`:** When `Application.main_world()` changes (Ship <-> Planet), Stingray frees the old world immediately. Reset Lua tables/GUI refs (`ui.reset_gui()`, `cleanup_replay(nil, ...)`) without calling `World.*` on the previous handle.
- **`World.link_unit` root space:** Linking attachment `ah` to diver `h` (`World.link_unit(w, ah, 1, h, 1)`) puts `ah` node 1 in parent-local space. Reset node 1 to `(0,0,0)` / identity once at spawn, never write world `rpos`/`rrot` to it afterward, and call `World.unlink_unit` before `World.destroy_unit`.
- **`Unit.copy_scene_graph_local_from` raw-index hazard:** It copies local transforms by raw 1-based node index, not by bone name. Do NOT call it across diver/attachment rigs, or unrecorded attachment nodes (e.g. cape cloth parents) get overwritten by unrelated bones.
- **Plain ASCII only:** Keep all Lua, Python, `.bat`, and doc files ASCII-only (`non_ascii=0`) with zero hardcoded user paths.
