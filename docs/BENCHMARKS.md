# Benchmarks (`v0.1.2-prealpha`)

Performance measurements collected on **Ryzen 7 7800X3D + RX 7900 GRE** (Windows, optimized settings, 165 FPS cap).

- **Engine baseline note:** Helldivers 2 Stingray runs plain Lua 5.1 (`jit=0/0/0` - LuaJIT, `bit`, and `ffi` are absent).
- **FPS cost definition:** `est_norec_fps = 1000 / max(0.1, avg_dt_ms - avg_mod_ms)`, `fps_cost = est_norec_fps - actual_fps`. Track `avg_mod_ms` and `peak_mod_ms` alongside `fps_cost`, since GPU-bound frames overlap part of `mod_ms` with GPU wait.

## 1. Version Comparison (Solo Difficulty 10 Bot Planet, ~3-Minute Live Drops)

Same-planet live **Difficulty 10 (Super Helldive)** Automaton stress recordings (`F12` start/stop, not low-difficulty D1) logging 1-second windows via `hooks\recorder_hook.lua` (`s0` initial capture frame excluded from steady medians):

| Version | Steady Window | Median FPS | Avg `mod_ms` (med) | Peak `mod_ms` (med / steady max) | FPS Cost (med) | `bone_ms/s` (med) | `sweep_ms/s` (med) | `io_ms/s` (med) | Lua Alloc (med) | Boned Units (med / max) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `v0.1.0-prealpha` (`Initial` / `fc41abd`) | `178s` | `106.9` | `0.808 ms/f` | `7.0 / 10.0 ms` | `10.14` | `n/a` | `n/a` | `n/a` | `13,077.6 KB/s` | `n/a` |
| `v0.1.1-prealpha` (`645ee6b`) | `178s` | `109.2` | `1.197 ms/f` | `4.0 / 7.0 ms` | `15.57` | `n/a` | `n/a` | `n/a` | `12,536.9 KB/s` | `n/a` |
| `v0.1.2-prealpha` (`f262c0c`) | `178s` | `111.1` | `0.301 ms/f` | `1.0 / 5.0 ms` | `3.76` | `19.0` | `3.0` | `0.0` | `940.6 KB/s` | `144 / 214` (`78+136`) |

Key takeaways: `v0.1.0` capped units/bones (giving lower avg `mod_ms` than uncapped `v0.1.1`), yet still hit `7.0 ms` median / `10.0 ms` steady-max frame spikes (`110 ms` initial capture hitch) and `13.1 MB/s` Lua GC churn every second. `v0.1.2-prealpha` stays 100% uncapped while cutting `avg_mod_ms` to `0.301 ms/f` (**4.0x** faster than `v0.1.1`, **2.7x** faster than capped `v0.1.0`), median frame spikes to `1.0 ms` (**7.0x** lower than `v0.1.0`, **4.0x** lower than `v0.1.1`), and Lua GC churn to `940.6 KB/s` (**13.9x** lower than `v0.1.0`). Larger 4-player D10 load stability was also verified (`19.4m` full mission, `397` peak boned units, `0` crashes on `dev` `3077336` at `0.63 ms/f` / `2.0 ms` peak prior to `#1-#4` + `Q16_LUT`).

## 2. Controlled Ship Synthetic Benchmark (150 Units, 120 Ticks)

Zero-spawn Ship benchmark (`Shift+F9` in `hooks\player_hook.lua`) cloning one live Ship Helldiver rig across `150` entries (`4` full divers + `73` locked active enemies + `73` canary-slept enemies, `5` warmup + `120` measured 15 Hz ticks = `8.0s` simulated match time):

| Stage (`dev` -> `v0.1.2-prealpha`) | Total 120t (`ms`) | `ms / tick` | `bone_ms/s` | `p1_ms/s` | `io_ms/s` | Alloc (`KB/s`) | Size (`B / tick`) | C-Bridge Efficiency |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Stingray C-bridge floor (`Unit.*` only) | `13.0` | `0.108` | - | - | - | - | - | `100%` |
| Initial `#1 + #3` (scratch tables + scheduler) | `169.0` | `1.408` | `16.63` | `2.75` | `1.50` | `1995.1` | `23,802.4` | - |
| `+ #1 + #3` tuned | `143.0` | `1.192` | `15.75` | `1.87` | `0.25` | `275.9` | `17,918.6` | - |
| `+ #2` (`uflags 3/4` active-bone delta packets) | `114.0` | `0.950` | `12.38` | `1.63` | `0.25` | `178.2` | `11,003.1` (`-38.6%`) | `12%` |
| `+ Q16_LUT / U16_LUT` (`v0.1.2-prealpha` final) | **`83.0`** | **`0.692`** | **`8.37`** | `1.88` | `0.12` | **`177.3`** | **`11,003.1`** | **`16%`** |

