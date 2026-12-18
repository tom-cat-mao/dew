# Dew public fork — build & engine verification notes

Host: macOS 27.2.1 (26B131), arm64 (Apple silicon), Xcode 27.2 (27B52), 64 GB RAM, 206 GiB free at start.
Checkout: `/Users/tomcat/dew` at `46c51ef0f` (public repo, no `Private/`), 361 MB at start. No tracked files modified, no commits.
Scratch: `/tmp/dew-research/`. Timezone local = Asia/Shanghai (UTC+8); timestamps below are UTC unless marked.

STATUS: IN PROGRESS — stock Debug build running. Results filled in as they complete.

## 1. What the build does (from HACKING.md, Makefile, scripts/)

- `make` = `app` = `deps bootstrap build`.
  - `deps`: `command -v xcodegen || brew install xcodegen`; warns if `node` missing.
  - `bootstrap`: `scripts/bootstrap-cef.sh --arch arm64`.
  - `build`: `gen` (`xcodegen generate --quiet`) then
    `xcodebuild -project Dew.xcodeproj -scheme Dew -configuration Debug -derivedDataPath build/DerivedData -quiet build`,
    then `scripts/check-no-swiftui.sh <app>`.
- `make try` = build + `scripts/dev-app.sh --this-desktop` (isolated profile + mock backend).
- `make lint`: `python3 scripts/lint.py` (no build).
- `make test`: lint + gen + `xcodebuild ... test` (selective by `scripts/unit-tests-for-change.py`; `UNIT_ALL=1` full run; `check-release-e2e.py` config check first).
- `make CONFIG=Release build`, `make e2e`, `make perf` (`scripts/run-perf.sh`, ReleaseE2E), `make check-configs`, `make clean`.
- Engine choice: `Config/public-engine` is **empty** (no published patched engine). HACKING: "No engine is published yet: Config/public-engine is empty, so today the default is CEF's own build." So plain `make` and `DEW_ENGINE=stock make bootstrap` both get CEF's stock build. The app still runs, with Dew working around missing patches.
- `CEF_VERSION` in `scripts/bootstrap-cef.sh`: `158.0.7+g8900448+chromium-158.0.8127.108`; platform `macosarm64`; dist name `cef_binary_158.0.7+g8900448+chromium-158.0.8127.108_macosarm64`.
- bootstrap download uses single-connection `curl -fL --retry 3 -o "$archive.part"`; stock archive is **not** SHA-256-verified (only the pinned published engine is). It skips download if `ThirdParty/downloads/<name>.tar.bz2` already exists.
- bootstrap builds wrapper with `cmake -G Ninja -DPROJECT_ARCH=arm64 -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 .. && ninja libcef_dll_wrapper` into `<dist>/build/libcef_dll_wrapper/libcef_dll_wrapper.a`.
  - Gap: it runs `command -v cmake >/dev/null || brew install cmake ninja`; with cmake present and ninja absent it never installs ninja. Makefile `deps` also does not install cmake/ninja despite HACKING saying `make` does.
- `make build` checks `ThirdParty/cef/current/include/cef_app.h`; project.yml sets `CEF_ROOT = $(SRCROOT)/ThirdParty/cef/$(DEW_CEF_LINK_arm64)` (= `current`), `FRAMEWORK_SEARCH_PATHS = $(CEF_ROOT)/Release`, links `$(CEF_ROOT)/build/libcef_dll_wrapper/libcef_dll_wrapper.a`. Both Debug and Release link the **Release** CEF framework.
- `scripts/embed-cef.sh` (Xcode aggregate target) copies `$CEF_DIST/Release/Chromium Embedded Framework.framework` into `Dew.app/Contents/Frameworks/`, builds/copies the 5 local helper apps, `dew` CLI, harness, dock plugin, and re-signs everything (ad hoc by default, or `Config/signing.local`/`DEW_SIGN_IDENTITY`).

## 2. Environment findings (prereqs)

- Initially installed: Xcode 27.2, cmake 4.4.4 (`/run/current-system/sw/bin/cmake`, Nix), node v26.13.1, python3 = `/usr/bin/python3` **3.9.6**; Homebrew present but managed by Nix (warning); `ninja` and `xcodegen` **missing**.
- Installed during this run (environment only, no repo change):
  - `xcodegen` 2.49.1 via `brew install` (~2.5 min; bottle 2.9 MB from ghcr.io was slow, ~20 KB/s).
  - `ninja` 1.13.2 via `brew install` (~1 min).
