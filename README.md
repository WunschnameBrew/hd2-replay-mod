# HD2ReplayMod

In-engine 3D match replay mod for Helldivers 2.
Record Helldivers 2 missions and play them back in 3D inside the game with a free-cam and player follow camera.

## Status

**Pre-Alpha** (`v0.1.2-prealpha`) - early public pre-alpha build. Core recording, GPU depth terrain capture, asset packing, and in-engine Theater playback work, with rough edges left to polish.

## Screenshots

![Ship Theater paused next to Automaton tanks](docs/screenshots/image1.jpg)

![Front-facing squad free-cam in Ship Theater](docs/screenshots/image2.jpg)

https://github.com/user-attachments/assets/0bf4e812-6171-4ee5-acf0-02d15ef89c00

## AI Disclosure

Fully vibe-coded. Not one line is from me. I do run every test myself before release, whatever that is worth. Bugs are expected and I definitely don't take responsibility for your account getting flagged or worse. This is a mod for entertainment purposes only and should be used at your own risk.

If you do not like that AI was used, feel free to fork this or rewrite it from scratch by hand. My engine findings in `docs/API_LEDGER.md` are included to help with that.

## Requirements

- **Official PC (Steam) version of Helldivers 2** on Windows 10/11
- **Python 3.10+** (`python` on `PATH`)
- *(Optional)* Fast math/decompression libraries (`numpy`, `Pillow`, `lz4`):
  ```cmd
  pip install -r requirements.txt
  ```

## Quick Start (Windows `cmd.exe`)

1. Deploy the hot-reload loader (`patch_0`):
   ```cmd
   deploy_loader.bat
   ```
   (Auto-detects `Helldivers 2\data` from Steam, or pass the `data` path as argument 1.)
2. Drop into a mission and press **`F12`** to start/stop recording (look for the blinking red `REC` indicator in the top-left corner).
3. Close the game (or exit before rebooting) and build the replay pack (`patch_1`):
   ```cmd
   build_replay.bat
   ```
   Optional flags: `--quality 1|2|3` (terrain texture preset, default `1`) and `--strip-mip0` (drops top mip on vanilla textures to shrink `.stream` size ~73%).
4. Launch the game **onto the Super Destroyer** (recommended for playback), turn **off the in-game HUD** in Helldivers 2 settings for a clean view, and press **`F7`** to watch:
   - `F8` or `P` Pause | `F9` Clean Space Theater free-cam (`WASD` + `Space`/`C`/`Shift` + `RMB`)
   - `F10` Toggle static props | `F11` Cycle Theater light brightness
   - `1`-`4` Follow player (`W`/`S` zoom, `RMB` orbit) | `5` Exit follow
   - `Left`/`Right` (or `,`/`.`) Scrub -/+3s | `Up`/`Down` (or `U`/`O`) Speed (`0.25x`..`2.00x`)
5. Uninstall all mod patch files cleanly from `Helldivers 2\data`:
   ```cmd
   uninstall.bat
   ```

See [docs/GUIDE.md](docs/GUIDE.md) for the full setup & troubleshooting guide and [docs/HOTKEYS.txt](docs/HOTKEYS.txt) for all controls.

## Layout

- `deploy_loader.bat` / `build_replay.bat` / `uninstall.bat` - Direct Windows `cmd.exe` entrypoints at the mod root
- `loader/` - Runtime Lua 5.1 hot-reload hook (`patch_0` builder and Steam auto-detect)
- `replay/` - In-mission Lua recorder (`recorder.lua`), GPU terrain capture (`terrain_capture.lua`), and Ship Theater player (`player.lua`)
- `replay/player/` - Modular playback submodules (`ui.lua`, `parser.lua`, `theater.lua`, `puppets.lua`, `README.md`)
- `builder/` - Modular offline pack builder (`build_ingame_replay_pack.py`, `terrain_builder.py`, `replay_index.py`, `build_replay_pack.py`, `unit_filters.py`, `README.md`)
- `docs/` - Setup guide (`GUIDE.md`), architecture & module map (`ARCHITECTURE.md`), benchmarks (`BENCHMARKS.md`), hotkeys (`HOTKEYS.txt`), and Stingray Lua API ledger (`API_LEDGER.md`)
- `CHANGELOG.md` - Release history and changes per version
- `KNOWN_ISSUES.md` - Current known bugs, missing features, and open roadmap

## Known Pre-Alpha Limits

- **Validated primarily on open-terrain Automaton (Bot) planets.** Terminids and Illuminate have initial smoke-test runs (zero crashes, though plain Illuminate/Voteless troops still drop during packing); urban/city biomes and cave/underground maps are untested.
- Super Destroyer Theater includes a built-in `F11` 4-light omni canopy for visibility at night, though skyboxes and directional sun/shadows still depend on whichever planet the Destroyer is orbiting.
- Terrain detail uses top-down depth shots over played-area bounds; buildings/overhangs can still bake into the heightmap and fill in caves/underpasses (closer diver-zone passes and cleaner building exclusion are planned).
- Some cannon turrets do not rotate, some enemies slide, and particle/muzzle effects are not implemented yet.
- Recording adds a small CPU cost in heavy Difficulty 10 fights (`~0.30 ms/frame` median in `v0.1.2`, down ~4x from `v0.1.1` - see [docs/BENCHMARKS.md](docs/BENCHMARKS.md)).

See [KNOWN_ISSUES.md](KNOWN_ISSUES.md) for the full list of known bugs, missing features, and planned work.

## Acknowledgments / References

- [filediver](https://github.com/xypwn/filediver) (BSD 3-Clause License) was used as a Stingray resource/hash lookup reference during development. No `filediver` source files are shipped in this repository; if any small adapted snippets or derived hash references remain, they will be stripped on sight or credited cleanly under BSD 3-Clause.

## Contributing & Feedback

This is a solo project, so pull requests and external code contributions are not accepted. You are free to fork the repository and maintain or modify your own version under the GPL-3.0 license.

Bug reports, suggestions, and feedback in the **Issues** tab are welcome and read.

## License

GNU General Public License v3.0 (GPL-3.0). See [LICENSE](LICENSE).

Not affiliated with or endorsed by Arrowhead Game Studios or Sony Interactive Entertainment. Helldivers 2 is a trademark of Sony Interactive Entertainment LLC.
