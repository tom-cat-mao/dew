# Chromium 158 memory policy on macOS

CEF 158.0.7 uses Chromium 158.0.8127.108. Dew adds its switches in
[DewEngineCore.mm](../Sources/DewEngine/Internal/DewEngineCore.mm) before Chromium
initializes its feature list. CEF and explicit launch overrides win. An
opt-out leaves that group to Chromium and the launch switches. Each memory
switch in the table takes any non-empty value, such as `1`, before launch.
`DEW_ENGINE_NO_158_PERF` retains its existing presence-based behavior.

| Scope | Change | A/B opt-out |
| --- | --- | --- |
| Chromium 158+ | Dew enables `ANGLEPurgeableBufferPool` and `ANGLETrimMemoryOnIdle`, as Chrome 158 does via macOS field trials. They default off in stock Chromium 158. | `DEW_ENGINE_NO_ANGLE_MEMORY_TRIM=1`. The existing `DEW_ENGINE_NO_158_PERF=1` also omits both. |
| Up to 8 GiB | Keep up to two eligible back/forward documents per WebContents for up to 120 seconds. At moderate pressure keep one in both visible and hidden WebContents. Upstream critical pressure limits are both zero. | `DEW_ENGINE_NO_LOW_RAM_BFCACHE=1` |
| Up to 8 GiB | Let Chromium evict its unused spare renderer on memory pressure. The spare still serves normal navigation and Chromium owns its pressure threshold. | `DEW_ENGINE_NO_LOW_RAM_SPARE_RECLAIM=1` |
| Up to 8 GiB with engine patch 0083 | Keep the small PartitionAlloc thread cache in renderers with no main frame. Restore the usual foreground cap when a main frame appears. | `DEW_ENGINE_NO_SUBFRAME_PA_CACHE=1` |

