# Changelog

All notable changes to **HD2ReplayMod** are documented in this file.

## [0.1.2-prealpha] - 2027-01-02

### Added & Performance
- Added [docs/BENCHMARKS.md](docs/BENCHMARKS.md) documenting the 3-way Difficulty 10 Automaton comparison (`v0.1.0` vs `v0.1.1` vs `v0.1.2`), the 150-unit Ship synthetic progression, offline `patch_1` size numbers, and the Stingray plain Lua 5.1 engine floor.
- Binary `.hd2r` v2 (`BIN2`) tick format across `replay\recorder.lua`, `builder\replay_index.py`, `replay\player\parser.lua`, and `replay\player.lua` (opened in `'wb'`/`'rb'` binary mode, fully backwards compatible with legacy ASCII `T|` replays):
  - Replaces ASCII float ticks with compact `B` binary records using smallest-3 `int16` quaternions, `int32` millimeter roots, `int16` 0.5mm local bone positions, 5-byte `SAME_AS_PREV` markers for motionless units, and 2-second keyframes (`~148 MB/min` -> `~16.4 MB/min`, `59.6 MB` for a ~3.6m fight).
- Canary-bone sleep (`can_sleep_boned`) in `replay\recorder.lua`: skips reading remaining bones on locked enemy rigs whose root and up to 3 canary bones did not move since the last tick, while preserving full 15 Hz fidelity on all moving units and Helldivers.
- Combined live benchmark (scene/planet-dependent):
  - Solo (~3.6m fight): cut median `bone_ms` from `78-87 ms/s` to `30 ms/s`, `io_ms` to `0.0 ms/s`, `avg_mod_ms` to `0.34 ms/frame`, and `peak_mod_ms` to `1.0 ms` across up to `252` uncapped boned units (`59.6 MB`, `~16.4 MB/min`).
  - Full 4-player match (19.4m, `16,400` ticks): `497.52 MB` (`25.67 MB/min`), `0.63 ms/frame` avg, `2.0 ms` median peak, `8.8 FPS` cost (`115.3 FPS`), median `281` / peak `397` tracked boned units, zero crashes.
- 60% keyboard alternate playback controls in `replay\player.lua`: added `P` (pause/resume), `,`/`.` (scrub `-3s`/`+3s`), and `U`/`O` (speed down/up) alongside arrow keys and `F8`.
- Opt-in gitignored dev hook slots (`hooks\recorder_hook.lua`, `hooks\player_hook.lua`) in `replay\recorder.lua` / `replay\player.lua`, with recorder `prof_*` timers gated behind `enable_prof(true)` so shipping runs pay zero profiler overhead.
- Mutually exclusive frame-budget scheduler (`run_bg_work`, inter-tick background frame reservation when FPS >= 60, `World.units` allocation isolation, `SCAN_INTERVAL = 1.5s`) plus an adaptive `~0.8 ms` moving-average background batch scaler (`adapt_bg_batch`) in `replay\recorder.lua`, replacing fixed `STATIC_PER_FRAME`/`SCAN_PER_FRAME` caps across CPU tiers (`sweep_ms` halved `8.0 -> 4.0 ms/s`, `>2ms` spike frequency cut `34.7% -> 18.2%`).
- Active-bone-only (`uflags == 4`) and root-only-moved (`uflags == 3`) `BIN2` delta records across `replay\recorder.lua`, `replay\player\parser.lua`, and `builder\replay_index.py` (cuts synthetic packet size by `-38.6%` and removes sub-unit quantization wobble on stationary torso bones while preserving 2s full keyframes).
- `Script.new_array` scratch pre-allocation and lazy 2-byte `Q16_LUT` / `U16_LUT` lookup tables in `replay\recorder.lua` (cuts 150-unit synthetic tick time `1.192 -> 0.767 ms/tick`, `-35.7%`, and `bone_ms_s` `15.75 -> 9.62 ms/s`; validated at `~0.44 ms/frame` across `322` boned units in a 3.1m live bot drop).
- Safe `2.0s` per-hash self-healing `bone_prof` recheck in `replay\recorder.lua` (`Script.set_temp_count` isolated), unfreezing enemy legs that stood still during initial sampling.
- `BC1/DXT1` terrain texture compression (`dxgi=71/72`, NumPy + pure-Python stdlib fallback) with full mipmaps enabled by default (`--terrain-format bc1|rgba8`, `--no-mips`), `--quality 1|2|3` presets (`1=3x3@1024` `6.0 MB` default, `2=3x3@2048` `24.0 MB`, `3=4x4@2048` `42.7 MB`), and a `> 500 MB` boot `DataGPU` warning in `builder\terrain_builder.py` and `builder\build_ingame_replay_pack.py` (6x terrain VRAM reduction from `36.0 MB` single-mip `RGBA8` to `6.0 MB` 11-mip `BC1`).
- Opt-in `--strip-mip0` flag in `builder\build_ingame_replay_pack.py`: drops mip-0 on `>= 512 px` single-slice vanilla textures (verified live in Theater: `-554.75 MB` `.stream` `763 -> 208 MB` and `-24.00 MB` boot `DataGPU` across `402` trimmed textures, `OOB=0`).
- Exit-code-preserving `pause` at the end of `build_replay.bat`, `deploy_loader.bat`, and `uninstall.bat` so double-clicked terminals remain open.

