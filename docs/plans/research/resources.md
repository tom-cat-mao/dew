# Dew resource-usage audit (memory / CPU / battery / startup / disk / agent runtime)

Read-only audit for the Dew fork at `/Users/tomcat/dew` (HEAD `46c51ef0f`), 2026-12-14.
Host: Apple M5 Pro, 64 GiB RAM, macOS 27.2.1 (26B131), Xcode 27, 18 cores, 206 GB free disk, on AC (battery 80%).
Installed app: `/Applications/Dew.app` v0.0.277 (build 324, commit `51853aeb6d88`), 460 MB; helpers: Helper, GPU, Renderer, Plugin, Alerts (+ PasswordsExport.app, Sparkle Updater).
**Nothing was modified in the repo or user config; no Dew process was started or killed.** Only read-only inspection of repo, installed bundle, `~/Library/Application Support/Dew` (sizes + flight log), `~/Library/Caches`, and process list.
Labels: **High / Medium / Low** confidence. "Engine wrapper" = code in this repo (`Sources/DewEngine`) compiled into `DewEngine.framework`, which sets Chromium features/switches; works on a **stock CEF 158** build. "CEF patch" = needs a source-built patched engine.

---

## 0. TL;DR

1. **The 8 GiB memory policy is inert on this 64 GiB Mac.** `AppendChromiumMemoryFeatures` returns early unless `physicalMemoryBytes <= 8 GiB` (`Sources/DewEngine/Internal/DewFeatureSwitches.h:1469-1522`, `kLowMemoryBytes` at 1501-1502). On 64 GiB only ANGLE trim applies; BFCache stays at Chromium defaults (6 entries / 600 s per WebContents), spare-renderer reclaim and hidden moderate-pressure BFCache eviction do not apply, and the app budget is RAM/3 = **21.3 GiB** (`MemoryPressure.swift:180-185`) so the app's own pressure pass effectively never fires. "Unload after" default is **12 h** (>8 GiB) vs 1 h (≤8 GiB) (`PageUnloadDelay.swift:16-34`).
2. **The measured baseline (user's own profile flight recorder, 2026-12-07, 123 samples over ~1 h 47 m, earlier official build):** idle with 5 pages / 2 loaded = **~1,065 MB sum of per-process physical footprints**, of which **GPU 409 MB**, browser-group 204 MB (3 procs), renderers 357 MB (4 procs), extension 78 MB (1 proc), utility 17 MB (2 procs); CPU ~0.2 %, **~9 wakeups/s**. Active/load: total up to **1,896 MB**, browser up to 466 MB, renderers up to 650 MB (6 procs), GPU up to **1,082 MB**; GPU process ran **35–38 % CPU for ~4 minutes** (9 consecutive 30 s samples) while 4 pages were loaded. Idle wakeup rate and the 400 MB idle GPU process are the most actionable CPU/battery and memory findings.
3. **A build from this public fork is not the same engine as the installed app.** `Config/public-engine` pins nothing, so `make bootstrap` takes **stock CEF 158.0.7** (no Dew Chromium patches, no H.264/AAC). Patches 0009 (discard in place), 0016 (extension lease), 0022/0044/0047 (idle pump), 0027, 0036 (hidden GPU eviction), 0039, 0041 (compositor parking), 0042 (hidden autoplay block), 0083 (subframe PA cache) require `scripts/build-codec-cef.sh` (**~100 GB disk, several hours**, `scripts/build-codec-cef.sh:1-6`; 206 GB free here). `docs/low-ram-engine.md:36-58` says the BFCache and spare-renderer work runs on the existing engine (upstream features), and 0083 needs a new engine. Decide stock-vs-patched before baselining.
4. **Agent runtimes are the large avoidable footprint.** At audit time `pi` (Node, from Homebrew `pi-coding-agent` 1.10.0, 166 MB install) ran 6 processes at **118–215 MB RSS each**, and DSH web ran 2 Node processes at **212 MB + 373 MB** (12 MB package; Node binary 147 MB); plus MCP child 41 MB. Sum ≈ **1.5–1.6 GB** (some belong to this planning session). In-app embedding must be **one lazy, idle-exiting runtime**, not one process per session.
5. **Priorities:** (a) extend/tier the engine memory policy past 8 GiB (BFCache + hidden eviction) and cap the app budget; (b) same-site renderer sharing A/B; (c) idle wakeup hunt (extension SWs, 30 s census, stock-engine pump); (d) lazy agent runtime; (e) startup/Lazy-Search prewarm and component-cache trimming. Detailed table in §7.

---

## 1. What already exists (so we don't re-litigate it)

### Engine (`Sources/DewEngine`)
| Area | What is on | Where |
|---|---|---|
| ANGLE memory trim | `ANGLEPurgeableBufferPool`, `ANGLETrimMemoryOnIdle` (all Macs) | `DewFeatureSwitches.h:1496-1499`; `DewEngineCore.mm:1056-1063` |
| BFCache tuning (≤8 GiB only) | `BackForwardCacheSize:cache_size/2`, `BackForwardCacheTimeToLiveControl:time_to_live_seconds/120`, `BFCachePerformanceManagerPolicy:foreground…/1/background…/1`; opt-in hidden=0 via `DEW_ENGINE_LOW_RAM_BFCACHE_EVICT_HIDDEN` | `DewFeatureSwitches.h:1508-1516`; docs `docs/low-ram-engine.md` |
| Spare renderer reclaim (≤8 GiB only) | `KillSpareRenderOnMemoryPressure` | `DewFeatureSwitches.h:1517-1519` |
| Subframe PA cache (≤8 GiB, needs patch 0083 export) | `LowerPAMemoryLimitForNonMainRenderers` | `DewFeatureSwitches.h:1505-1507`; patch `0083-bound-subframe-renderer-thread-cache.patch` |
| Chromium 158 perf bundle | 45+ upstream features: V8 `sqrt_allocation_limits`/`code_cache_source_hash_sha256`, HTTP zstd, Graphite/GPU caches, early init, `PreferWarmRendererProcess`, `AvoidEntryCreationForNoStore`, `BoostClosingTabs`, `OffscreenCanvasPropagateVisibility`, `WebGLDiscardBackBuffer`, `WebGLDeleteBuffersInBackground`, etc. Kill: `DEW_ENGINE_NO_158_PERF=1` | `DewEngineCore.mm:987-1050`; `DewFeatureSwitches.h:1370-1466` |
| Idle/background throttling | `IntensiveWakeUpThrottling:grace_period_seconds/5`, `MemoryPurgeInBackground:45s/110s`, `ThrottleUnimportantFrameTimers`; kill `DEW_ENGINE_NO_IDLE_THROTTLE` | `DewEngineCore.mm:960-978` |
| Hidden-window GPU frames | Patch 0036: keep 2 hidden frames, cull after 10 s (switch `dew-evict-hidden-gpu=2,10`, override `DEW_ENGINE_GPU_EVICT_ARGS`); enables `HideDelegatedFrameHostMac`, `NotifyCompositorOfWindowVisibilityOnMacOs`, `VizBufferQueueDiscardOnVisibilityChange`. **Gated on patch export** | `DewEngineCore.mm:940-959`; `0036-evict-hidden-window-gpu-tiles.patch` |
| Hidden compositor parking | Patch 0041: **opt-in only** (`DEW_ENGINE_PARK_COMPOSITOR=1`, args default `2,12`); `dew_reclaim_browser_memory_v1` active after tab-close bursts | `DewEngineCore.mm:1074-1087`; patch 0041 |
| Hidden autoplay / background exemption block | Patch 0042; gated on export, kill `DEW_ENGINE_NO_BLOCK_HIDDEN_AUTOPLAY` | `DewEngineCore.mm:1088-1098` |
| Page discard in place | Patch 0009 `WebContentsDiscard`; kill `DEW_ENGINE_NO_PAGE_DISCARD` | `DewEngineCore.mm:831-837`; `DewBrowser.mm` |
| Extension priority | Patch 0016 SW lease (`DEW_ENGINE_EXTENSION_BROAD_VOTER`, `…LEASE_SECONDS`) | `DewEngineCore.mm:725-738, 787-790` |
| Idle message pump | Patches 0022/0044/0047 (external pump returns when idle; microsecond schedule; latched immediate signal) | patch files; `docs/engine-cef-patches/README.md:49` |
| Energy | Low Power Mode → 30 FPS (`ApplyEnergySaver`, `performance_tuning.battery_saver_mode.state`); High refresh rate defaults "When plugged in" → 60 Hz on battery (patch 0027 live switch) | `DewEngineCore.mm:2138-2190`; `Sources/DewCore/Model/HighRefreshRate.swift:1-39`; `Sources/DewCore/Services/EnginePreferences.swift:80-100` |
| CEF settings | external message pump, single main thread, persist session cookies, `no_sandbox = settings.sandboxed ? 0 : 1`, profile `cache_path`; CEF log says `CefInitialize ok in 59.4 ms (sandbox=1)` | `DewEngineCore.mm:1609-1642`; `~/Library/Application Support/Dew/Accounts/Chromium/dew-engine.log` |
| Process model | No `--process-per-site` / `--renderer-process-limit` set; site isolation is on (test asserts cross-site iframe has own renderer); `PreferWarmRendererProcess` on; backgrounding switches are **not** set in normal use (only test-run allowlist) | `ReleaseSwitches.swift:11-23`; `Testing/Suites/EngineSuite.swift:2501` |
| V8 | No `--max-old-space-size` or other heap cap in normal launch; `--js-flags` empty in log; 157 V8 flag list at `DewEngineCore.mm:869-898` | `dew-engine.log` |

### App (`Sources/DewCore`, `Sources/DewApp`)
| Area | What exists | Where |
|---|---|---|
| Memory budget & pressure pass | `PressureRelief`: budget = 8 GiB→2.1 GiB, else RAM/3; target 85 %; warning minimum 512 MB; minimum hidden 60 s; `DEW_MEMORY_BUDGET_MIB` (256–32768 MiB) and `DEW_MEMORY_FIRST_CHECK_S` for A/B; frees hidden pages ranked by own-renderer footprint, then LRU; keeps shown/audible/edits/popup/download/PiP/keep-loaded/favorite; macOS `DispatchSourceMemoryPressure` + 30 s census | `Sources/DewCore/Runtime/MemoryPressure.swift:135-249`; `Sources/DewApp/App/AppServices.swift:735-770` |
| Idle reclaim before pages | pressure pass first discards Lazy Search spare / pages loaded ahead; counts their renderers | `MemoryPressure.swift:241-247`; `TabRuntime.swift:2740-2830` |
| Automatic suspension | Hidden page freed when older than "Unload after" **or not among 10 most recent** (`keepRecent = 10`), unless shown, audible, mini-window, capturing, notifications, popup, next-up, edits, PiP, download, paused media (<pausedLife), keep-loaded, favorite, has history & can't free in place; timer ≤60 s aligned to next deadline | `TabRuntime.swift:2101-2126, 5708-5900`; `AppServices.swift:936-953` |
| Closed-window pass | Closed window's pages freed except shown/PiP/capturing/edits/popup/download/keep-loaded (not audible/recent) | `TabRuntime.swift:2515-2605, 5780-5805`; `UIClosedWindowMemoryTests.swift` |
| Keep loaded | User-marked page kept by every pass except macOS critical | `BrowserActions+KeepLoaded.swift`; `TabRuntime.swift:5803-5825` |
| Page pictures | JPEG per page, 16 MB budget, spill >2 MB to temp; removed on close; stale spill cleanup | `PagePictures.swift:76-100, 178` |
| Favicon cache | 500-entry LRU (`keptPages` stay), decoded images only, URLSession cache off | `FaviconLoader.swift:5-12, 73-110` |
| Hindsight | Off by default; 2 s tick only while Dew is active (`DEW_HINDSIGHT_TICK_ALWAYS` kill), read after 10 s, keep every 60 s; hourly daily-prune check; encrypted SQLCipher FTS5 | `HindsightTicking.swift`; `HindsightRules.swift:12-14`; `Sources/DewApp/Hindsight/HindsightService.swift:20-35, 74-90, 522-575` |
| Flight recorder | 30 s census + rates (CPU, billed energy, wakeups/s, disk, pressure, thermal, battery, Low Power), 24 h in `Diagnostics/flight.jsonl`; `--no-flight-recorder` off | `HealthSample.swift:1-20`; `FlightRecorder.swift:165-167`; `AppServices.swift:775-810` |
| Session persistence | GRDB write-behind, 150 ms debounce, retry backoff; WAL only 3.5 MB after user's session | `SessionStore.swift:87-180` |
| Startup | CEF framework/renderer/GPU binary prefault (`F_RDADVISE`); DB prefetch on prefetch thread (`LaunchPrefetch`); history index + Lazy Search prewarm **after first frame**; other services (`later`) after first frame | `main.swift:160-175`; `LaunchPrefetch.swift`; `AppServices.swift:500-600` |
| Battery-aware | High refresh rate: 60 Hz on battery, full when plugged; Low Power Mode 30 FPS; `--power-source=battery|ac` override | `HighRefreshRate.swift`; `DewEngineCore.mm:2138-2190` |
| Dev servers | Own process group, tracked start times, SIGTERM→SIGKILL, group sweep; no daemon | `LocalProjects/DevServerProcess.swift:1-10, 127-180` |
| Test/measure harnesses | `PerfSuite` (launch, 200 switches, 200 create/close, memory at 1/10/50 tabs, idle CPU with hidden busy pages, command-bar latency); `RealWorldSuite` (25 workspaces/1,131 pages + 22 heavy sites); `HeavySitesPerfSuite`; `RealProfileMemoryProbe` (main-process checkpoints + structure costs); `UIMemoryPressureTests`; `UIClosedWindowMemoryTests`; `scripts/run-perf.sh`, `mem-sampler.sh`, `profile-snapshot.sh`, `ui-perf.sh` | `Sources/DewApp/Testing/Suites/*`; `scripts/run-perf.sh:1-28`; `scripts/mem-sampler.sh:1-20` |

### Public-fork vs official/private build
- Public build has **no server/account/sync/reports/currency/update feed/analytics** unless configured (`docs/public-repo.md:46-70`): SyncService poll, LiveSync doorbell/poll, account check-in (1 h), ReportsStore (1 h), CurrencyRates (24 h), Sparkle (launch + hourly), analytics flush (1 h) and Dew Agent are **not running** in a plain fork build. Timers that remain: 30 s census/flight recorder, ≤60 s suspension, Hindsight (if on), agent sweep (7-day), extension service workers/update checks, component updater. (Sources: `Backend/DewAccount.swift:177,750-755`; `Backend/LiveSync/LiveSyncService.swift:111-124, 2996-2998, 3125-3130`; `Backend/Sync/SyncService.swift:112-113, 316-323`; `Backend/Reports/ReportsStore.swift:38-40, 66-73`; `Backend/CurrencyRates.swift:136,162-173`; `Analytics/AnalyticsClient.swift:46-51`; `Updates/SparkleAppUpdater.swift:99-103`.)
- Installed official build **does** have private features + patched release engine + codecs. Flight baseline below is from the user's official-app profile (written 2026-12-07, before v0.0.277 was installed on Dec 14).

---

## 2. Baseline evidence

### 2.1 Flight recorder (real usage, 2026-12-07 20:06–21:54, official app, AC, 2 extensions: Bitwarden + uBlock Origin Lite)
File: `~/Library/Application Support/Dew/Accounts/19B03955-FB26-4D35-BAC0-44014D1FCF54/Diagnostics/flight.jsonl` (123 samples, 11 spans). Footprint = per-process `ri_phys_footprint` summed by kind; shared pages are counted per process, so this sum overstates Activity Monitor's app total. `wk` in samples = wakeups/s, `cpu` = % of one core, both derived from `rusage_info_v4` deltas.

Idle subset (69 samples: ≤2 loaded pages, CPU < 2 %):

| Kind | procs (median) | footprint median | wakeups/s median | CPU % median |
|---|---|---|---|---|
| browser (main + 2 no-`--type` helpers) | 3 | 204 MB | 4.0 | 0.20 |
| renderer | 4 | 357 MB | 1.0 | 0.00 |
| gpu | 1 | 409 MB | 1.0 | 0.00 |
| utility | 2 | 17 MB | 1.0 | 0.00 |
| extension | 1 | 78 MB | 1.0 | 0.00 |
| **total** | **11** | **1,065 MB** | **~9/s** | **0.20** |

- Idle renderers at that time: two loaded `dogapi.cc` pages ≈ 166 MB + 150 MB, plus two unattributed renderers ≈ 28 MB and ≈ 12 MB (the ~28 MB one is consistent with Chromium's spare renderer; docs mention ~11 MiB spare on a 24 GiB sandbox).
- Active/load: total footprint up to **1,896 MB** (20:39:42); browser max **466 MB** (3 procs, 4 pages loaded); renderers max **650 MB** (6 procs); GPU max **1,082 MB** (20:46:04, 5 pages / 2 loaded); CPU up to **58 %**, with GPU process at **35–38 % for ~4 minutes** (20:35:41–20:39:42, 9 consecutive samples; 650–686 MB, ~320 GPU wakeups/s) while 4 pages were loaded and `media playing audio` was 0. That looks like a page-driven video/canvas/animation loop; GPU process, not renderers, was the hot process.
- Renderer sites observed: `meta.appinn.net` median 236 MB (max 400), `dogapi.cc` 151 MB (max 220), `api.tomcatblog.dpdns.org` 139 MB, `github.com` 87 MB, `bitwarden.com` 145 MB. Image-heavy pages dominate: GPU + renderer for two image-heavy tabs ≈ 700–900 MB.
- Extensions: 1–2 extension processes, 78–152 MB; extension group CPU up to 11 % briefly.
- The GPU remained ~409 MB at idle with two image-heavy pages loaded, and dropped to 61–166 MB when they weren't loaded — i.e. GPU memory is page-content-bound, not a leak in this sample.

### 2.2 Disk / profile (read-only sizes, installed app)
- App bundle 460 MB (CEF framework 361 MB, DewCore 47 MB; helpers ~1 MB each).
- `~/Library/Application Support/Dew` **310 MB**: profile `Accounts/Chromium/19B03955-…` 170 MB (Extensions **151 MB** — Bitwarden wasm/maps + uBO Lite), `component_crx_cache` **64 MB**, `WasmTtsEngine` **23 MB**, `WidevineCdm` **19 MB**, `CertificateRevocation` 9.2 MB, `OnDeviceHeadSuggestModel` 7.6 MB, `GPUPersistentCache` 5 MB, `ActorSafetyLists` 2.5 MB; account data (Dew DB + Hindsight) only 4.3 MB.
- `~/Library/Caches/Dew` **70 MB**: `Code Cache` 45 MB, `Cache` 25 MB. `~/Library/Caches/com.dewbrowser.macos` 4.9 MB (`Cache.db*` + MaxGlass wallpaper 1.7 MB).
- No `--disk-cache-size` / `--media-cache-size` / component-updater trim is set in normal Release; dev scripts pass `--component-updater=disable-background-downloads` (`scripts/dev-app.sh:416`; allowlisted in `ReleaseSwitches.swift:22`).
- Extension source maps inside the extension install are 24 MB (`popup/main.js.map` 14 MB, `background.js.map` 10 MB) — not ours to strip.

### 2.3 Agent/Node processes (same moment; read-only)
| Process | RSS | Notes |
|---|---|---|
| `pi` × 6 (pids 21662 current, 3039, 3096, 10592, 49633, 42662) | 118–216 MB each | Node v26 under `/opt/homebrew/Cellar/pi-coding-agent/1.10.0` (wrapper execs `/opt/homebrew/opt/node/bin/node …/dist/bundle/cli.js`); package 166 MB, node binary 147 MB; idle CPU 0 % |
| `node …/dsh --profile web --port 0 --no-open` | 212 MB | DSH backend |
| `node …/dsh web` | 344–373 MB (8–10 % CPU while active) | DSH web front; package 12 MB; `#!/usr/bin/env node` |
| `node /tmp/dew-research/mcp-server.mjs` (child of a pi) | 41 MB | MCP child per agent |

At that moment `node`+`pi` RSS summed ~1.5–1.6 GB. (`/Applications/Chromium.app` 159 dev instance with ~30 Aperitif renderers and a 2.6 GB renderer was also running — unrelated to Dew, but a major confounder for any measurement right now; close it before benchmarking.)

---

## 3. Engine layer: what remains

### 3.1 The 8 GiB gate is the biggest single omission for this machine
`DewFeatureSwitches.h:1499-1503`:
```cpp
constexpr uint64_t kLowMemoryBytes = 8ULL << 30;
if (physicalMemoryBytes == 0 || physicalMemoryBytes > kLowMemoryBytes) return enabled;
```
So on 64 GiB:
- **BFCache**: Chromium defaults apply (`BackForwardCacheSize cache_size=6`; TTL default 600 s — verified from Chromium source snippets: [content_features/back_forward_cache_impl](https://chromium.googlesource.com/chromium/src/+/17efbb737d854d85e3f3a42862c698b521aba6b3/content/browser/renderer_host/back_forward_cache_impl.cc#1), [content_features.cc](https://sources.debian.org/src/qt6-webengine/6.4.2-final%2Bdfsg-1/src/3rdparty/chromium/content/public/common/content_features.cc?pow_referer=#2); Medium-High confidence). That is up to 6 retained documents per WebContents for 10 min, plus the BFCache pressure policy default. On a 64 GiB Mac with many tabs this is the main untuned retention knob. Each cached document can hold a renderer or frozen page with tens–hundreds of MB.
- **Spare renderer**: no pressure-triggered reclaim (though on 64 GiB macOS pressure is rare anyway); the spare renderer sits at ~28 MB idle (Medium).
- **Hidden BFCache eviction** under moderate pressure: not applied.
- **Subframe PA cache**: needs patch 0083 anyway; savings modest (docs: 5.7–5.9 MiB total PA per small renderer, ~11 MiB spare on a 24 GiB sandbox; `docs/low-ram-engine.md:80-87`). Low priority.

**Lever E1 (High priority):** remove/tier the 8 GiB gate for BFCache tuning (and optionally spare reclaim). Options:
- straight unconditional (same values as ≤8 GiB: 2 / 120 s, hidden limit 1 under moderate pressure); or
- tiered (e.g., ≤16 GiB: 2/120 s; >16 GiB: 4/300 s, hidden limit 1); or
- a "Memory saver" preference / launch env (e.g., `DEW_ENGINE_MEMORY_POLICY=low|all`, default off for A/B first).
Keep `DEW_ENGINE_NO_LOW_RAM_BFCACHE` / `…EVICT_HIDDEN` working. Risk: Back/Forward stops restoring instantly after 2 min or >2 entries, and a restored page may reload; on a 64 GiB Mac users expect instant Back, so this is a deliberate UX tradeoff — a setting or battery-only default is safer than unconditional. Effort S (wrapper code + tests + measurement). **No CEF rebuild** ("BFCache and spare renderer work on the existing engine", `docs/low-ram-engine.md:36-58`). Note the "hidden limit 1 preserves an eligible Back restore on memory warning"; `evict_hidden=0` is the opt-in experiment.

Also note the Chromium `BackForwardCacheMemoryControls` feature disables BFCache on low-memory devices; not relevant at 64 GiB, but for 8 GiB Macs it already exists upstream.

### 3.2 Process model / renderer sharing (untried; flags only)
- No `--process-per-site`, no `--renderer-process-limit`, no `--process-per-tab` anywhere in repo (grep confirmed). Chromium default is process-per-site-instance; same-site tabs get separate renderers. Cross-site iframes get their own renderers under Site Isolation (which stays on; `Tests` assert it).
- **Lever E2 (High candidate):** A/B `--process-per-site` (or `ProcessPerSiteUpToMainFrameThreshold` feature) to let same-site tabs share a renderer. Direction is high confidence (each renderer has a ~30–100 MB floor: observed idle per-page renderers ~90 MB average, unattributed small renderer ~12–30 MB); magnitude depends on how many tabs share sites. Risks: crash domain (one tab's crash takes siblings), priority/background sharing (a hidden tab shares a visible tab's renderer → hidden timers may run at foreground priority; MemoryPurgeInBackground/BFCache pressure may behave differently), and CEF compatibility must be verified. No engine rebuild; add to `DewEngineCore.mm` defaults or `ReleaseSwitches` allowlist for A/B, measure on stock and patched engines.
- `--renderer-process-limit=N` caps processes by reusing renderers across sites, weakening strict isolation; only as an opt-in low-memory/"memory saver" mode for 8 GiB machines (where Chrome itself uses it). Not recommended for the 64 GiB default.
- `PreferWarmRendererProcess` is already on; spare renderer count is not configurable. Preloading (`preloadTopSites` default true) and load-ahead (`loadsPageAfterClosing` default true) create short-lived extra renderers; spare browser is disarmed after 3–4 s (`TabRuntime.swift:1090-1103`), and "loaded ahead" pages are freed when no longer next or under pressure. See §4.

### 3.3 Idle/battery
- **Stock-CEF fork build (default `make bootstrap`) lacks the idle pump patches 0022/0044/0047**, hidden-frame/autoplay/GPU patches 0036/0042, and extension lease 0016. Those were engineered exactly for idle CPU/wakeups and background GPU/CPU. If the user builds from this fork without `scripts/build-codec-cef.sh`, idle/battery results may be **worse** than the official app (which has the patched engine). This must be measured stock-vs-patched before attributing changes to app code. (Patch list: `docs/engine-cef-patches/README.md:40-130`; release engine = CEF 158.0.7 + patches.)
- Idle wakeups in the official build measured ~9/s (4 browser-group, 1 renderer, 1 GPU, 1 utility, 1 extension). Candidates to A/B: extensions off (extension SW; 1/s + 78 MB), `--no-flight-recorder`/census interval (30 s; `rendererLabels` runs on main thread every sample; `AppServices.swift:775-810`), Hindsight off (2 s tick only while active), `DEW_ENGINE_NO_158_PERF`, `DEW_ENGINE_NO_IDLE_THROTTLE`, stock vs patched engine, background tabs. Note `IntensiveWakeUpThrottling`/`MemoryPurgeInBackground` are upstream features already on for hidden tabs.
- **Lever E3:** add a Low-Power-Mode/battery tier (app-level + engine wrapper): BFCache tuning/budget as on 8 GiB, shorter "Unload after" (e.g., 1 h), smaller `keepRecent` (e.g., 6), disable preload/load-ahead, pause Hindsight tick, longer census interval, pause component/extension background updates. Existing hooks: `HighRefreshRate` (already 60 Hz on battery), `ApplyEnergySaver` (30 FPS), `MacHealth.lowPower`/`onBattery` in `FlightRecorder`. Risk: pages reload when switching older tabs on battery. Effort M.
- **Lever E4 (engine build):** hidden GPU/compositor reclaim. On the stock engine, the three upstream features currently gated on patch export (`HiddenGpuEvictExported()`, `DewEngineCore.mm:944-959`) might be enabled directly; A/B whether they work without the patch (the `dew-evict-hidden-gpu` switch/frame-cull timing itself is in patch 0036). On a patched engine: test `DEW_ENGINE_PARK_COMPOSITOR=1` (0041) and `DEW_ENGINE_GPU_EVICT_ARGS=1,5` / `0,2`. Expected: hidden-window GPU/browser memory and GPU CPU (the 409 MB idle GPU / 650–1,082 MB active GPU is the largest single process class). Confidence Medium; requires engine build for full effect.
- **Lever E5 (engine build):** if stock idle CPU/wakeups are materially worse, building the patched engine for 0022/0044/0047 + 0036 + 0042 + 0016 is the structural fix. Budget: ~100 GB disk + hours, plus codecs (H.264/AAC absent in stock CEF — affects YouTube etc.). 206 GB free, 18 cores: feasible.
- **Lever E6 (marginal):** 158 perf bundle contains GPU cache/preload features (`SkiaGraphiteUsePersistentCache`, `GpuPersistentCacheMetadata:preload_count/50`, `SkiaGraphiteDrawListLayer`, `UseDynamicBackingAllocations`); A/B `DEW_ENGINE_NO_158_PERF=1` (and if needed split the bundle) to see whether they add GPU-process memory/disk at the cost of CPU. Confidence Low-Medium; effort S (A/B only). ANGLE trim is already unconditional; don't disable it.
- **Lever E7:** V8 heap cap via `--js-flags=--max-old-space-size=…` (e.g., 2048–4096 MB) to bound runaway tabs; risk: heavy web apps OOM earlier; needs per-renderer cap testing (CEF applies to all renderers). Confidence Low-Medium; effort S; optional.

### 3.4 Engine switches not used yet (quick reference)
`--process-per-site`, `--renderer-process-limit=N`, `--js-flags=--max-old-space-size=…`, `--disk-cache-size=MB`, `--component-updater=disable-background-downloads` (dev only), `--disable-component-update`, `--disable-features=…` for unused components, `--disable-gpu-shader-disk-cache` (not recommended), `--enable-features=` for hidden GPU/BFCache policy. In Release, only switches on `ReleaseSwitches.chromiumAllowed`/`chromiumAllowedValues` reach Chromium (`Sources/DewCore/Engine/ReleaseSwitches.swift:11-36`); everything else must be added to engine defaults (`DewEngineCore.mm`) or the app's `EnginePreferences`/allowlist deliberately. `--js-flags` is already merged from `extraSwitches` (`DewEngineCore.mm:800-830, 1150-1159`).

---

## 4. App layer: what remains

### 4.1 Budget/policy is tuned for 8 GiB and inert on 64 GiB
`PressureRelief.budget(forMemory:)` = RAM/3 (`MemoryPressure.swift:177-185`): 21.3 GiB on 64 GiB, target 85 % = 18.1 GiB, first check 75 s, minimum hidden 60 s. The app's own pass therefore only fires under real macOS pressure or extreme misuse. `PageUnloadDelay.standardOnThisMac` = 12 h (>8 GiB) vs 1 h (≤8 GiB). `keepRecent = 10` is fixed (`TabRuntime.swift:5833`).
- Meaning: on this Mac with ≤10 hidden tabs, pages stay loaded up to 12 h; with >10, the rest are freed on the next ≤60 s pass. So loaded hidden pages are bounded at ~10 + visible (good), but **those 10 can hold 1–3 GB** (observed 2 image-heavy pages ≈ 700–900 MB including GPU). Memory with many tabs is mostly governed by what those 10 loaded pages are.
- **Lever A1 (High):** cap the budget on big Macs (e.g., `min(RAM/3, 6–8 GiB)` or a user "Memory saver" setting / battery tier) and shorten first check; use existing `DEW_MEMORY_BUDGET_MIB` for A/B. Expected: bounds worst-case multi-tab memory; on 64 GiB only triggers in genuinely heavy sessions (10 heavy pages). Risk: hidden tabs beyond budget reload on return; favorites/audible/edits/keep-loaded are already protected. Effort S–M + tests. Public app-level.
- **Lever A2 (Medium):** lower `keepRecent` (e.g., 10 → 6) or "Unload after" on AC for >8 GiB, or only on battery/Low Power Mode. Saves ~4 loaded pages (~300 MB–1 GB on heavy pages); cost: more reloads for older tabs. Effort S.
- **Lever A3 (Medium):** app-inactive/hidden behavior: when Dew is hidden/minimized/another app frontmost for N minutes, run an idle pass that frees non-audible hidden pages (older than e.g. 5–10 min rather than 12 h) and stops preloads; on patched engine also park hidden compositors. This addresses "many windows left open" battery/CPU without touching active use. `NSApplication.didHideNotification`, `NSWindow` occlusion observers already exist (`AppServices.swift:580-590`); `isOnScreen` hook exists. Effort M; risk: reload on return; make it a setting/battery-only.

### 4.2 Background activity in the public fork
- Running by default in a plain fork build: 30 s census+flight recorder (and ≤60 s suspension timer), connectivity monitor, agent sweep (7-day + on activate), page previews (`pagePreviews` default true; pictures captured on hover? uses `PagePictures` with 16 MB budget), Hindsight if enabled (default off), extensions' service workers + Chrome extension update checks, Chromium component updater + network service. Private-side/server-only timers (sync/LiveSync/analytics/Sparkle/account check-in/reports/currency/agent) are absent unless configured.
- **Lever A4 (Medium, after measurement):** idle wakeup trim: (a) lengthen census/flight-recorder interval when app inactive or on battery (e.g., 30 s → 60/120 s; keep first checks); (b) `rendererLabels` every 5th sample is a main-thread call; can run off-main or less often; (c) eliminate any redundant timers discovered by wakeup diffing (`DEW_HINDSIGHT_TICK_ALWAYS`, extensions off, `--no-flight-recorder` A/B). Measured idle = ~9 wakeups/s; target ≤6/s on battery without losing memory pressure detection (macOS pressure source is event-driven and stays).
- **Lever A5 (Low-Medium):** extension footprint: 2 extensions give 78–152 MB extension processes, 151 MB disk, ~1/s wakeups; measure on/off. Not a code lever except defaults/guidance; the fork's fresh profile enables uBO Lite by default (`defaultAdBlocker` in `extensions.json`; Bitwarden user-chosen). Also note content scripts run in renderers (uBO Lite).
- **Lever A6 (Low):** component updater: `--component-updater=disable-background-downloads` (dev already) or `--disable-component-update` for a fork build; saves the 64 MB crx cache churn + WasmTts 23 MB + OnDeviceHeadSuggest 7.6 MB, and background download wakeups. Risk: CRL/CT-log/PKI/Widevine/TTS freshness (Certificate Transparency enforcement depends on the component-updated log list — `DewEngineCore.mm:1107-1113`; DRM needs Widevine). Do not disable blindly on a daily driver; A/B and document. HTTP/Code Cache (25 MB / 45 MB) are modest and useful for startup/responsiveness — don't cap aggressively.

### 4.3 Startup and main-process memory
- Already optimized: CEF prefault, DB prefetch, first-frame-first ordering, deferring history index + Lazy Search prewarm + flight recorder load + memory watch + Hindsight + connectivity until after first frame (`AppServices.swift:500-600`, `main.swift:160-175`). `CefInitialize` 59 ms, first browser ~48 ms in the Dec 7 log.
- **Lever A7 (Medium, measure first):** memory and CPU after first frame on large profiles: `HistoryIndex.load` reads the whole history snapshot; then `CommandSystem.prewarmLazySearch()` builds token/derived indexes for the full history on the main actor (`AppServices.swift:588-598`; `CommandBar/CommandSystem.swift:346-350`; `LazySearchIndexCache.swift:1-140`). On a 10k–100k-entry history this can be tens of MB and hundreds of ms every launch. Options: defer prewarm until first Lazy Search open or idle-for-N-seconds; cap/window token cache; keep history index lazy. Measure with `perf-real-memory` + `scripts/mem-sampler.sh` on a private copy (`--profile`), which also prints what a second copy of the structures costs (`RealProfileMemoryProbe.swift:50-72`). Risk: slower first ⌘K. Effort S–M.
- Main browser-group footprint (204 MB idle, 3 procs) = app + CEF browser process (network/storage/extensions state) + 2 tiny helpers. `RealProfileMemoryProbe`/`mem-sampler.sh` are the right tools to see whether app structures (library, history index, tokens, favicon/pictures, MaxGlass) matter vs CEF internals; needs a dev build. Existing app-side caches are already bounded (favicons 500, pictures 16 MB/2 MB spill, MaxGlass 1.7 MB disk). Don't guess before the probe.
- Cold launch measurement exists in `PerfSuite` (`launch.footprint_mb`, launch marks) and `run-perf.sh`; needs a built app. `LaunchPrefetch` prefaults only CEF + renderer + GPU helpers; cold-start disk contention with other apps is a confounder.

---

## 5. Agent runtime (pi / dsh in-app): footprint principles

Existing plumbing to build on (public): external agents drive Dew through the `dew` CLI / Unix control socket and MCP (`Sources/DewCLI`, `Sources/DewCore/Control`, `DewConnect.swift`), with marker/Stop/ask-human/pointer in `Sources/DewApp/Control/AgentPresence.swift`; private builds add Dew Agent via `AppExtras` hooks (`Sources/DewApp/App/AppExtras.swift`, `Extras/AppCoreExtras.swift`): `runningAgents`, `libraryLoaded(interrupted:later:)`, `savingRunningChats`, `savingRunsForQuit`, `terminating`, `letGo`. Agent pages live in the Agents workspace as `AgentThread`s (`Sources/DewCore/Model/AgentThread.swift`, `BrowserActions+AgentThreads.swift`).

Observed footprints (same host, Node v26): `pi` 118–215 MB RSS idle (one per session/agent), Homebrew package 166 MB, node 147 MB; `dsh web` 212 + 344–373 MB for one web session, 12 MB package; MCP child ~41 MB per agent. A browser-side page opened for an agent costs roughly another 80–250 MB plus GPU share (see §2.1).

Design recommendations (for the in-app embedding plan):
1. **One runtime, lazy, idle-exiting.** A single daemon/sidecar process per app (not per chat, not per agent): start on first agent command (or first UI open of an agent panel), exit after e.g. 5–10 min idle and on app quit. Idle overhead should be 0 bytes and 0 wakeups when no agent is in use.
2. **Sessions as tasks inside the runtime, not processes.** If sessions need isolation, cap concurrent sessions (e.g., 2–3) and reuse one V8 isolate; avoid N × 150 MB Node baselines. Prefer a single runtime binary (bun-compile/Node SEA or a bundled Node) over both Bun and Node; budget ~150–250 MB RSS baseline for the runtime itself.
3. **Memory cap + watchdog.** Set V8 heap cap (`--max-old-space-size`, e.g. 512–1024 MB), sample RSS (the app already has `ProcessCensus`/`rusage_info` code in `MemoryPressure.swift`), and restart/deny new sessions above a limit. Include the runtime in the app's memory budget accounting (or give it its own cap) so the pressure pass can react; label its processes in the flight recorder (currently only Chromium helpers and main are walked; `ProcessCensus` walks children of the app — a spawned runtime must be a child of the app to be counted, and `HealthSample` classification would need an "agent" kind).
4. **Screenshots/payloads.** `dew screenshot` already writes a PNG to a path (`DewCommands+Screen.swift:11-52, 114-119`) rather than base64 over the socket; keep it that way. Add: downscale/JPEG option for agent use, a size cap, and cleanup of the temp PNGs (default path is `$TMPDIR/dew/screenshot-*.png`, currently never swept). Avoid loading full-resolution bitmaps into the runtime's heap or LLM context repeatedly (context growth is also memory); stream/read once. `PagePictures` already spills beyond 2 MB to disk.
5. **Protect agent-driven pages from suspension/pressure.** Public `SuspensionPolicy.stayReason`/`pressureKeepReason` (`TabRuntime.swift:5805-5890`) has no "an agent run is using this page" reason; agent pages only survive if visible, edited, audible, next-up, favorite, keep-loaded, or among the 10 most recent. Private code has `runningAgents`/`agentThreadIsLive` hooks (`BrowserActions.swift:123-130`), but an embedded runtime must add an explicit keep reason (and include it in the budget's counting) so a hidden/hub agent page is not unloaded mid-task; add unit tests beside `TabRuntimeTests`.
6. **Don't duplicate browser automation stacks.** An in-app pi/dsh should drive the existing control protocol (or MCP) — not launch a second browser/Playwright/Electron. For tool setup, reuse `dew connect`/skills semantics: skills load lazily, MCP tools load into every conversation (`DewConnect.swift:8-13`) — prefer skills over per-agent MCP servers to avoid permanent tool-schema memory/context.
7. **Measure:** runtime RSS/CPU/wakeups at (a) app idle no runtime, (b) runtime started idle, (c) one turn on a light page, (d) 3 sessions, (e) after idle timeout and after quit (0 orphan node/pi processes), (f) screenshot memory spike and temp files; cold start to first token; compare against `pi`/`dsh` standalone. Acceptance: 0 MB and 0 wakeups when unused; ≤ ~350 MB RSS for runtime + 1 light session; all runtime processes gone ≤10 s after quit; no orphan MCP children.

---

## 6. Measurement plan

### 6.1 Constraints / what exists
- **No build exists** (`ThirdParty/` and `build/` absent). Repo perf/e2e needs `make bootstrap` + `make build` (ReleaseE2E for `run-perf.sh`). `scripts/run-perf.sh` defaults: ReleaseE2E, production GPU (no `--in-process-gpu`), 3 launches on fresh profiles, median/p95 to `artifacts/perf/`.
- **Stock vs patched engine:** `make bootstrap` = stock CEF 158.0.7 (no patches, no codecs). Patched engine = `scripts/build-codec-cef.sh` (~100 GB, hours; `--branch 8127` default; `--official` adds PGO/LTO). If the fork is to keep low-ram-engine's patched features (0036/0041/0042/0009/0022/0044/0047/0016/0083) it must build the patched engine; otherwise measure stock first and treat the installed official app's flight log as *official patched* baseline, not a fork baseline. **Do not compare stock-fork runs directly against the Dec 7 flight log as if only levers changed.**
- **Confounders:** other heavy apps (the Chromium 159 dev instance alone was running 30+ renderers; 6 pi + DSH web; Kumo; Bitwarden), AC vs battery, GUI lock/background mode (`DEW_E2E_BACKGROUND` makes timings non-meaningful; `run-perf.sh` refuses unless `--functional`), network for heavy-site suites, extensions on/off, fresh vs real profile, engine stock/patched, codecs.
- **What can be measured now (no build):** the baseline numbers in §2 (flight log, disk, agent processes, static code/flag inventory); harness review. Cannot measure the fork's RAM/CPU/startup/many-tab behavior yet.
- **Tooling:** `scripts/run-perf.sh` (cold launch, 200 warm switches, 200 create/close, memory at 1/10/50 tabs, idle CPU with hidden busy pages, command-bar latency; `--realworld` 25 workspaces/1,131 pages + 22 heavy sites at 5/10/20 open; `--profile DIR` private APFS copy of a real closed profile; `--steps perf-real-memory:mem` + `--app-args --mem-wait-sampler` + `scripts/mem-sampler.sh` for footprint/vmmap/heap; `--copy-sql` to drop history for attribution; `--app-args` for env switches). `scripts/profile-snapshot.sh make DIR` snapshots a profile; `scripts/ui-perf.sh` mock-engine UI timing; `scripts/dev-app.sh` for manual runs on a private profile; `scripts/with-gui-lock.sh`; `docs/low-ram-engine.md:68-87` lists the BFCache/spare/PACache measurements needed (re-target to M5 Pro 64 GiB).
- Flight recorder: read `Accounts/<UUID>/Diagnostics/flight.jsonl` (30 s samples; rates from rusage; counts/sizes only — safe to share). `--no-flight-recorder` A/B checks whether it costs wakeups.

### 6.2 Protocol (recommended)
**Phase 0 — settle environment (now):** close other browsers/agents for measured runs; decide stock vs patched fork engine; create a clean profile snapshot if testing real data (`profile-snapshot.sh make`; or `run-perf.sh --realworld --profile <closed copy>` — never the live profile). Note baseline host state in the report.
**Phase 1 — fork baseline (after build):**
1. `make bootstrap` (stock) → `make build`; smoke-test with `scripts/run-e2e.sh` (background mode) so the build is trusted.
2. `scripts/run-perf.sh --runs 3` (launch, switch, 1/10/50 tabs, idle CPU, command bar).
3. `scripts/run-perf.sh --realworld --runs 1` (1,131 pages + 22 heavy sites; per-class footprint at 5/10/20; churn).
4. `scripts/run-perf.sh --realworld --profile <closed-copy> --steps perf-real-memory:mem --app-args --mem-wait-sampler --functional` with `scripts/mem-sampler.sh` running (main-process breakdown: history index/prewarm/library).
5. Manual/private-profile runs reading `flight.jsonl` for idle wakeups/CPU/GPU with 1/3/5/8/20 tabs, idle vs heavy (image/video) pages, extensions on/off, agents off. (Flight recorder is in every build; keep it on for these, off in one A/B arm.)
**Phase 2 — engine wrapper levers (each arm fresh profile, 3 runs, run order A-B and B-A, same engine):**
- BFCache policy: default vs `DEW_ENGINE_MEMORY_POLICY=low` (new switch) vs explicit `DEW_ENGINE_NO_LOW_RAM_BFCACHE=1` control; via `--app-args`/env. Measure: total & per-class footprint at 5/8/20 tabs with cross-site back/forward histories; back/forward restore latency and reload rate (`pageshow.persisted`); renderer exits.
- Budget: `DEW_MEMORY_BUDGET_MIB=4096` / `8192` vs default; heavy 10-tab set; count freed pages and reload cost.
- Renderer sharing: `--process-per-site` A/B, and `--renderer-process-limit=8` as a separate low-memory arm; measure process count, total footprint, hidden-tab CPU/wakeups, crash-domain and correctness (site isolation assertions).
- Idle: extensions on/off; `--no-flight-recorder`; `DEW_HINDSIGHT_TICK_ALWAYS` off; `DEW_ENGINE_NO_158_PERF=1`; `DEW_ENGINE_NO_IDLE_THROTTLE=1`; stock vs patched engine; `--power-source=battery`; Low Power Mode if testable.
- GPU/hidden: `DEW_ENGINE_GPU_EVICT_ARGS=1,5`/`0,2`; `DEW_ENGINE_PARK_COMPOSITOR=1`; hidden-window A/B (minimize/cover windows; check GPU + browser footprint and wakeups).
**Phase 3 — agent runtime:** scenario ladder in §5; instrument with `ProcessCensus`/`ps`/flight-recorder if added; verify no orphans after quit, idle shutdown, screenshot temp cleanup, memory cap behavior, and that agent pages are not unloaded.
**Phase 4 — regressions:** `make test UNIT_ALL=1`, `make lint`, `UIMemoryPressureTests`, `UIClosedWindowMemoryTests`, `PerfSuite`, `RealWorldSuite`; before/after screenshots only if on-screen behavior changes (per AGENTS.md).

### 6.3 Metrics and proposed acceptance thresholds (initial; refine after baseline)
| Metric | Where | Target |
|---|---|---|
| Idle total footprint (5 tabs, 2 loaded, AC, app front) | flight/log census, run-perf | ↓ ≥15 % vs fork baseline; no class regresses >5 % except deliberate trade |
| Idle CPU / wakeups/s | flight recorder (`cpu`, `wk`), `powermetrics` | CPU ≤0.3 % total; wakeups/s ≤ baseline (target ≤6/s from ~9/s observed on official); no idle GPU >1/s |
| Many tabs (10/20/50 loaded or 20 same-site) | `PerfSuite`, `run-perf`, manual | per-tab marginal footprint ↓; loaded hidden pages ≤ `keepRecent+visible`; renderer count ↓ ≥25 % in same-site arm |
| Heavy pages (image/video) | flight, `HeavySitesPerfSuite` | GPU peak/steady not increased; hidden pages unload after budget/idle pass |
| Back/forward & tab switch | E2E/run-perf + `pageshow.persisted` | Back restore median ≤ +1 s / reload rate recorded; warm tab-switch p95 ≤ +10 % |
| Launch | `run-perf` cold launch | p95 ≤ baseline +5 %; main process settled footprint not increased |
| Memory pressure correctness | `UIMemoryPressureTests`, `UIClosedWindowMemoryTests` | all pass; protected pages stay; frees stop at 85 % target; no orphan helpers/zombies |
| Disk cache/profile | `du` of profile, caches | no growth; optional −30–130 MB (component caches) without breaking CRL/DRM |
| Agent runtime | `ps`/census, flight | 0 MB & 0 wakeups when unused; runtime ≤~350 MB + 1 light session; 0 orphans after quit; idle exit ≤10 s |
| Startup with large history | `perf-real-memory`, launch marks | history-loaded checkpoint ≤ baseline; first ⌘K ≤ +100 ms |

Acceptance is always **same engine, same profile class, same power source**, with median of ≥3 runs and both run orders for A/B; report raw JSON paths under `artifacts/perf/`. `scripts/run-perf.sh` writes nothing to the user's real profile (fresh/temp profiles; private copy for `--profile`).

---

## 7. Prioritized lever table

Impact estimates are for a 64 GiB M5 Pro with the observed 1–2 GB multi-tab footprint; most need validation because no fork build exists. "Public vs patch": **A** = app code (public), **W** = engine-wrapper config (repo `Sources/DewEngine`, works on stock CEF), **P** = needs CEF patch/source-built engine, **X** = external/agent side.

| # | Lever | Where / mechanism | Expected RAM saving | Expected CPU/battery/other | Confidence | Risk | Effort | Public/patch |
|---|---|---|---|---|---|---|---|---|
| 1 | Tier/remove 8 GiB gate for BFCache tuning (2/120 s, hidden limit 1) + spare reclaim; add `DEW_ENGINE_MEMORY_POLICY` A/B switch; consider setting/battery tier | `DewFeatureSwitches.h:1469-1522`; `DewEngineCore.mm:1056-1063`; docs/low-ram-engine | **High for nav-heavy/many tabs**: 6 docs × 600 s → 2 × 120 s per WebContents; each cached doc tens–hundreds MB | minor (Back reloads) | High that it bounds retention; Medium magnitude | Medium: Back/Forward restores reload; visible UX change; make opt-in/setting/tier | S (code+tests) + M measure | W (no CEF rebuild) |
| 2 | Cap app memory budget on big Macs (e.g., min(RAM/3, 6–8 GiB)) and/or "Memory saver"; shorten first check; keep DEW_MEMORY_BUDGET_MIB | `MemoryPressure.swift:163-205`; `AppServices.swift:735-770` | Medium–High worst case: bounds 10 loaded heavy tabs (observed 2 ≈ 0.7–0.9 GB; 10 could be 2–3 GB) | low | High (mechanism tested), Medium magnitude on 64 GiB | Medium: hidden tabs reload; favorites/audible/edits/kept already safe | S–M | A |
| 3 | Same-site renderer sharing (`--process-per-site` or `ProcessPerSiteUpToMainFrameThreshold`) A/B | engine defaults/`ReleaseSwitches`; stock CEF | Medium–High in same-site tab sets: each renderer ~30–100 MB floor; 10 tabs/3 sites → ~3–4 renderers vs 10 | lower wakeups; less per-renderer GC/purge | Medium–High direction; Medium magnitude | Medium: crash domain, hidden/visible priority mixing; CEF compatibility | S code + M measurement | W |
| 4 | Idle wakeup trim: extension SW A/B, census/flight interval on battery/inactive, `rendererLabels` off-main, stock-vs-patched pump | `AppServices.swift:775-810`; `FlightRecorder`; extensions | small | **Battery/idle**: observed ~9 wakeups/s; target ~6/s; also 1/s from extension + census | Medium | Low (diagnostics only) | S–M | A (+P for pump) |
| 5 | Low Power Mode / battery tier: BFCache/budget/keepRecent 6/unload 1 h, no preload/load-ahead, pause Hindsight/background updates | `HighRefreshRate.swift`, `MemoryPressure.swift`, `PageUnloadDelay.swift`, `TabRuntime.swift` | Medium on battery (fewer loaded hidden tabs) | Medium–High battery (hidden JS/media/GPU stop) | Medium | Low–Medium (more reloads on battery; keep AC default) | M | A + W |
| 6 | Lazy agent runtime design (single daemon, lazy start, idle exit, session cap, heap cap, screenshot files, protect agent pages, count in budget/flight) | new runtime + `AppExtras` hooks (`AppCoreExtras.swift`), `AgentPresence`, `SuspensionPolicy` keep reason | **Avoids 0.5–1.6 GB** of per-session node/pi processes; 0 idle when unused | Medium: avoids per-agent Node baselines; runtime CPU only on turns | High on footprint avoidance (observed); Medium on design fit | Medium: lifecycle/orphans, page protection, UX for agent sessions | M–L | A + X |
| 7 | Startup/main memory: defer Lazy Search prewarm until first open/idle; cap history snapshot/tokens; measure with perf-real-memory/mem-sampler | `AppServices.swift:588-598`, `CommandSystem.swift:346-350`, `LazySearchIndexCache.swift` | Low–Medium on large histories (tens of MB in main process) | Low–Medium startup CPU/disk | Low–Medium (needs profile-size measurement) | Low–Medium: first ⌘K latency | S–M | A |
| 8 | Hidden-window GPU/compositor reclaim: test patch-export-gated upstream features on stock engine; on patched engine enable 0036 tuning, 0041 parking, 0042 hidden autoplay; tune GPU evict args | `DewEngineCore.mm:940-959, 1074-1098`; patches 0036/0041/0042 | **Medium–High** for hidden windows/tabs: GPU process 409 MB idle / 650–1,082 MB active; hidden frames/IOSurfaces | Medium–High: hidden GPU CPU (observed 38 % during active content) | Medium (feature availability/effect on stock unverified) | Medium: stale frames on quick switches; 0041 has a known CHECK; 0042 alters hidden-tab behavior | S A/B; XL engine build | W (partial) / P (full) |
| 9 | Patched engine for idle pump (0022/0044/0047) + 0036/0042/0016 + codecs if stock idle/wakeups regress | `scripts/build-codec-cef.sh`; docs/engine-cef-patches | (enables #8) | Medium–High idle/battery; YouTube codec/GPU behavior | Medium–High (patches designed for these) | Medium: build cost (~100 GB, hours), codec/PGO complexity | XL | P |
| 10 | App-inactive idle pass: after N min hidden/minimized, free hidden non-audible pages older than 5–10 min; stop preloads | `AppServices.swift` hide/occlusion observers; `TabRuntime` pass | Medium for left-open windows | Medium battery | Medium | Low–Medium (reload on return; make setting/battery-only) | M | A |
| 11 | Disk/component trim: `--component-updater=disable-background-downloads` or disable unused components (WasmTts 23 MB, OnDeviceHeadSuggest 7.6 MB); screenshot temp cleanup | `ReleaseSwitches.swift:22`; engine switches; `DewCommands+Screen.swift:114-119` | ~0 RAM | Disk −30–130 MB, fewer downloads/wakeups | Medium | Low–Medium: CRL/CT log, Widevine DRM, TTS updates; TTS/head-suggest features | S | A/W |
| 12 | Subframe PA cache (0083) on ≤8 GiB only; extend to >8 GiB if worth it | patch 0083 + wrapper | Low (~5–6 MiB/ small renderer; 24 GiB sandbox note) | Low | Medium | Low (perf tradeoff) | M + P | P |
| 13 | 158-perf GPU cache features A/B (`SkiaGraphiteUsePersistentCache`, `GpuPersistentCacheMetadata`, `SkiaGraphiteDrawListLayer`) vs CPU | `DewEngineCore.mm:987-1050`; `DEW_ENGINE_NO_158_PERF=1` | Low–Medium (GPU/disk if any) | could regress CPU/startup | Low | Low (measure) | S | W |
| 14 | V8 heap cap (`--js-flags=--max-old-space-size=2048/4096`) | engine defaults / `ReleaseSwitches` | Bounds runaway tabs only | Low | Low–Medium | Medium: heavy apps OOM earlier | S | W |
| 15 | `--renderer-process-limit=N` (opt-in low-memory mode only) | engine flags | Medium–High in many-tab | low | Medium | High: weakens site isolation / crash domain | S | W |
| 16 | Extensions on/off measurement / lighter defaults | `extensions.json`; docs | 78–152 MB measured (2 extensions) | ~1/s wakeups | High footprint; user choice | Privacy/UX (password manager/ad blocker defaults) | S measure | A |

Already applied and not to be re-proposed: ANGLE trim, 158 perf bundle, idle throttle, hidden frame eviction (patched), hidden autoplay (patched), page discard (patched), closed-window pass, automatic suspension (10 recent/12 h), pressure pass by renderer footprint, keep-loaded, idle reclaim of spare/loaded-ahead, pictures spill, favicon limit, Hindsight active-only, battery 60 Hz + Low Power 30 FPS, CEF prefault/prefetch, 8 GiB budget 2.1 GiB.

---

## 8. Roadmap

**Phase 0 (now, 0 build):** confirm stock vs patched engine decision (affects expected idle CPU/GPU and codecs); prepare clean baseline environment (close heavy apps), snapshot/choose profile class; document baseline (this memo). Add the `DEW_ENGINE_MEMORY_POLICY`/A-B hook design on paper.
**Phase 1 — quick wins (stock build, app/wrapper only):** #1 BFCache tier (as opt-in switch first, then default/setting), #2 budget cap (A/B via env, then default tier), #7 startup prewarm deferral (after probe), #11 component/temp cleanup, #6 agent runtime skeleton (lazy daemon + idle exit) if agent work starts in parallel. Measure each with run-perf/flight.
**Phase 2 — structural (still stock build):** #3 same-site renderer A/B and adoption; #4 idle wakeup trim; #5 battery/Low Power tier; #10 app-inactive idle pass; #6 full agent runtime with session caps/paging/keep-reason/budget integration; #9 decision point: build patched engine if idle/wakeups or hidden-tab behavior justify the ~100 GB build.
**Phase 3 — engine build:** #8/#9 hidden GPU/compositor/autoplay/pump patches; #12 subframe PA cache; re-run all measurements on patched engine; compare to official-app flight baseline.
**Phase 4 — regression & documentation:** unit tests for budget/BFCache policy/keep reasons, E2E pressure/closed-window tests, update `docs/low-ram-engine.md` (new tiers, hardware, measurements), record decisions.

---

## 9. AGENTS.md / repo-rule notes
- Upstream contribution rules (`AGENTS.md`): bug fixes only for upstream PRs; no visible behavior/layout/copy/settings changes, no new features/engine patches/architecture without maintainer request. **This work is the user's fork**, so deliberate behavior changes are fine, but: keep each change as a deliberate, documented decision; do not present them as upstream-ready bug fixes. Engine patch additions upstream require maintainer; the fork can build its own patched engine.
- Keep fork-specific policy switches explicit (env/setting) so defaults can stay upstream-compatible and A/B-able; document in `docs/low-ram-engine.md` and tests.
- `make lint`/`make test` apply; source-text rules in `scripts/lint.py` (comments, spelling, no SwiftUI, etc.). Changes to shared code (models, persistence, startup, sync) → `make test UNIT_ALL=1`.
- On-screen changes need before/after screenshots + video only if behavior moves; test behavior at the lowest layer; don't pin constants/copy unnecessarily.
- Privacy: measurements/report must carry counts/sizes/sites only (flight recorder already enforces this; `mem-sampler.sh` prints sizes/class names only; never page content). Private profile copies only for real-profile measurements; never run against the user's live profile.
- Read-only boundaries honored here: no repo/config edits, no launching/killing the installed app; the only writes are under `/tmp/dew-research/`.

## 10. Open questions / gaps
1. Does a stock-CEF 158.0.7 fork build honor `--process-per-site`, `--renderer-process-limit`, and the GPU eviction features gated on `HiddenGpuEvictExported()`? Needs a build + engine log + process census.
2. Actual stock-fork idle wakeups/CPU vs official patched app (the 9/s baseline is official/patched; the stock fork lacks idle pump/autoplay/GPU patches).
3. What drives the observed 1.08 GB GPU peak and 38 % GPU CPU when 4 pages are loaded? (page content, likely video/canvas; verify with site-level labels/busiest renderer and DevTools/perf; flight `busiest` excludes GPU.)
4. How much does BFCache actually retain on 64 GiB in realistic multi-tab use? (Fly: count renderers / memory after back/forward chains; measure with BFCache on/off and 2/120 vs 6/600.)
5. Main browser-group (204 MB idle/466 MB active) composition: app vs CEF browser process vs the 2 small helpers — `RealProfileMemoryProbe` + `mem-sampler.sh` on a fork build will separate it.
6. History/Lazy Search prewarm cost on the user's real profile size (needs private copy or `--realworld`).
7. Whether the ~1/s browser-group and extension wakeups are reducible without breaking notifications/extension function; which timer (CEF pump, component updater, extension SW, census) dominates.
8. Agent runtime target: which runtime (pi vs dsh vs both), whether multiple sessions share one process, and whether it should be public or in a private hook; how `runningAgents`/`agentThreadIsLive` should feed `SuspensionPolicy` and `PressureRelief`.

---

### Key file/line index
- Engine wrapper policy: `Sources/DewEngine/Internal/DewFeatureSwitches.h:1469-1522`; `Sources/DewEngine/Internal/DewEngineCore.mm:940-1098, 1609-1642, 2138-2190`; `docs/low-ram-engine.md`.
- Patches: `docs/engine-cef-patches/README.md`, `0036`, `0041`, `0042`, `0009`, `0016`, `0022/0044/0047`, `0083`; build `scripts/build-codec-cef.sh:1-6`, `scripts/bootstrap-cef.sh:16-20`, `Config/public-engine`.
- App memory: `Sources/DewCore/Runtime/MemoryPressure.swift:135-249`; `TabRuntime.swift:2101-2126, 2740-2830, 5708-5900`; `AppServices.swift:588-598, 735-810, 936-953`; `Model/PageUnloadDelay.swift`; `Model/Preferences.swift:35-51, 450-490`.
- Diagnostics: `Sources/DewCore/Diagnostics/HealthSample.swift`, `FlightRecorder.swift`; user's data `~/Library/Application Support/Dew/Accounts/19B03955-FB26-4D35-BAC0-44014D1FCF54/Diagnostics/flight.jsonl`; `~/Library/Application Support/Dew/Accounts/Chromium/dew-engine.log`.
- Persistence/search: `Persistence/SessionStore.swift`, `Persistence/HistoryIndex.swift`, `Search/LazySearchIndexCache.swift`, `CommandBar/CommandSystem.swift:346-350`.
- Hindsight: `Sources/DewCore/Hindsight/HindsightTicking.swift`, `HindsightRules.swift`; `Sources/DewApp/Hindsight/HindsightService.swift`.
- Agent plumbing: `Sources/DewApp/App/AppExtras.swift`, `Extras/AppCoreExtras.swift`, `Sources/DewApp/Control/AgentPresence.swift`, `Sources/DewApp/Control/DewCommands+Screen.swift`, `Sources/DewCore/Services/BrowserActions+AgentThreads.swift`, `Sources/DewCore/Control/`.
- Tests/tools: `Sources/DewApp/Testing/Suites/{PerfSuite,RealWorldSuite,HeavySitesPerfSuite,RealProfileMemoryProbe,UIMemoryPressureTests,UIClosedWindowMemoryTests}.swift`; `scripts/{run-perf.sh,mem-sampler.sh,profile-snapshot.sh,ui-perf.sh,dev-app.sh}`; `HACKING.md:40-70, 140-147`; `docs/public-repo.md`.
