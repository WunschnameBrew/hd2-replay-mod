# builder/ Modules

Offline Python modules invoked by `..\build_replay.bat` (or directly via `python builder\build_ingame_replay_pack.py`).

| File | Owns |
|---|---|
| `build_ingame_replay_pack.py` | CLI `main()`, animation closures, HKIK zero-StateMachine clones, Theater omni light unit (`build_theater_light_override`), `patch_1` triad writer + `OOB=0` audit, `--audit-gpu`, `--inspect-material` |
| `terrain_builder.py` | GPU depth/albedo DDS loaders, bare heightmap reconstruction, slope inset, Cartesian normal packing, DX10 `TEX_TERRAIN` headers, 3x3 terrain tile builder |
| `replay_index.py` | `.hd2i` seek index builder, `SPAWN|`/`ATTACH|`/`STATIC|` hash parser, `compute_played_bounds` |
| `build_replay_pack.py` | Stingray archive reader, dependency closure resolver, LZ4 fallback, package manifest helpers |
| `unit_filters.py` | Editor gizmo/volume unit hash filters skipped from `patch_1` |
