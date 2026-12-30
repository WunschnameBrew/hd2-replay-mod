# Known Issues & Roadmap

Current bugs, missing features, and open work for **HD2ReplayMod**.

See [CHANGELOG.md](CHANGELOG.md) for what is already fixed or shipped.

---

## 1. Validation & Faction Coverage

- **Full enemy & faction validation run still required:** Core playback is tested mainly on open-terrain Automaton (Bot) planets. A systematic validation pass across every enemy unit type, variant, faction, and biome is still pending.
- **Voteless & plain Illuminate troops not rendering:** Standard Illuminate infantry / Voteless fail to appear in recorded matches (some spawns drop during `patch_1` closure resolution or fail bone/rig matching).
- **Missing or pruned units on build:** A small number of units/attachments still drop during `patch_1` packing (`missing_sm_*` / `missing_tex_*` or unresolved dependencies), causing missing sub-parts or absent props in playback.
- **Untested biomes:** Urban/city maps and cave/underground maps have not been validated yet.

## 2. Visuals, Lighting & Effects

- **Planet-independent Theater lighting (partial):** A 4-light omni canopy (`F11` brightness presets) now illuminates Theater playback regardless of planet day/night cycles, but skyboxes and global directional sun/shadows still follow the orbited planet because Helldivers 2's deferred renderer ignores spawned directional lights.
- **Particles & weapon fire VFX:** Gunfire muzzle flashes, tracers, thrusters, blood/sparks, and explosions (`World.create_particles` / animation event stream) are not recorded or spawned yet.
- **Mid-match stratagem beacons, grenades & orbitals:** Thrown stratagem beacons (blue/red), active grenades, and incoming orbital/Eagle strikes spawned after the initial match sweep are not yet tracked or rendered.
- **Building & prop destruction:** Static map structures (`STATIC|`) are snapshotted once at recording start, so buildings destroyed mid-match remain intact for the whole replay.
- **Dynamic terrain deformation:** Explosion craters and ground deformation from orbitals/airstrikes are not updated during playback.

## 3. Animation, Rigging & Physics

- **Misplaced enemy weapons & variant edge cases:** Some enemies still spawn with slightly offset or misoriented weapons, and remaining multi-part enemy variants (such as different Strider configurations) need cleanup.
- **Items near the player at recording start:** Loose pickups, packs, or small props close to a Helldiver when recording starts can be paired as rigid diver attachments and float/follow the diver at an offset during playback.
- **Startup crash on certain enemy attachments:** Certain enemy attachment hashes can still trigger a crash shortly after playback starts (under investigation).
- **Sliding enemies / missing bone animations:** Certain enemy units still move with root-only transforms and slide/bounce without skeletal leg animations.
- **Destroyed/damaged sub-meshes visible on spawn:** Freshly spawned enemies show all default meshes active (including damaged/destroyed parts) because per-unit `Mesh.visibility` masks are not yet recorded and restored.
- **Non-rotating turrets & emplacements:** Several cannon turrets and static emplacements fail to track aim rotation during playback.
- **Random meshes stretching into infinity:** Occasional non-diver meshes stretch across the map due to unrecorded child/cloth nodes receiving invalid transforms.
- **Vehicle sink & drift:** Vehicles (such as the FRV) can gradually sink or drift when Havok physics reasserts itself after spawning.
- **Remaining cape attachment edge cases:** Standard Helldiver capes are fixed for prone/diving poses, though untested cape variants need verification.

## 4. Theater HUD, Controls & Usability

- **Proper Theater HUD & control system:** Playback currently relies on raw keyboard hotkeys and minimal bitmap toast text. A clean, resolution-friendly Theater HUD (scrubber timeline bar, play/pause/speed indicators, camera mode and player slot HUD, and clearer on-screen controls) is planned.
- **In-game replay picker & multi-replay switching:** Selecting or switching between `.hd2r` recordings currently requires rebuilding `patch_1` and restarting the game when changing maps/replays.
- **Ship input passthrough in Theater:** Flying the Theater free-cam with `WASD` still moves your real Helldiver on the hidden Super Destroyer below, which can trigger Ship terminal prompts (e.g. `[E] ARMORY`) if the in-game HUD is on.

## 5. Terrain Capture & Recording Performance

- **Buildings & overhangs baking into terrain:** Top-down bare terrain depth capture still catches some structures and roofs, which can seal caves/underpasses shut in the heightmap; tighter structure exclusion and denser low-altitude diver-zone camera passes are needed.
- **Difficulty-10 recording FPS overhead:** High unit counts in D10 fights still create noticeable Lua/capture overhead (bone transforms + disk streaming); further optimization and an optional RAM write buffer are planned.
- **Initial terrain capture frame hitch:** Pressing `F12` causes a brief stall while capturing and flushing the 7 top-down GPU depth/albedo `.dds` targets.
- **8 GB GPU VRAM tuning:** Tighter texture/LOD deduplication and optional pruning profiles in `builder\` to keep `patch_1` `DataGPU` sizes comfortable on lower-VRAM cards.