- Python: `make lint` FAILS with default `python3` 3.9.6: `SyntaxError: f-string: unmatched '('` at `scripts/lint.py:1516` (PEP 701 nested same-quote f-string requires Python 3.12+). HACKING only says "Python 3".
  - Workaround without editing repo: `PATH=/tmp/dew-research/bin:$PATH make lint` where `/tmp/dew-research/bin/python3 -> /opt/homebrew/bin/python3.12` (3.12.16). Result: **exit 0**, `lint: ok: 1648 .swift files, 1131 pointer-action marks, 0 findings, 3 known`, **19.6 s**.
  - `/opt/homebrew/bin/python3.12` and `python3.14` exist on this machine; no plain `python3` from Homebrew.
- Network: general HTTPS is flaky/rate-limited-ish on single connections:
  - `cef-builds.spotifycdn.com`: single curl connection ~65–70 KB/s; new TLS connects intermittently fail with `SSL_ERROR_SYSCALL` after 5 s; GitHub API also timed out at 5 s; ghcr bottle slow.
  - Multi-connection **aria2c** to the same CDN got ~5–8 MiB/s (16 conns), 317 MB in ~35 s. This is the recommended workaround for the CEF archive (see §3).
  - SPM git clones from GitHub are slow (~0.2 MB/s); first build waits on package resolution (GRDB + SQLCipher + Sparkle + ConvexMobile + SQLiteLib submodule).

## 3. Build attempt 1 (`make`) — FAILED at CEF download

Command: `make` (background, `/usr/bin/time -p`), log `/tmp/dew-research/make.log`.
- START 2026-12-14T15:00:27Z (23:00:27 local).
- `deps`: Homebrew auto-update + install xcodegen; finished ~15:02:30Z.
- `bootstrap`: `Config/public-engine pins no arm64 engine yet`; `Downloading https://cef-builds.spotifycdn.com/cef_binary_158.0.7%2Bg8900448%2Bchromium-158.0.8127.108_macosarm64.tar.bz2`.
- `curl` reached only ~10 MB of 317,346,151 bytes at ~68 KB/s; after ~2 min:
  `curl: (18) Transferred a partial file` → bootstrap deleted `.part`, `couldn't download ... (HTTP 000)`, `make: *** [bootstrap] Error 1`.
- END 2026-12-14T15:04:36Z; exit 2; `real 248.76`. No repo artifacts left besides empty `ThirdParty/{cef,downloads}`.

Workaround: pre-downloaded the exact archive with aria2c:
```
cd ThirdParty/downloads
aria2c -x 16 -s 16 -k 1M --file-allocation=none \
  -o 'cef_binary_158.0.7+g8900448+chromium-158.0.8127.108_macosarm64.tar.bz2' \
  'https://cef-builds.spotifycdn.com/cef_binary_158.0.7%2Bg8900448%2Bchromium-158.0.8127.108_macosarm64.tar.bz2'
```
- Size 317,346,151 bytes; SHA-256 `fbece39bc7360b686d7aad21acdc9af706884e4f3c856483618b3c7485280c10`; `bzip2 -t` OK.
- bootstrap's `download_stock()` sees the file and skips curl. (It deletes the partial on failure; retry is safe.)
- Disk after extraction: `ThirdParty/cef` 1.1 GB (stock dist extracted); `ThirdParty` total 1.1 GB once archive moved? (archive 303 MB stays in `ThirdParty/downloads`). (filled in below)

## 4. Build attempt 2 (`make` after pre-download) — see timings below