### Fixed
- Stingray per-frame temp math pool overflow crashes at 380-400+ units in 4-player matches (added per-unit 1-arg `Script.temp_count` / `Script.set_temp_count` rewind in `replay\recorder.lua`, `replay\player\puppets.lua`, and `replay\player.lua`, plus split `start_tick_job` and `step_tick_job` onto separate frames).
- `can_sleep_boned` nil arithmetic error when shared `bone_prof` grew canary indices (`prof.ver` / `e.canary_ver` guard plus `log_rec_err` and `rec.tick_job = nil` recovery in `replay\recorder.lua`).
- Batch-1 dead-unit bone read crash between `start_tick_job` and `step_tick_job` frames (always verify `Unit.alive` + `nsg >= max_node` in `step_tick_job` and guard `Unit.world_pose` in `step_discovery_sweep`).
- `BIN2` root stride bug in `builder\replay_index.py` (`_iter_bin_tick_roots` advanced `+24` instead of `+18`, misaligning `uid=2` anchor in 4-player replays and causing float32 precision collapse / voxel corruption in Theater).
- Immediate Theater playback C++ crash on 1-node static-physics props (`4669a2530c3ca4b7`, `matched=1/13`) passed to `World.link_unit` in `replay\player\puppets.lua` (tightened to `u.is_diver or matched >= 2`).
- Visible 1-pixel multi-tile terrain seam lines caused by Stingray's `WRAP` sampler bleeding opposite edges at `u=0`/`1` (fixed via float16-exact `1/256` UV gutter sampling continuous neighbor terrain in `builder\terrain_builder.py`).

## [0.1.1-prealpha] - 2026-12-30