Key takeaway: `Q16_LUT` + `U16_LUT` + `uflags 3/4` + `Script.new_array` cut synthetic 150-unit tick time by **-50.9%** overall (`169.0 -> 83.0 ms`) and shrunk wire payload by **-53.8%** (`23.8 -> 11.0 KB/tick`).

## 3. Offline Pack Builder (`patch_1`, Bot Match `replay_20270102_011516.hd2r`)

| Build Configuration (`--quality 1`, `3x3 @ 1024`) | Terrain `DataGPU` | Boot `DataGPU` Total | `.stream` Size | Build Time (`lz4`) |
|---|---:|---:|---:|---:|
| Prior `RGBA8` (1 mip) | `36.00 MB` | ~`560 MB` | `763.10 MB` | - |
| `v0.1.2` default `BC1` (11 mips + `1/256` UV gutter) | **`6.00 MB`** (`-6x`) | `530.05 MB` | `763.10 MB` | `7.28s` |
| `v0.1.2` `BC1` + `--strip-mip0` (`402` textures trimmed) | `6.00 MB` | **`506.05 MB`** (`-24.0 MB`) | **`208.35 MB`** (`-72.7%`) | `7.90s` |

## 4. Metric Glossary & Engine Baseline

### What Each Metric Measures (and Why We Keep It Low)

- **`Avg mod_ms`:** Mean milliseconds per rendered frame spent inside the mod (`update` + `render`). Adds straight to CPU frame time (~`1 ms` costs ~`11 FPS` when CPU-bound at `110 FPS`).
- **`Peak mod_ms` (`med / steady max`):** Worst single-frame mod spike inside each 1-second window (excluding the initial `s0` terrain capture frame). Drives 1% low hitches and felt stutter (`7-10 ms` spikes in `v0.1.0` nearly double a 9 ms frame; `1.0 ms` in `v0.1.2` is below perceptible frame-time noise). Measured via Windows `os.clock()` (`1 ms` resolution).
- **`FPS Cost`:** Estimated FPS delta (`est_norec_fps - actual_fps`). Acts as an upper bound: when GPU-bound, part of `mod_ms` overlaps with GPU wait.
- **`bone_ms/s`:** Total milliseconds per second spent reading skeletal transforms and serializing `BIN2` bone records (main CPU hot path during combat).
- **`sweep_ms/s`:** Total milliseconds per second spent scanning `World.units()` for newly spawned units, attachments, and static props.
- **`io_ms/s`:** Total milliseconds per second spent writing buffered `.hd2r` packets to disk (`1 MB` `setvbuf` keeps median at `0.0 ms/s`).
- **`Lua Alloc`:** Positive `collectgarbage("count")` delta per second (`KB/s`). Because Helldivers 2 runs all gameplay scripts inside one shared Lua 5.1 VM, high allocation churn (`12-13 MB/s` in `v0.1.0`/`v0.1.1`) triggers frequent incremental GC pauses and frame hitches.
- **`Boned Units` (`med / max`):** Simultaneously tracked skeletal units (`active` + `canary-slept`). Capped in `v0.1.0`, completely uncapped in `v0.1.1+`.

### Stingray Engine Baseline (Theoretical Floor)

- **Runtime constraints:** Plain interpreted Lua 5.1 (`jit=0/0/0` - LuaJIT, `bit`, and `ffi` are absent from the engine).
- **Bare C-bridge floor (`150` units, `120` ticks):** Calling only `Unit.alive`, `Unit.world_pose`, and `Unit.local_position`/`local_rotation` with zero Lua math, table writes, or I/O takes **`13.0 ms`** total (**`0.108 ms/tick`**, **`1.62 ms/s`**). This is the theoretical lower bound for reading those joints out of Stingray.
- **Quantization micro-floor:** `Q16_LUT` lookup packing runs at **`1.75 ms/s`** (vs `2.75-3.00 ms/s` for per-bone Lua math quantization), nearly matching bare C-call speed.
- **Gap to floor:** `v0.1.2-prealpha` completes the same `150`-unit benchmark in **`83.0 ms`** (**`0.692 ms/tick`**, **`16%` C-bridge efficiency**, or ~`6.4x` the bare C-call floor). The remaining cost is plain Lua 5.1 bytecode loop dispatch, sleep/delta checks, and string concatenation.
