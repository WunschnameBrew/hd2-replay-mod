



# HD2ReplayMod

In-engine 3D match replay mod for Helldivers 2.
Record Helldivers 2 missions and play them back in 3D inside the game with a free-cam and player follow camera.

## Status

**Pre-Alpha** (`v0.1.0-prealpha`) - rough first public dump before New Year's (CET / Berlin time). Core recording, GPU depth terrain capture, asset packing, and in-engine playback work, with rough edges left to polish.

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
   loader\deploy_loader.bat
   ```
   (Auto-detects `Helldivers 2\data` from Steam, or pass the `data` path as argument 1.)
2. Drop into a mission and press **`F12`** to start/stop recording (look for the blinking red `REC` indicator in the top-left corner).
3. Close the game (or exit before rebooting) and build the replay pack (`patch_1`):
   ```cmd
   replay\build_replay.bat
   ```
4. Launch the game **onto the Super Destroyer** (recommended for playback), turn **off the in-game HUD** in Helldivers 2 settings for a clean view, and press **`F7`** to watch:
   - `F8` Pause | `F9` Clean Space Theater free-cam (`WASD` + `Space`/`C`/`Shift` + `RMB`)
   - `1`-`4` Follow player (`W`/`S` zoom, `RMB` orbit) | `5` Exit follow
   - `Left`/`Right` Scrub -/+3s | `Up`/`Down` Speed (`0.25x`..`2.00x`)
5. Uninstall all mod patch files cleanly from `Helldivers 2\data`:
   ```cmd
   loader\uninstall.bat
   ```

See [docs/GUIDE.md](docs/GUIDE.md) for the full setup & troubleshooting guide and [docs/HOTKEYS.txt](docs/HOTKEYS.txt) for all controls.

## Layout

- `loader/` - Runtime Lua 5.1 hot-reload hook (`patch_0` builder, Steam auto-deploy, and uninstaller)
- `replay/` - In-mission recorder (`recorder.lua`), GPU terrain capture (`terrain_capture.lua`), offline `patch_1` pack builder (`build_ingame_replay_pack.py`), and Ship Theater player (`player.lua`)
- `docs/` - Setup guide (`GUIDE.md`), hotkeys (`HOTKEYS.txt`), and Stingray Lua API ledger (`API_LEDGER.md`)

## Known Pre-Alpha Limits

- **Tested on open-terrain Automaton (Bot) planets only.** Terminids, Illuminate, urban/city biomes, and cave/underground maps are untested and not guaranteed to work yet.
- Super Destroyer replay lighting depends on whichever planet the Destroyer is currently orbiting.
- Terrain detail uses top-down depth shots over a fixed 680m radius; buildings/overhangs can bake into the heightmap and fill in caves/underpasses (closer diver-zone passes, cleaner building exclusion, and dynamic map bounds are planned).
- Some cannon turrets do not rotate, some enemies slide, and particle/muzzle effects are not implemented yet.
- Recording telemetry adds FPS overhead in heavy difficulty-10 fights.

## Acknowledgments / References

- [filediver](https://github.com/xypwn/filediver) (BSD 3-Clause License) was used as a Stingray resource/hash lookup reference during development. No `filediver` source files are shipped in this repository; if any small adapted snippets or derived hash references remain, they will be stripped on sight or credited cleanly under BSD 3-Clause.

## Contributing & Feedback

This is a solo project, so pull requests and external code contributions are not accepted. You are free to fork the repository and maintain or modify your own version under the GPL-3.0 license.

Bug reports, suggestions, and feedback in the **Issues** tab are welcome and read.

## License

GNU General Public License v3.0 (GPL-3.0). See [LICENSE](LICENSE).

Not affiliated with or endorsed by Arrowhead Game Studios or Sony Interactive Entertainment. Helldivers 2 is a trademark of Sony Interactive Entertainment LLC.