### Added
- Automatic played-area terrain bounds (`compute_played_bounds`) in `builder\build_ingame_replay_pack.py` (filters orbital Hellpod/Destroyer `z > 180m` outliers, concentrates terrain detail by `1.79x-4.25x` with `--no-auto-bounds` fallback).
- Out-of-bounds static prop pruning in `builder\build_ingame_replay_pack.py` and runtime bounds clipping (`+/-5m`) in `replay\player.lua`.
- Modular player architecture under `replay\player\` (`ui.lua`, `parser.lua`, `theater.lua`, `puppets.lua`, `README.md`) hot-reloaded on `F6` via `HD2_MOD_ROOT`.
- `docs\ARCHITECTURE.md` covering the full pipeline, module map, `F6` hot-reload flow, and Stingray Lua 5.1 invariants.
- Parent-local attachment offsets on `ATTACH|` (`ox,oy,oz`) with backwards-compatible parsing in `replay\player\parser.lua` and `replay\player\puppets.lua`.
- Planet-independent Theater 4-light omni canopy (`custom/hd2_theater_omni_light` packed by `builder\build_ingame_replay_pack.py`, spawned in `replay\player\theater.lua` with editor gizmo meshes hidden) and `F11` brightness preset cycling (`DAY`, `BRIGHT`, `HIGH`, `SOFT`, `DIM`, `OFF`).

### Changed & Performance
- `replay\recorder.lua`: persistent scratch tables, frame-spread 15 Hz bone capture (`start_tick_job` / `step_tick_job`) with dynamic frame-budget splitting (`ema_dt`), per-unit-hash static-bone auto-pruning (Helldivers stay 100% full), and slimmed `REC MM:SS` indicator (cut peak recording stutter from `8-13 ms` to `3-4 ms` and UI cost ~70%).
- `replay\terrain_capture.lua`: time-sliced bare-unit discovery (`PREP_PER_FRAME = 1500`) once in `step_prep()` instead of rescanning ~11,770 units per shot (`7/7` shots in `788 ms`).
- Offline builder organized into top-level `builder\` (`build_ingame_replay_pack.py`, `terrain_builder.py`, `replay_index.py`, `build_replay_pack.py`, `unit_filters.py`, `README.md`) invoked directly by root `build_replay.bat`.
- Root Windows CLI scripts (`deploy_loader.bat`, `build_replay.bat`, `uninstall.bat`) moved directly into `HD2ReplayMod\` for 1-click access.
- Removed arbitrary unit, bone, projectile, and static prop caps (`MAX_TRACKED_UNITS`, `MAX_BONED_ENEMIES`, `MAX_ENEMY_BONES`, `MAX_PROJ_UNITS`, `MAX_PLAYBACK_UNITS`, `MAX_STATIC_PROPS`) plus changed default `--max-gpu-mb` to `0` (unlimited; optional limit still supported).
- `docs\API_LEDGER.md`: synced newly tested Stingray APIs (`World.link_unit` / `unlink_unit`, `Unit.copy_scene_graph_local_from` raw-index caveat, `ShadingEnvironment.material` 1-arg crash, `World.animation_event_stream_get`, `World.create_particles`, `World.replay`, `Light.set_box_min` crash, `Light.set_type`, `Light.set_falloff_start`/`end`, positive `fade_distance`/`cull_distance`, and `IdString64.to_hex`).

### Fixed
- Native C++ attachment root linking via `World.link_unit` / `World.unlink_unit` in `replay\player\puppets.lua`.
- Enemy sub-unit attachment tracking (`recorder.lua`: widened match bounds, small co-located sub-units, `STATIC|` enemy sub-unit exclusion, and `seen_static` scan-order race fix) so backpacks, arms, eye cones, and Strider cabins stay attached instead of freezing or detaching.
- Enemies past #150 no longer drop their skeleton bones and slide with root-only transforms.
- Helldiver capes sticking straight up while diving/prone (`node 42` cloth mesh parent on `3c33cf10a26cbb3e` now anchored to `cape1` via bind-pose 4x4 matrix offset in `align_cape_cloth`).
- Floating static buildings outside shrunk terrain bounds.
- Snow/ice terrain horizontal wave banding in `builder\terrain_builder.py` (`_destride_rows`).
- Horizontally flipped enemies caused by `FbxAxisSystem_ConvertNode` direct-child bones (`replay\player\puppets.lua`, `replay\recorder.lua`).
- Bloody Helldiver undergarment gib meshes (`m_undergarment_standard_gibs`) showing on intact divers (`replay\player\puppets.lua`, `replay\recorder.lua`).
- Per-tick `bone_prof` sample counting in `replay\recorder.lua`.

## [0.1.0-prealpha] - 2026-12-28

- Initial public pre-alpha release:
  - `loader\` (`patch_0`): Steam library auto-detection (`deploy_loader.bat`), clean removal (`uninstall.bat`), and runtime Lua 5.1 hot-reload hook (`F6`, `F12`, `Shift+F12`).
  - `replay\recorder.lua` + `replay\terrain_capture.lua`: 15 Hz match telemetry recorder with `REC` indicator and 7-shot top-down GPU `linear_depth` + `gbuffer0` terrain capture.
  - `replay\build_ingame_replay_pack.py` (`build_replay.bat`): offline `3x3` terrain mesh/texture generator, native unit closure packer (`patch_1`), and `.hd2i` streaming seek index.
  - `replay\player.lua`: in-engine 3D replay player with `+500m` Clean Space Theater (`F7`/`F8`/`F9`/`F10`), `1`-`4`/`5` Helldiver follow camera, scrubbing (`Left`/`Right`), and speed control (`Up`/`Down`).
  - `docs\`: `GUIDE.md`, `HOTKEYS.txt`, and `API_LEDGER.md`.