START 2026-12-14T15:06:30Z. Log `/tmp/dew-research/make2.log`.
- bootstrap: "Config/public-engine pins no arm64 engine yet" → "Engine (arm64): CEF's stock build, without Dew's Chromium patches" → extracted archive → cmake configure + `ninja libcef_dll_wrapper` (216 objects) → `libcef_dll_wrapper.a` 4,371,672 bytes at 15:07Z. (wrapper+extract ~30 s)
- `xcodegen generate --quiet` OK.
- `xcodebuild ... Debug ... build`: started 15:07:22Z. **First ~11 min was SwiftPM resolution/downloads**: git checkouts (GRDB + its SQLiteLib submodule, ConvexMobile, Sparkle, SQLCipher) at ~0.2 MB/s, then binary artifacts downloaded inside xcodebuild: Sparkle zip 10.2 MB, SQLCipher.xcframework zip 50.9 MB, libconvexmobile-rs.xcframework zip 67.6 MB (total ~130 MB, ~3 min at 0.5-1 MB/s). Compile + link + embed/sign from ~15:18:30Z to 15:20:50Z (~2.5 min; 1.5 GB derived data → 3.5 GB). Warnings only (Swift sendable/deprecation warnings in test helpers), no errors.
- `scripts/check-no-swiftui.sh`: `checked 23 Mach-O files in Dew.app; 0 use SwiftUI`.
- **RESULT: exit 0. `real 844.28` (14m04s). START 15:06:30Z, END 15:21:01Z.**
- Artifacts:
  - `build/DerivedData/Build/Products/Debug/Dew.app` — 666 MB; `CFBundleIdentifier com.dewbrowser.macos.dev`, version 0.0.0, ad-hoc signed (`flags=0x2(adhoc)`), arm64; embeds 5 helper apps, CEF framework, DewCore/DewEngine/DewSync/DewUpdates/Sparkle/SQLCipher frameworks, DewDockTile, DewHarness.
  - `build/DerivedData` — 3.5 GB; `ThirdParty` — 2.0 GB reported by du (stock dist 1.1 GB + archive 303 MB + hybrid clone 839 MB; APFS clones share blocks).
  - `Dew.xcodeproj` generated (git-ignored); `Dew.app/Contents/MacOS/Dew.debug.dylib` 80.9 MB (Debug dylib).
- Incremental build costs: not measured (hybrid was prepared but not built; user chose to stay on stock for now).

## 4b. Launch verification (stock engine)

- Started: `scripts/dev-app.sh --name buildverify` (own profile `build/dev-app/buildverify/profile`, mock backend on 127.0.0.1:50636, app launched with `--no-activate --dev-space=1 --use-mock-keychain --user-data-dir=... --dew-api=...`; app stays in background/another desktop). Script printed "started dew/buildverify (pid 49454)" and exited 1 only because the wrapper's zsh process (with timeout) ended; app kept running. `scripts/dev-app.sh status` showed app pid; `pgrep` showed app + Helper/Renderer/GPU/Plugin/Network processes.
- Log file: `build/dev-app/buildverify/profile/Accounts/Chromium/dew-engine.log` (userDataDirectory is `<profile>/Accounts/Chromium`; engine log next to `chromium.log`).
- Startup log evidence (stock):
  - `Chromium patches in the CEF framework: none (stock CEF: a second Chrome-created tab can crash)`
  - `engine: patch exports none`
  - `page discard: no patch 0009 exports; hidden pages are freed by closing their browser (they reopen at their URL)`
  - `engine: no dew_main_frame_full_rate_v1 (patch 0027): high refresh rate as chosen at launch`
  - `extension priority broad` (not `DewExtensionLease`)
  - `engine: FedCM off (no patch 0055 ...)`, `download warnings: no patch 0007 exports`, no patch 0019/0064/0029/0067/0017/0018/0053/0032/0075/0014/0086/0035, `extensions: install ... NOT installed (error:this engine can't install extensions itself (no patch 0035))`
  - `native form signal in the renderer: no export: ... dlsym(..., dew_native_form_signal_v1): symbol not found`
  - `CefInitialize ok in 112.2 ms (sandbox=1 pipe=0)`; `browser 1 created as cef 1 in 48.1 ms`, reparented; extensions pass.
- Functional page check: bundled CLI `build/DerivedData/Build/Products/Debug/dew --profile build/dev-app/buildverify open 'http://127.0.0.1:50636/' --wait` → `opened af2e779b ...`; `dew text --max-chars 400` returned the fixture index page text; `dew screenshot /tmp/dew-research/stock-page.png --page` rendered the page correctly (1756x2112 px JPEG; fixture links visible). `dew status` showed `windows 1`, `account signed in`, `engine no long pump turns`. Stopped with `scripts/dev-app.sh stop --name buildverify`; profile and logs kept. No user profile/installed app touched (bundle id `.dev`, mock backend only).
- Note: startup log records `main freeze #1: main thread held 0.34 s` (AppKit startup) and `occlusion checker hook: not installed (WebContentsOcclusionCheckerMac changed)`.

## 5. Engine: stock vs patched

