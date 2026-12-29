# WebGPU-DOOM Native (Porffor AOT + Chromeless Gecko, Zero-JS)

Standalone native macOS ARM64 application build for [`greggman/WebGPU-DOOM`](https://github.com/greggman/WebGPU-DOOM) — compiling its **unchanged TypeScript WebGPU codebase** (`WebGPU-DOOM/src/main-postprocess.ts`, mounted cleanly as a git submodule with **zero edits inside `WebGPU-DOOM/`**) ahead-of-time via [**Porffor**](https://github.com/CanadaHonk/porffor) into native C/ARM64 and statically linking it directly into a **chromeless, coverage-pruned Gecko** shell running on **Metal WebGPU** with **zero JavaScript engine execution** (`js_eval_count = 0`).

- **Zero edits to `WebGPU-DOOM/`**: `greggman/WebGPU-DOOM` lives as a clean git submodule at [`WebGPU-DOOM/`](WebGPU-DOOM); all native entry wrappers, C ABI bridges, Porffor global shims, Gecko patches, LLVM clipping passes, and build scripts live outside it.
- **Zero JS execution on `about:webgpu-doom`**: SpiderMonkey JIT backends are compiled out (`--disable-jit` / `JS_CODEGEN_NONE=1`), `Document::IsScriptEnabled()` returns `false`, CSP sets `script-src 'none'`, two canary `<script>` traps stay untouched (`JS_CANARY_UNTOUCHED`), and `ScriptLoader::EvaluateScriptElement()` enforces `js_eval_count = 0` via `MOZ_RELEASE_ASSERT`.
- **WebGPU-only native archive**: `native/doom/entry.ts` targets `WebGPU-DOOM/src/main-postprocess.ts` with `import.meta.LITE = false` and an esbuild metafile assertion guaranteeing **0 WebGL2 files** enter `libwebgpu_doom_porf.a`.
- **Chromeless standalone desktop window**: Firefox's browser chrome (`browser.xhtml`, tab strip, URL bar, `BrowserGlue`, `SessionStore`, `Places`, `AddonManager`, `DevToolsStartup`) is replaced with a locked-down full-bleed `chrome://webgpu-doom/content/shell.xhtml` game window.
- **7.8× smaller via 3-layer coverage-guided pruning**: Shrinks from a **425 MiB** baseline Gecko bundle down to a **54 MiB (`54.30 MiB` real bytes, 66 files, 0 symlinks; `26.16 MiB` `.dmg.zip` download)** self-contained, portable, ad-hoc codesigned `WebGPU-DOOM.app` — including the embedded **4.00 MiB `doom1.wad`**, native Porffor AOT DOOM, all 32 live Metal WGSL post-process shaders, Per-Object Filters, Water PBR, BYO-WAD loader, Controls popover, Touch/Mobile config sheet, Automap, and native Web Audio (SFX + OPL2 music).

---

## Download & Install (macOS Apple Silicon)

Pre-built standalone binaries are published on the [**Releases**](https://github.com/trusktr/WebGPU-DOOM-native/releases) page:

1. Download **`WebGPU-DOOM-v0.1.3-macos-arm64.dmg.zip`** (`~31.6 MiB`, macOS 11+ on Apple Silicon M1/M2/M3/M4) from the [latest release](https://github.com/trusktr/WebGPU-DOOM-native/releases/latest) (optional: verify against `SHA256SUMS.txt` with `shasum -a 256 -c SHA256SUMS.txt`).
2. Unzip the archive and open **`WebGPU-DOOM-v0.1.3-macos-arm64.dmg`**, then drag **`WebGPU-DOOM.app`** into **`Applications`**.
3. **First-launch Gatekeeper note (ad-hoc signed build)**: Because this release is ad-hoc signed rather than Apple Developer notarized, macOS Gatekeeper may block the first launch from Finder. Clear the download quarantine attribute after copying to `/Applications`:
   ```sh
   xattr -dr com.apple.quarantine /Applications/WebGPU-DOOM.app
   ```
   Alternatively, open **System Settings → Privacy & Security** after attempting to launch and click **Open Anyway**.
4. Launch **`WebGPU-DOOM.app`** from Applications or Spotlight! User settings and localStorage are stored in isolated `~/Library/Application Support/WebGPU-DOOM` and `~/Library/Caches/WebGPU-DOOM` directories (never touching any existing Firefox profile). Session logs (including any diagnostic `[CLIP-TRAP]` lines) are written automatically to `~/Library/Logs/WebGPU-DOOM/webgpu-doom.log`, with the prior session preserved at `~/Library/Logs/WebGPU-DOOM/webgpu-doom.prev.log`.

---

## Architecture

```text
  WebGPU-DOOM/ (clean git submodule @ greggman/WebGPU-DOOM:main, 0 edits)
        │
        │  native/doom/entry.ts -> WebGPU-DOOM/src/main-postprocess.ts
        │  esbuild --bundle --define:import.meta.LITE=false
        │          --inject:native/runtime/gecko-globals.ts (+ 0 WebGL2 check)
        ▼
  native/build/doom/.bundle.mjs (1.45 MB, 127 inputs, 0 WebGL2 files)
        │
        │  Porffor alpha-28 (direct JS/TS -> IR -> split C units)
        ▼
  Clang 23 (-O2 -DPORF_EMBED=1 -Dmain=porf_embed_main)
        │
        ▼
  libwebgpu_doom_porf.a (7.11 MB ARM64 static archive)
        │
        │  Statically linked into Gecko XUL (dom/webgpu_doom/)
        │  + 3-Layer Coverage-Guided Pruning (mozconfig -Oz + Cross-ThinLTO
        │    + LLVM 23 ClipUnusedFunctionsPass + minimal DEFLATE-9 omni.ja)
        ▼
  WebGPU-DOOM.app (54 MiB / 54.30 MiB real bytes, 66 files, 0 symlinks)
    ├── Chromeless shell.xhtml (locked to about:webgpu-doom, 0 browser chrome)
    ├── HTML5 parser + Stylo CSS on staged WebGPU-DOOM/index.html + style.css
    ├── Entry invoked at ScriptLoader::DeferCheckpointReached() (js_eval_count = 0)
    └── Direct C++ Gecko Bridge (dom/webgpu_doom/GeckoBridge.cpp):
          ├── DOM / CSS / Forms / PointerLock  -> mozilla::dom::*
          ├── Metal WebGPU (MRT + 32 WGSL FX)  -> mozilla::webgpu::*
          ├── Offline WAD fetch                -> chrome://global/content/webgpu-doom/doom1.wad
          └── SFX + AOT OPL2 Music             -> mozilla::dom::AudioContext::CreateNative
```

---

## Size Comparison (Apple Silicon macOS ARM64)

| Build Variant | `du -shL` (Disk) | Exact Real Bytes | Files (Symlinks) | `XUL` Size | `Contents/Resources` | Reduction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| **Baseline** (`obj-webgpu-doom/dist/Nightly.app`) | **425 MiB** | `404.22 MiB` | 8,479 (8,125) | `215.62 MiB` | `149.60 MiB` (`169M` disk) | — |
| **Layer 1 + 3** (`-Oz` + cross-ThinLTO, unclipped) | `117 MiB` | `116.61 MiB` | 65 (0) | `98.95 MiB` | `10.02 MiB` | `-72.5%` |
| **Stage 2** (Browser chrome + LLVM clipping) | `62 MiB` | `61.61 MiB` | 65 (0) | `48.84 MiB` | `10.02 MiB` | `-85.4%` |
| **Final Chromeless `WebGPU-DOOM.app`** (L1 + L2 + L3) | **54 MiB** | **`54.30 MiB`** (`56,937,806 B`) | **66 (0)** | **`46.66 MiB`** | **`4.46 MiB`** (`omni.ja` `2.97 MiB` incl. 4 MiB `doom1.wad`) | **`-87.3%` (7.8×)** |
| **Distributable `.dmg` / `.dmg.zip`** | **26.66 MiB** `.dmg` | **`26.16 MiB`** `.dmg.zip` (`27,425,731 B`) | UDZO zlib-9 | — | Drag-to-Applications `.dmg` | **`-93.8%`** vs baseline |

---

## Quick Start

### 1. Clone with Submodule

```sh
git clone --recursive git@github.com:trusktr/WebGPU-DOOM-native.git
cd WebGPU-DOOM-native
npm install
```

*(If you already cloned without `--recursive`, run `git submodule update --init --recursive`.)*

### 2. External Toolchains (Outside This Repo)

By default the build scripts look for the upstream Porffor and Gecko checkouts alongside this repo (overrideable via `PORFFOR_DIR` and `GECKO_DIR`):

- **Porffor**: `~/src/CanadaHonk+porffor` (`alpha-28`, commit `728a70c3`)
- **Gecko / Firefox**: `~/src/mozilla-firefox+firefox` (commit `502de44288`, bootstrapped with `./mach bootstrap`: Clang 23.1.8, `lld`, `sccache`, Rust 1.100+, macOS SDK `>= 27.2`)

`./native/build-gecko.sh` automatically applies [`native/porffor-patches/0001-embed-dylib-mode.patch`](native/porffor-patches/0001-embed-dylib-mode.patch) and [`native/gecko-patches/0001..0004`](native/gecko-patches/) on first run.

### 3. Build, Prune, Verify & Launch

```sh
# 1. Build baseline native Gecko app (obj-webgpu-doom/dist/Nightly.app)
npm run build:native
npm run verify:native

# 2. Collect cross-language LLVM IR PGO coverage & runtime file/dylib traces
npm run build:native:cov
npm run native:coverage

# 3. Build the final 52 MiB chromeless, coverage-pruned WebGPU-DOOM.app
npm run build:native:pruned

# 4. Launch WebGPU-DOOM.app directly (or double-click in Finder)
npm run start:native:pruned
open ~/src/mozilla-firefox+firefox/obj-webgpu-doom-pruned/dist/WebGPU-DOOM.app

# 5. Verify the pruned release bundle end-to-end (30/30 interactive checks + 4-session E1M1-E1M9 suite)
npm run verify:native:pruned
npm run test:native:coverage:pruned

# 6. Package a verified distributable macOS .dmg, .dmg.zip, and SHA256SUMS.txt into dist/release/
npm run package:macos
```

For fast ~60s ThinLTO relinks after updating `native/coverage/safety_allowlist.txt` or `audit_executed_symbols.txt`:

```sh
./native/scripts/build-gecko-pruned.sh --mode diag --relink-only   # fatal diagnostic verification (0 traps)
./native/scripts/build-gecko-pruned.sh --mode trap --relink-only   # final stripped release bundle
```

---

## Repository Layout

| Path | Description |
| --- | --- |
| `WebGPU-DOOM/` | Git submodule pointing to [`greggman/WebGPU-DOOM`](https://github.com/greggman/WebGPU-DOOM) (zero local modifications) |
| `native/doom/entry.ts` | Native WebGPU-only bootstrapper importing `WebGPU-DOOM/src/main-postprocess.ts` |
| `native/runtime/gecko-globals.ts` | Zero-JS browser global shims injected via `esbuild --inject` (DOM, WebGPU, Events, Fetch, Storage, Web Audio, AOT OPL2 `MusicPlayer`) |
| `native/bridge/gecko_bridge.h` | Pure C ABI between Porffor AOT C and Gecko C++ (`dom/webgpu_doom/`) |
| `native/gecko-patches/` | Reproducible Gecko patches: `about:webgpu-doom` zero-JS mode (`0001`), native C++ WebGPU/Audio/PointerLock entrypoints (`0002`), `dom/webgpu_doom` bridge (`0003`), chromeless `shell.xhtml` (`0004`) |
| `native/porffor-patches/` | Dylib-embedding patch for linking Porffor archives into macOS `XUL` |
| `native/llvm-clip-pass/` | LLVM 23 ThinLTO coverage-guided zero-coverage function clipping pass (`ClipUnusedFunctions.cpp`) |
| `native/coverage/` | Committed coverage manifest, runtime resource/dylib lists, audit keep-list, and clipping safety allowlist |
| `native/scripts/` | Porffor compiler driver, HTML stager, coverage collector/analyzer, pruned builder, minimal `.app` packager, and interactive/coverage verification suites |
| `docs/native-porffor-gecko.md` | Full Porffor + Gecko zero-JS architecture & build guide |
| `docs/gecko-coverage-pruning.md` | Full 3-layer coverage-guided Gecko pruning & chromeless shell engineering report |
| `docs/native-porffor-gecko-plan.md` | Stage 1 architecture audit & Porffor C ABI memory-layout deep dive |

---

## License

GPL-2.0-only (matching upstream `greggman/WebGPU-DOOM` and id Software's DOOM engine).