`HeapVectorPromptlyFree` already defaults on in Blink at this revision. It
returns eligible vector backing storage promptly. The Chromium test trial
exercises the disabled variant and the captured Chrome 158 launch had it
enabled. A Speedometer run bundled the disable with seven V8 and Blink enables.
The bundled arm scored 61.90 vs 61.66 for main and 61.69 for main's repeat,
with overlapping ranges across five runs per arm. The ES6 Webpack suite
was 0.7 ms slower in the bundle. The run leaves the individual flag's effect
undetermined. Dew keeps the compiled default. An isolated comparison can
pass `--disable-features=HeapVectorPromptlyFree`.
[Chromium feature default](https://github.com/chromium/chromium/blob/158.0.8127.18/third_party/blink/common/features.cc#L822) ·
[Chrome 158 trial configuration](https://github.com/chromium/chromium/blob/158.0.8127.18/testing/variations/fieldtrial_testing_config.json)

## Which changes need a new engine

**BFCache and spare renderer work on the existing engine.** The exact
feature owners are `BackForwardCacheSize:cache_size/2`,
`BackForwardCacheTimeToLiveControl:time_to_live_seconds/120` and
`BFCachePerformanceManagerPolicy:foreground_cache_size_on_moderate_pressure/1/background_cache_size_on_moderate_pressure/1`.
The hidden limit of one preserves an eligible Back restore when macOS
reports a memory warning. Set `DEW_ENGINE_LOW_RAM_BFCACHE_EVICT_HIDDEN=1`
to try a hidden limit of zero under moderate pressure. Any non-empty value
enables the experiment, and the BFCache opt-out takes precedence.
The base `BackForwardCache` feature controls eligibility. The separate
`foreground_cache_size` parameter limits entries in foreground-priority
renderer processes and stays at its default zero, which skips that
additional limit. The pressure parameters use WebContents visibility.
The TTL override applies to ordinary and eligible `no-store` entries.
Chromium still skips immediate pressure eviction during a pending
navigation. `KillSpareRenderOnMemoryPressure` is a separate upstream
feature that acts on Chromium's unused spare process.
[Size, TTL and pruning](https://github.com/chromium/chromium/blob/158.0.8127.18/content/browser/back_forward_cache/back_forward_cache_impl.cc) ·
[Spare-renderer policy](https://github.com/chromium/chromium/blob/158.0.8127.18/content/browser/renderer_host/spare_render_process_host_manager_impl.cc)

**The subframe cache needs patch 0083 for reliable behavior.** Stock 158
recognizes `LowerPAMemoryLimitForNonMainRenderers`. Its task-runner setup
initially grows the cache in every renderer. The feature only stops
`OnForegrounded` from restoring that cap when there is no main frame.
A renderer that starts foregrounded can keep the large cap. A renderer
that acquires a main frame without a priority transition can keep the
small cap. Patch 0083 starts small under the same feature and
updates the cap on the first or last main frame and on priority changes.
It uses Chromium's existing main-frame count, including the stock
classification of fenced-frame roots.
Dew enables the feature automatically when the engine exports
`dew_subframe_pa_cache_v1`. The allocator's small cap is its existing
backgrounded-renderer cap. Site Isolation remains enabled.
[Stock allocator path](https://github.com/chromium/chromium/blob/158.0.8127.18/base/allocator/partition_alloc_support.cc#L1447) ·
[Renderer priority transitions](https://github.com/chromium/chromium/blob/158.0.8127.18/content/renderer/render_thread_impl.cc#L1260) ·
[Patch 0083](engine-cef-patches/0083-bound-subframe-renderer-thread-cache.patch)

## Measurements needed on the 8 GiB M3

1. Compare each opt-out independently, in both run orders, using fresh
   profiles and the same CEF build per pair. Capture physical footprint by
   process and swap-outs at 1, 3, 5 and 8 tabs. Keep Site Isolation on.
2. For 0083, verify the small cap in a foreground process with a cross-site
   iframe and the normal cap after top-level navigation reuses that process.
   Cover last-main-frame removal, foreground/background and the feature-off
   control. Compare allocator bytes and Speedometer 3.1 with the same fixture.
3. For BFCache, navigate across sites and traverse back/forward immediately,
   after 120 seconds and after moderate pressure with visible and hidden
   pages. Compare the two hidden limits using the experiment switch.
   Record `pageshow.persisted`, restore latency, memory and renderer
   exits. Confirm Chromium drops an idle spare under pressure and can make a
   replacement once pressure clears. Measure warm tab switches and active
   page responsiveness on the M3 and a higher-RAM control.

The earlier 24 GiB sandbox run observed 5.7–5.9 MiB of total PartitionAlloc
memory in each small renderer and an approximately 11 MiB spare. Total
allocator memory includes live allocations. The low-RAM policy's savings
and Speedometer tradeoffs need matched runs on target hardware.

## App-level resource management (R1/R2)

Settings › Advanced › **Memory profile** offers `Automatic`, `Low memory`, `Balanced` and `Unrestricted`. `Automatic`
keeps the system-derived policy above (the 8 GB low-memory policy, otherwise a third of the Mac's memory, the 12-hour
`Unload after` default and the existing pressure/automatic-suspension behavior). Explicit profiles derive their own app
budget, first check, unload cap, recent-page count, per-window gating, idle window suspension and startup deferral from
the Mac's physical memory, and apply to already-open windows when changed (`ResourceProfileCenter` and
`ResourcePolicy`).

- **Pressure sampling** (`MemoryPressureMonitor`): the periodic app-budget check supports `enterFraction`,
  `exitFraction`, `deadbandBytes`, `minimumSamples`, `exitSamples`, `cooldown` and `sampleInterval`. `Automatic` uses
  the legacy single-sample, no-cooldown settings; explicit profiles add a deadband and cooldown. macOS warning and
  critical events still pass straight through. A/B: `DEW_MEMORY_PROFILE` (`automatic`, `low-memory`, `balanced`,
  `unrestricted`), `DEW_MEMORY_HYSTERESIS_MIB`, `DEW_MEMORY_SAMPLE_SECONDS`.
- **Budget gating and protections** (`MemoryBudgetGate`, `SuspensionPolicy`): explicit memory-saving profiles gate the
  app-budget pressure, suspension, closed-window and idle-window discard paths on the app budget or the page's window
  share. macOS memory warnings and critical pressure bypass explicit app budgets. Visible (including visible non-key
  windows), playing audio/video, audible, recording, agent-active (including live local-agent-owned pages between tool
  calls), edited, popup, download, PiP and keep-loaded pages stay under the existing protections, re-checked before each
  automatic free. Skipped idle-window work retries when conditions change, and closed-window work denied by the budget
  gate waits for a footprint/gate change instead of waking repeatedly.
- **Idle window suspension** (`IdleSuspensionController`): idle, nonessential windows free their hidden pages through
  the existing suspension path after the profile's threshold; input, window showing, app activation, media, recording
  and agent activity resume immediately. Process suspension (SIGSTOP/SIGCONT) is disabled in production: no process is
  registered or signaled, and Chromium's helpers stay under Chromium's process model. A/B:
  `DEW_IDLE_SUSPENSION_SECONDS`.
- **Startup**: nonessential work (history index/prewarm, flight-recorder load) waits the profile's startup deferral
  after the first frame; restored-tab and cold-launch external-link gates use the same first-page wait budget (0.45 s
  by default). A/B: `DEW_STARTUP_DEFER_MS`, `DEW_FIRST_PAGE_WAIT_MS`.
- **Renderer sharing** (`RendererSharingPolicy`): renderer sharing is disabled by default in every profile, including
  `Low memory` and `Balanced`; production keeps Chromium's process-per-site-instance model. Chromium's
  `--process-per-site` is launch-wide on stock CEF and cannot enforce per-page exclusions for visible, audible,
  private, agent-active or otherwise critical pages. `RendererSharingPolicy.plan` is only an advisory classification,
  not an enforcement guarantee. An explicit A/B-only opt-in `DEW_RENDERER_SHARING=1` launches the experimental arm;
  `DEW_ENGINE_NO_RENDERER_SHARING=1` forces it off, and `DEW_RENDERER_CRITICAL_ORIGINS` can add origin-wide
  `--isolate-origins` entries for that A/B arm.

P4 remains the engine work: build/switch the patched or hybrid engine, re-evaluate BFCache/GPU/idle-pump/autoplay/
extension-lease/page-discard patch tuning against these app-level defaults, add engine-enforced per-page renderer-sharing
exclusions if that A/B arm is ever productionized, and measure the stock vs patched profiles on the target hardware.
Stock CEF still lacks page discard in place, so freeing a page with back/forward history closes its browser, as
documented above.