Stock CEF dist fetched:
- Path `ThirdParty/cef/cef_binary_158.0.7+g8900448+chromium-158.0.8127.108_macosarm64`, linked as `ThirdParty/cef/current`.
- Engine binary `Release/Chromium Embedded Framework.framework/Chromium Embedded Framework`, Mach-O arm64, 245,793,424 bytes; framework 346 MB (flat dist layout: binary + `Libraries/` + `Resources/`, no `Versions/`).
- Version string `158.0.7+g8900448+chromium-158.0.8127.108`; Info.plist `CFBundleShortVersionString 158.0.7.0`, `SCMRevision 5ff9b21a...refs/branch-heads/8127@2964`. **No `DewChromiumPatches`, no `DewEngineBuild`, no `DewSourceInputsSHA256`.**
- Exported `dew_*` symbols: **0** (`nm -gU | grep -c dew_`).
- At startup `DewEngineCore.mm:785` logs `engine: patch exports none` (it checks `dew_page_discard_supported`; needs DWARF/exported symbol). With stock, all `EngineExport`/`PatchExport` lookups return null, so gated features are off / fallback used.

Features gated on engine patches/exports (from source, docs/low-ram-engine.md, docs/engine-cef-patches/):
- **0001 single-tab browser windows** (crash fix): HACKING says without 0001, a second tab Chrome itself creates in a window (e.g. extension `chrome.tabs.create`) can crash. Patch is in the window/tab model.
- **0009 page discard in place**: `dew_page_discard_supported`, `dew_page_discard`, `dew_page_was_discarded`, `dew_page_load_if_necessary`; logged by `engine: patch exports ...`. Off in stock.
- **0016 extension priority lease**: `dew_extension_lease_v1`, `dew_extension_lease_state_v1`; `DewExtensionLease` feature only used when export exists.
- **0022 external message pump returns when idle**: `dew_set_pump_schedule_us_v1` (idle wakeups/CPU).
- **0026/0040/0051 form signal** v2/v3/v4; **0027 main-frame 60 Hz** (`dew_main_frame_full_rate_v1`); **0036/0041** hidden GPU evict + `dew_reclaim_browser_memory_v1` (memory reclaim after tab-close bursts; `dew_hidden_gpu_evict_v1`), **0083 subframe PA cache** (`dew_subframe_pa_cache_v1`; stock Chromium has `LowerPAMemoryLimitForNonMainRenderers` but unreliable without 0083), **0073 autoplay site policy** (`dew_autoplay_site_policy_v1`, `dew_block_hidden_autoplay_v1`), **0033** allow-once, **0086** native extension manager, etc.
- Stock-engine still works: low-RAM BFCache + spare-renderer reclaim work on the existing engine (they only set Chromium features in `DewEngineCore.mm`), as do non-patch features. The `docs/low-ram-engine.md` table says BFCache spare-renderer work on existing engine; 0083 subframe cache needs patch for reliable behavior; others turn off/work around.

## 6. Hybrid idea: official `/Applications/Dew.app` 0.0.277 engine

