# HD2ReplayMod - User Guide (Pre-Alpha)

Complete install, recording, build, playback, and uninstall instructions for Windows.

---

## 1. Requirements

- **Official PC (Steam) copy of Helldivers 2** (Windows 10 / 11).
- **Python 3.10+** added to `PATH` (`python --version` in `cmd.exe`).
- *(Optional, recommended)* Speed up offline replay pack builds (`~5-10x` faster terrain & DSAR archive decompression):
  ```cmd
  pip install -r requirements.txt
  ```
  Pure Python stdlib works without `pip` if you skip this step.

---

## 2. Install

1. Open Windows Command Prompt (`cmd.exe`) inside the `HD2ReplayMod` folder.
2. Deploy the hot-reload loader (`9ba626afa44a3aa3.patch_0`):
   ```cmd
   deploy_loader.bat
   ```
   - `deploy_loader.bat` auto-detects `Helldivers 2\data` via your Steam Registry / `libraryfolders.vdf`.
   - If your game is in a custom folder, pass the `data` path explicitly:
     ```cmd
     deploy_loader.bat "D:\SteamLibrary\steamapps\common\Helldivers 2\data"
     ```
3. Keep the `HD2ReplayMod` folder where it is on disk (`patch_0` loads `replay\player.lua` and `replay\recorder.lua` directly from this folder at runtime). If you move the folder later, re-run `deploy_loader.bat`.

---

## 3. Recording a Mission

1. Launch Helldivers 2 and **drop onto a planet mission**.
2. Press **`F12`** once to start recording:
   - The game freezes briefly (~1s) while taking 7 clean top-down GPU depth + albedo terrain captures.
   - A blinking red **`REC MM:SS | ...`** banner appears in the top-left corner while recording is active.
   - Telemetry streams at 15 Hz to `%LOCALAPPDATA%\hd2dumps\replay_<timestamp>.hd2r`.
3. Press **`F12`** again to stop recording (or return to the Super Destroyer; recording stops cleanly on world change).
4. *(Optional)* Press **`Shift + F12`** in a mission to run a standalone top-down terrain capture without starting a full `.hd2r` recording.

---

## 4. Building the Replay Pack (`patch_1`)

After recording (you can leave the game closed while building):

1. In `cmd.exe` inside `HD2ReplayMod`:
   ```cmd
   build_replay.bat
   ```
2. This builds `%LOCALAPPDATA%\hd2dumps\replay_<timestamp>.hd2i` (fast stream index), reconstructs the 3x3 tiled 3D terrain mesh + texture, packs recorded units and map geometry into `Helldivers 2\data\9ba626afa44a3aa3.patch_1`, and runs an `OOB=0` audit.

### Useful flags
- Custom game path:
  ```cmd
  build_replay.bat --game-data "D:\SteamLibrary\steamapps\common\Helldivers 2\data"
  ```
- Optional GPU boot cap for 8 GB VRAM cards (default `0` = unlimited; pass e.g. `650` to skip extra distant props if needed):
  ```cmd
  build_replay.bat --max-gpu-mb 650
  ```
- Rebuild only terrain into `patch_2` for quick terrain testing:
  ```cmd
  build_replay.bat --terrain-only
  ```

---

## 5. Watching a Replay In-Game

**Recommended setup & current test scope:**
- **Tested on open-terrain Automaton (Bot) planets only.** Other factions (Terminids, Illuminate), city maps, and caves are not tested yet.
- **Run playback on the Super Destroyer** (in-game orbital/Ship Theater stage gives clean space framing without mission AI or combat interference). Theater spawns a built-in 4-light omni canopy (`F11` to adjust brightness), though skyboxes and directional sun/shadows still come from the planet the Destroyer is orbiting.
- **Turn off the in-game HUD** in Helldivers 2 **Settings -> HUD** while watching for a clean cinematic view.

**Controls:**
- **`F7`** - Play / Stop latest replay (auto-opens `+500m` Clean Space Theater on the Ship; plays at original coordinates on a planet).
- **`Shift + F7`** - Play / Stop anchored 6m in front of your diver.
- **`F8`** - Play / Pause (free-cam, `1`-`4` player follow, and `Left`/`Right` scrubbing still work while paused).
- **`F9`** - Toggle `+500m` Clean Space Theater + 6-DOF Free-Cam:
  - Move: **`W A S D`**, **`Space`** (up), **`C`** or **`Left Ctrl`** (down), hold **`Shift`** for 3x speed.
  - Look: hold **`Right Mouse Button + Mouse`** or **`I J K L`**.
- **`1` - `4`** *(while in Theater)* - Lock camera onto active Helldiver 1-4 (`W`/`S` zoom in/out, `RMB`/`IJKL` orbit). Automatically reacquires across reinforcements.
- **`5`** *(while in Theater)* - Exit player follow back to free-cam.
- **`Left / Right`** - Rewind -3s / Skip +3s (hold to scrub).
- **`Up / Down`** - Cycle playback speed (`0.25x`, `0.50x`, `1.00x`, `2.00x`).
- **`F10`** - Toggle static map props (`ON` / `OFF`, takes effect on next `F7`).
- **`F11`** - Cycle Theater light brightness (`DAY` / `BRIGHT` / `HIGH` / `SOFT` / `DIM` / `OFF`).
- **`F6`** - Hot-reload `replay\player.lua` and its `replay\player\` submodules (plus `recorder.lua` if loaded) from disk without restarting the game.

---

## 6. Uninstall

To cleanly remove `patch_0`, `patch_1`, and `patch_2` (plus `.stream` and `.gpu_resources` sidecars) from `Helldivers 2\data`:

```cmd
uninstall.bat
```
(Or pass your custom `Helldivers 2\data` path as argument 1.)

Note: uninstalling leaves your recorded `.hd2r` files and logs untouched in `%LOCALAPPDATA%\hd2dumps\` in case you want to replay them later.

---

## 7. Files & Troubleshooting

All recordings, captures, and logs live in `%LOCALAPPDATA%\hd2dumps\`:
- `replay_<timestamp>.hd2r` - Recorded match telemetry and static prop snapshot.
- `replay_<timestamp>.hd2i` - Stream byte-offset index.
- `latest_replay.txt` - Filename loaded by default when pressing `F7`.
- `loader.log` - Hot-reload loader and `F12` errors.
- `player_log.txt` - In-game replay spawn/playback log.
- `terrain_capture.txt` - Top-down GPU capture diagnostics.
- `build_replay_log.txt` - Full output of the last `build_replay.bat` run.

**Common issues:**
- **Game updated and `build_replay.bat` errors or spawns wrong meshes:** Delete `%LOCALAPPDATA%\hd2dumps\hd2_archive_index_v1.pkl` and re-run `build_replay.bat` so it re-indexes the updated game archives.
- **`F12` didn't start recording:** Check `%LOCALAPPDATA%\hd2dumps\loader.log`, and make sure you pressed `F12` after dropping onto a mission (`>= 1000` world units).
- **Nothing spawns or terrain is missing on `F7`:** Verify `build_replay.bat` completed with `Audit PASS ... OOB=0` **before** launching the game (Stingray only mounts `patch_1` on game boot).

For code structure, module ownership, and Stingray Lua invariants, see [docs/ARCHITECTURE.md](ARCHITECTURE.md) and [replay/player/README.md](../replay/player/README.md).