Installed app (read-only inspection only): `/Applications/Dew.app` 0.0.277 (324), bundle id `com.dewbrowser.macos`.
- `Contents/Frameworks/Chromium Embedded Framework.framework`: `CFBundleShortVersionString 158.0.7.0`, binary version string `158.0.7+g8900448+chromium-158.0.8127.108`, SCMRevision `5ff9b21a...refs/branch-heads/8127@2964`, **same CEF commit and Chromium revision as the public repo's CEF_VERSION**. `DewEngineBuild = official`, `DewSourceInputsSHA256 = 7b14d2...`, `DewSourceStateSHA256 = c05f8...`, PGO profile entry.
- `DewChromiumPatches`: **75 entries**, matching exactly the 75 public patch files in `docs/engine-cef-patches/` (0001, 0002, 0004, 0006–0014, 0016–0022, 0024–0034, 0035–0087, 0094; plus 0036×2, 0038×2 — exact duplicates match the two patch files each). Includes 0001, 0009, 0016, 0022, 0041, 0083, etc. Not 0089 (git log says "pending Chromium patch 0089"; public repo only references 0089 in an E2E test's `requireChromiumPatch`).
- Exports: **143 `dew_*`** symbols, including `dew_page_discard_supported`, `dew_page_discard`, `dew_reclaim_browser_memory_v1`, `dew_hidden_gpu_evict_v1`, `dew_extension_lease_v1`, `dew_autoplay_site_policy_v1`, `dew_set_pump_schedule_us_v1`, `dew_subframe_pa_cache_v1`, etc.
- Compared against public source: all **106** distinct `EngineExport`/`PatchExport` names referenced in `Sources/` exist in the official framework (and all 40 `dew_*_vN` tokens in Sources/Tests). Only `dew_patch_exports_test_v1` is absent, and that is defined locally by `Tests/DewEngineTests/PatchExportsTests.mm` (not an engine requirement).
- Official framework layout is versioned (`Versions/A/{binary,Libraries,Resources}` + symlinks) and signed Developer ID Team `KCPV2SWSWP`, hardened runtime, arm64 thin; Resources include two extra x86_64 snapshot/pak files vs stock arm64 dist. Stock dist framework is flat, so hybrid must flatten (copy `Versions/A/*` into `Release/Chromium Embedded Framework.framework/`).
- Hybrid build plan (prepared, not built/launched; user chose to stay on stock for now): clone stock dist to `ThirdParty/cef/hybrid/cef_binary_..._hybrid`, replace its `Release/Chromium Embedded Framework.framework` with a flattened copy of the official framework (never touching `/Applications/Dew.app`), keep stock `include/` and stock-built `libcef_dll_wrapper.a` (same CEF commit g8900448, same headers), run `scripts/bootstrap-cef.sh --dist <hybrid> --arch arm64` then `make build`. `embed-cef.sh` re-signs the copied framework ad hoc and builds helpers locally; no Developer ID needed for local dev. `DewSourceInputsSHA256`/patch list in plist prove provenance; no ABI change expected because patches add Chromium behavior + exported C functions, not CEF API changes (to be verified by linking + launching + running engine checks). Prepared at `ThirdParty/cef/hybrid/cef_binary_..._hybrid`; script `/tmp/dew-research/make-hybrid.sh`.
- Caveats: personal/dev use only — the official engine binary is not published under `Config/public-engine` yet; redistribution/private-repo licensing should be checked before shipping. Codecs (H.264/AAC) are in the official engine (release build). `make build` with hybrid switches `ThirdParty/cef/current` symlink; revert with `scripts/bootstrap-cef.sh` (stock) or `make bootstrap` later. (filled in below)

## 7. Patched engine from source (`scripts/build-codec-cef.sh`)

From header + code inspection (not run):
- Needs ~**100 GB disk** and **several hours** first build; Xcode + Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`); downloads Chromium + depot_tools + CEF source via `automate-git.py` (checked out from `chromiumembedded/cef` branch 8127 at commit g8900448), applies public patches from `docs/engine-cef-patches/`, builds `cefsimple`, builds official-codec/PGO arm64 (and x64 where set) engine, packages `<dist>_codecs_patched` and repo-pins via `bootstrap-cef.sh`.
- Local preconditions: no `depot_tools`, no `automate-git.py`, no Chromium tree present; `cmake`/`ninja`/Xcode present; 206 GiB free > 100 GB. Disk is feasible, time is not (hours + very slow/flaky GitHub/gclient network here; automate-git `--download-dir` uses gclient/git, not aria2). Also public repo has all patch files and scripts, so patched engine *is* buildable in principle from public inputs; but it's a heavy multi-hour job, and the engine's `DewSourceInputsSHA256` provenance requires the full official codec/PGO path for an exact match. (details expanded below)

## 8. Timings summary

| Step | Time | Notes |
|---|---|---|
| `make lint` (py3.12 shim) | 19.6 s | 0 findings |
| `make` attempt 1 | 4m09s → FAIL | CEF curl partial download at 10/317 MB |
| aria2c CEF download (manual) | ~35 s | 317 MB, 16 conns, ~5-8 MiB/s |
| bootstrap extraction + wrapper (216 objs) | ~30 s | in attempt 2 |
| SPM resolve + artifact downloads | ~11 min | first time only; network-bound (clones + 130 MB artifacts) |
| xcodebuild compile + embed + sign | ~2.5 min | Debug, arm64, clean |
| **`make` attempt 2 total** | **14m04s** | exit 0 |
| Launch + page open + text + screenshot | ~10 s | dev-app isolated instance |
| `make test` (full unit run; Python 3.12 shim) | **478.5 s, exit 0** | lint 19.6 s; `check-configs` passed; `xcodebuild test` 451.2 s; log `/tmp/dew-research/make-test.log` |
| hybrid `make build` (incremental) | not run | prepared; deferred per user choice (stock for now) |
| patched engine from source | not run | ~100 GB + several hours per HACKING/script |

## 9. Post-build notes (later in the session)

- `make test` first failed at `make lint` because two new untracked research notes named literal private paths (rule 20); those lines were reworded, lint passed again (0 findings, 1648 Swift files), and the full `make test` then passed (exit 0, 478.5 s).
- `docs/plans/` (the planning doc + research notes) is the only untracked addition; no tracked file is modified. `make build`/`make test` left git-ignored artifacts in `build/` and `ThirdParty/`.
- E2E (`scripts/run-e2e.sh`) was not run in this round.
- Two real-model turns (pi + dsh) were run separately; see `docs/plans/research/real-turns.md`.

