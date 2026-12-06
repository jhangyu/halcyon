# INVARIANTS

Behaviours verified by the user that must hold across campaigns. Deleting or weakening any entry requires the user's
written ruling first (`.claude/CLAUDE.md` 不變條件與裁決). A commit that removes a capability must cite the ruling entry here.

Ruling source for the entries below: `docs/logs/2026-10-04/memreclaim-spec.md` §9 (OQ-1 "RULED 2026-10-04 (OQ-1 resolution)").

## INV-1 Windows idle and folder-switch memory falls

- **行為**: On Windows, resident memory (Task Manager) falls after the decode pool's quiescent idle shrink and after a
  folder switch. Reference: v1.0.17 idle ~600–800 MB; v1.0.18 regressed to ~1.2 GB when the working-set trim was deleted
  (`577191b`) and replaced by a no-op heap call.
- **適用平台**: Windows (first-class). Same contract on the other platforms per INV-2.
- **驗證方式**: (a) ceyx `native/tests/test_idle_funnel` bytes-measured cases F7/F9/F10 on the Windows host (reads
  `WorkingSetSize`, not `PrivateUsage`), run by ceyx `python3 native/tests/run_tests.py --group memory` (prepush step `test-group-memory`, case line `[CASE memory:test_idle_funnel]`); (b) final acceptance of the 600–800 MB
  figure = the **user's own Task Manager reading** (agents never measure app UI/RSS).
- **對應測試名**: `F7_idle_slot_free_returns_process_memory`, `F12_first_decode_memory_returned_after_idle`,
  `F11_decode_memory_returned_after_idle`, `F9_allocator_trim_returns_free_pages`,
  `F10_cold_pages_handoff` (ceyx `native/tests/test_idle_funnel.cpp`); Halcyon `app_state_native_reclaim_test.dart`
  (`loadFolder requests one native reclaim per folder switch`). Landed in ceyx v0.1.33 / Halcyon v1.0.19.
- **裁決出處**: v1.0.9 onward user-verified; ruling 2026-09-12 (win-parity: supplement equivalent, do not delete);
  ruling 2026-10-04 OQ-1, `memreclaim-spec.md` §9.

## INV-2 Unified two-layer idle reclaim on all platforms

- **行為**: Every idle-funnel pass (`ceyx_native_idle_shrink`) runs, in this order on every platform:
  **Layer A** — return memory the app no longer needs (the pool frees every idle slot before the pass, shared pool idle
  floor 0; 4b allocator free pages; step 3 native device memory); **Layer B (step 5)** — hand cold live pages to the OS,
  content preserved. The idle-slot page discard (former step 4a) is deleted: it only ever received an empty slot list
  once the idle floor became 0 (user ruling 2026-10-25: deletion allowed once the return is measured on every platform,
  including Windows).
  Bindings — A: macOS `malloc_zone_pressure_relief`; Windows `HeapSetInformation(HeapOptimizeResources)`; Linux
  `malloc_trim`; Android `M_PURGE_ALL`→`M_PURGE`. B: Windows `SetProcessWorkingSetSize(-1,-1)`; Linux/Android
  `madvise(MADV_PAGEOUT)` on private rw non-exec anonymous ranges (kernel ≥ 5.4, needs swap/zram). `HeapCompact` is never
  used (documented production no-op).
  Trigger: after every completed quiescent pool shrink (debounced), plus folder switch via a pending request that fires
  after ≥ 1 s decode quiescence, is cancelled by any decode, and respects the grow lockout. Never synchronous, never
  zero-delay, never armed by navigation/user idleness.
  **Approved platform exceptions (technically unreachable, user-approved 2026-10-04):** (i) macOS step 5 =
  `unavailable` (no app-callable API: `MADV_PAGEOUT` "internal only"/ENOTSUP, `VM_BEHAVIOR_PAGEOUT` "development only";
  Activity Monitor counts compressed pages anyway); (ii) Android API 21–27 step 4b = `unavailable` (OQ-5;
  API 28+ runs the full reclaim).
- **適用平台**: macOS, Windows, Linux, Android (iOS/Web ship no ceyx native library — N/A).
- **驗證方式**: ceyx `run_tests.py --group memory` (prepush step `test-group-memory`) on macOS + Windows hosts; one docker run (Linux, with swap) and one adb
  run (Android) per OQ-6 — if F10/G5 is red there the implementer stops and reports. Perf-regression gates G1–G5
  (cadence/thrash, slot re-fault ≤ 1.5×, first-decode-after-idle ≤ +15 ms, reclaim-call caller-thread p95 ≤ 8 ms,
  cold-page re-access ≤ 2.0×). Remote CI only checks that the `ceyx_native_idle_shrink` export symbol exists.
- **對應測試名**: `F7_idle_slot_free_returns_process_memory`, `F12_first_decode_memory_returned_after_idle`,
  `F11_decode_memory_returned_after_idle`, `F9_allocator_trim_returns_free_pages`, `F10_cold_pages_handoff`,
  `G5_cold_page_reaccess_cost` (ceyx `native/tests/test_idle_funnel.cpp`); `G4_reclaim_call_duration` moved out of the suite into the
  perf tool `idle_funnel_perf` (ceyx `native/tools/perf/idle_funnel_perf.cpp`) by user ruling R15 2026-10-24
  (`TEST_SUITE_90S_CONTRACT.md`), run with `cmake --build native/build --target idle_funnel_perf && ./native/build/idle_funnel_perf`;
  `plugin/test/reclaim_cadence_test.dart` (G1), `plugin/test/reclaim_request_test.dart`. Landed in ceyx v0.1.33 / Halcyon
  v1.0.19.
- **裁決出處**: `memreclaim-spec.md` §9 OQ-1 "RULED 2026-10-04 (OQ-1 resolution)" items 1–4 (Windows binding of item 6 is
  a lead decision, not a user ruling), OQ-2 (trigger conditions), OQ-5 (Android API 21–27), OQ-6 (verification vehicle).

## INV-3 Reclaim effects are accepted by measured bytes, never by call counts

- **行為**: A reclaim capability counts as landed on a platform only when a run on that platform measures the resident
  figure dropping by the pre-registered amount (and, for step 5, content intact on re-read). Call counters, symbol
  existence, or "compiles" prove wiring only and are never an acceptance basis. Each case must be shown red (mutation in a
  scratch worktree) before it counts; no SKIP — an unobservable precondition is a FAIL.
- **適用平台**: all platforms with a ceyx native library.
- **驗證方式**: `test_idle_funnel` self-measures its own process (Windows `WorkingSetSize`, Apple `phys_footprint`,
  Linux/Android `VmRSS`, which also counts a Vulkan slot mapping) against fixed thresholds; the GPU drivers on macOS
  and Mali finish returning freed GPU-touched memory 1-2 s after the free, so the return is read by one shared helper
  that re-reads at doubling intervals up to 3 s (user ruling 2026-10-25, option b); `F9_allocator_trim_returns_free_pages`
  applies one rule on every platform, with no recorded platform exception: after the idle pass the freed malloc memory is back,
  reading <= base + pinned blocks + 8 MiB (user ruling 2026-10-25, F9 option a); per-host red-proof artifact
  `memreclaim-redproof-<host>.txt` contains `F7_idle_slot_free_returns_process_memory -> FAIL`,
  `F12_first_decode_memory_returned_after_idle -> FAIL`, `F9_allocator_trim_returns_free_pages -> FAIL`,
  `F10_cold_pages_handoff -> FAIL` and `[CASE memory:test_idle_funnel] rc=<non-zero>` in the `run_tests.py --group memory` output.
- **對應測試名**: `F7_idle_slot_free_returns_process_memory`, `F12_first_decode_memory_returned_after_idle`,
  `F11_decode_memory_returned_after_idle`, `F9_allocator_trim_returns_free_pages`, `F10_cold_pages_handoff` (+ red-proof procedure `memreclaim-spec.md` §5.1).
- **裁決出處**: `.claude/CLAUDE.md` 多平台實作鐵律「以實測為準」; ruling 2026-10-04 OQ-1 / OQ-3 (headless test binary may
  read its own resident memory), `memreclaim-spec.md` §5 and §9.

## INV-4 Single decoded tier: full resolution only, band −1..+2, budget 422 MiB accepted

- **行為**: Exactly one decoded-pixels tier in `ImageCache`: full resolution decoded from the retained full-size payload
  (queue 3), over the band {cur−1 .. cur+2} (4 slots, main included). The main image without a payload is shown by
  queue 1's screen output (INV-10) until it changes. No viewport/window-resolution tier may return. The
  resulting image-cache budget increase 382 → 422 MiB (3×(96+19.4)MB → 4×96MB working set, ×1.15) is explicitly accepted
  by the user: "多這個41mb記憶體佔用沒問題，至少換到的是有用的東西" (2026-10-04). Budget 422 MiB unchanged. This increase must still not break
  INV-1 (Windows idle/folder-switch memory drops): the tier-removal implementer must state INV-1 impact in the Phase 2
  review, and any later change claiming INV-1 regression traces back here.
  User ruling 2026-10-04 (P-4): minimum target RAM is 4 GiB; the budget is the derived band need (422 MiB at 24 MP) on
  every machine, with NO machine-memory ceiling and NO floor. Pinned by TC-1482 (`retention_test.dart`).
  Thumbnail term removed (1.6 MiB, budget one MiB lower), user-approved 2026-12-06: decoded thumbnails no longer enter the image cache.
- **適用平台**: all (pure Dart pipeline; same path everywhere).
- **驗證方式**: `flutter test test/services/image_pipeline/full_res_band_test.dart` (band coverage, slot count 4, budget
  formula); grep `lib/` for `tierOne|kWindowResolutionImageByteCost` → zero hits.
- **對應測試名**: TC-1461..TC-1465 (`full_res_band_test.dart`), TC-1460 double-skip regression (`full_res_convergence_test.dart`), `queue 3 display resolves the payload into ImageCache and reports ready` (`full_size_display_test.dart`).
- **裁決出處**: user rulings 2026-10-04 (this session): "1->拔掉視窗解析度 全解析度窗改-1~+2" and the 41 MiB acceptance
  quoted above; contract `docs/logs/2026-10-04/viewport-tier-removal-contract.md`.

## INV-5 MRW / Minolta support is removed permanently

- **行為**: The MRW (Minolta) format does not exist anywhere in the codebase: no extension, registry entry, parser, test
  or doc. It must not be reintroduced. The browse-only RAW set is `{.cr2, .iiq}`.
- **適用平台**: all.
- **驗證方式**: `grep -riE "mrw|minolta" lib test` returns zero hits (contract AC4); `flutter analyze` = 0 issues.
- **對應測試名**: TC-1481 `.mrw (Minolta) is not a known extension anywhere (INV-5)`
  (`test/models/supported_photo_formats_test.dart`).
- **裁決出處**: user ruling R2 in `docs/logs/2026-10-04/preview-extraction-contract.md`: "MRW format is deleted from the
  entire codebase, no traces (code, registry, tests, docs), per unreleased-dev no-compat policy." Removal commit `027600a`
  cites this entry.

## INV-6 Full-size embedded JPEG is accepted only at ≥ 90% of sensor extent; extraction stays pure Dart

- **行為**: A full-size request (`longEdge == null`) accepts an embedded JPEG only when its longest side is
  ≥ 0.90 × sensor extent (`cropMax`). The rule is not relaxed to viewport-fill; a smaller JPEG falls back to RAW decode.
  Preview requests (explicit floor) are unaffected. The sensor extent comes from a format-generic baseline (not DNG-only
  tag 0xC620), and RAF/X3F containers are parsed in pure Dart; no native extraction is introduced.
- **適用平台**: all (same Dart code path).
- **驗證方式**: `flutter test test/services/image_pipeline/raw_container_extractor_test.dart`; code constant
  `0.90 * cropMax` at `lib/services/image_pipeline/dng_embedded_jpeg_extractor.dart:622` and `:1258`.
- **對應測試名**: `JPEG under 90% of the raw extent is still rejected for full-size`,
  `finds the JPEG section; full-size accepts at >=90% of raw extent` (X3F), `NEF-like TIFF without DefaultCropSize:
  full-size selects the JPEG` (all in `raw_container_extractor_test.dart`).
- **裁決出處**: user ruling R1 in `docs/logs/2026-10-04/preview-extraction-contract.md`: "Size threshold stays rule (a) —
  full-size requests accept an embedded JPEG only at ≥90% of sensor extent. Do NOT relax to viewport-fill."

## INV-7 `ceyx_debug_idle_funnel_counters` is called with 10 out-pointers (cross-reference)

- **行為**: Halcyon's two callers pass all 10 out-pointers the native signature expects (it gained
  `cold_handoff_ran/unavailable/refused`); passing fewer makes native write through garbage.
- **適用平台**: all platforms with the ceyx native library (callers: `lib/perf/perf_driver.dart`,
  `tools/memgate/memgate.py`).
- **驗證方式**: code review of the two call sites (fix commit `d5bf7ec`).
- **對應測試名**: none — code review of the two call sites.
- **裁決出處**: Task 6 ruling R4 (2026-10-04), held in the ceyx repo's `INVARIANTS.md` (R4).

## INV-8 Default decode lane width is 2

- **行為**: The width of queue 2 (decode of non-main photos) is `kDefaultDecodeLaneWidth` = 2, range 1..8.
  The constant is in `lib/services/image_pipeline/retention_policy.dart:150`. Queue 1 (main image) has
  width 1. At most width + 1 original decodes run at once. The earlier contract wording "unconfigured default is 4" (2026-09-05) is superseded and must not be reinstated.
- **適用平台**: all (same Dart constant everywhere).
- **驗證方式**: `flutter test test/services/image_pipeline/retention_test.dart`.
- **對應測試名**: TC-347 `decode lane width has a fixed 1..8 range, no CPU/memory-derived ceiling` (`retention_test.dart`).
- **裁決出處**: user ruling 2026-10-23 (R1).

## INV-9 A capped export sizes its embedded-preview need by the export long edge

- **行為**: When the export long edge is capped (not `kOriginalExportLongEdge`), `exportBytesFor`
  (`lib/services/library/photo_export_service.dart`) asks for the SMALLEST embedded JPEG preview whose long edge is
  ≥ the export long edge, and the largest one when none reaches it. The acceptance floor is the export long edge itself,
  not the fixed 2800 preview target: a 2048–2799 px preview serves a 2048 export, and a preview below a larger export
  edge falls back to RAW decode. "Original" exports keep the full-size request (INV-6). Viewer and preload callers are unchanged.
- **適用平台**: all (same Dart code path).
- **驗證方式**: `flutter test test/services/image_pipeline/dart_image_loader_test.dart test/services/library/`.
- **對應測試名**: `selectSmallestReachingTarget picks the smallest preview that reaches the target`
  (`dart_image_loader_test.dart:354`).
- **裁決出處**: user ruling 2026-10-23 (export preview floor = export long edge), commit `9e0fca5`.

## INV-10 Full-resolution RAW decodes go into the native GPU display surface

- **行為**: The GPU display surface shows only the main image, and only while that image has no full-size payload:
  queue 1 decodes the RAW file into the one surface first, then decodes it again into memory for the payload. The
  surface is the native display surface of the ceyx plugin. Every other display (main image with a payload, swipe neighbours, band) comes from
  the full-size payload (queue 3). Non-RAW formats use their own decoder for queue 1's screen step and may use
  `decodeImageFromPixels` (`decoded_rgba_image_provider.dart`). Never `decodeImageFromPixels` on a RAW decode path.
- **適用平台**: all platforms with the ceyx native library.
- **驗證方式**: grep `lib/` for `decodeImageFromPixels` finds code hits only in `decoded_rgba_image_provider.dart` (the
  non-RAW path), never on a RAW decode path (the other hits are comments); one `CeyxDisplaySurface.create` call site in
  `lib/`; flutter analyze = 0 issues.
- **對應測試名**: `queue 1 encoded bitstream reads the bytes once and gives the same object to the screen and to the encoder`, `queue 1 bitmap or still shows an image output and builds the payload with the full decoder` (`original_decode_jobs_test.dart`); `main without payload goes to queue 1, a window photo to queue 2` (`queue_routing_test.dart`).
- **裁決出處**: user ruling 2026-10-23 (D9): RAW full-resolution viewer decodes move to the native GPU display surface.
  Amended by user ruling 2026-10-25 (option a): the invariant matches the code and README.md:803, so non-RAW formats stay
  on the pure-Dart path with `decodeImageFromPixels` at full resolution. Amended by user ruling 2026-12-06: the display
  range shrinks from 4 photos to the main image only (queue 1 screen output).

## INV-11 Decode device option and effective parallelism are shown to the user

- **行為**: Settings expose a user-facing GPU device option (default: the integrated GPU on machines with an integrated
  and a discrete GPU). Decodes queue for free VRAM; the settings UI shows the effective (VRAM-limited) parallelism next to
  the user's own lane setting. The user's setting itself stays unclamped (INV-8 range 1..8 holds).
- **適用平台**: the decode parallelism display applies to all; the GPU device option applies to Windows and Linux only.
  macOS and Android hide the option because each has one GPU, so there is nothing to choose
  (`lib/services/platform/gpu_choice_channel.dart` `supported`).
- **驗證方式**: user review of the settings UI on a dual-GPU machine.
- **對應測試名**: none — user visual review.
- **裁決出處**: user rulings 2026-10-23 (D2 "Default to the integrated GPU; add a user-facing device option." and D3);
  user ruling 2026-12-04 (G2): the GPU device option is shown on Windows and Linux only.

## INV-12 Single test entry within 40 s

- **行為**: `python3 scripts/run_tests.py` with no arguments is the only test entry and finishes in under 40 s with zero
  failures. It exits non-zero when the total or any single test exceeds its limit (slowest cases listed), fails on
  fixed-delay wait words in the test directories, and prints the skip count. No flag, environment switch or default
  skips tests to meet the budget. The idle-funnel wiring test stays. Polling tests use a production completion signal and an
  injectable clock for the debounce. `tools/perf/capture_perf.py` and `tools/perf/analyze_perf.py` are spare perf tools kept outside
  the suite. Test Python requirements are a tracked file and the entry fails fast naming a missing module.
- **適用平台**: all.
- **驗證方式**: run the entry; the last lines carry total time and skip count.
- **對應測試名**: the entry itself (`scripts/run_tests.py`).
- **裁決出處**: user rulings 2026-10-24 R2, R3, R4, R6, R7b, R8 and amendment A7 in `docs/logs/2026-10-24/TEST_SUITE_90S_CONTRACT.md`.

## INV-13 Test time limits are fixed and never extended

- **行為**: `scripts/run_tests.py` totals at most 40 s (`SUITE_BUDGET_S`, `scripts/run_tests.py:93`) and each test at most 1 s
  (`PER_TEST_LIMIT_S`, `:94`). Ceyx's entry stays at 90 s total and 1 s per case (ceyx `INVARIANTS.md`); any standalone gate
  run takes at most 150 s. The limits are never raised and no extension is requested. Every app operation finishes within
  500 ms, so a slow test means a root cause in production code or in the test, to be found and fixed. The 1 s is the test
  allowance over the 500 ms app figure and is a hard deadline for every individual check: a check over 1 s is by definition
  a defect in the code (production or test) to fix, never a limit to raise. In a multi-check case with a recorded case
  limit, the case total is a ceiling that only goes down and each check inside it is still bound by 1 s.
- **適用平台**: all.
- **驗證方式**: the entry's own budget enforcement (non-zero exit over a limit).
- **對應測試名**: the entry itself (`scripts/run_tests.py`).
- **裁決出處**: user ruling 2026-10-24: "本app所有操作都能在500ms內完成 ... 禁止再詢問能不能延長".

## INV-14 Android minimum API is 29

- **行為**: The Android build declares `minSdk = 29` (`android/app/build.gradle.kts`). Flutter renders with Impeller/Vulkan only
  from API 29 (engine `flutter_main.cc` `kMinimumAndroidApiLevelForImpeller = 29`), and the GPU display path uses an
  `ImageReader` usage argument, which is API 29. The ceyx plugin declares the same floor, so a lower app value fails the
  manifest merge.
- **適用平台**: Android.
- **驗證方式**: `flutter build apk` succeeds; grep `minSdk` in `android/app/build.gradle.kts` finds 29.
- **對應測試名**: none — build and grep.
- **裁決出處**: user rulings 2026-10-25: "把android 最低版本調到api 28, 這樣應該挨可以支援GPU 硬體緩衝區顯示需要, 記入invairants.md",
  then "如果Flutter 在 API 29 以上才用 Vulkan 繪圖, 那就改成api 29".

## INV-15 The full-resolution viewer renders RGBA8, not yuv420

- **行為**: The full-resolution viewer renders RGBA8 into the native GPU display surface on every platform; only buffer
  decodes use yuv420 (`kHalcyonDecodeOutputFormat = CeyxOutputFormat.yuv420`,
  `lib/services/image_pipeline/dng_decode_service.dart:16`). Verified qualification (Flutter 3.44.6 SDK and engine
  header docs): Dart image APIs accept no YUV (`dart:ui` `PixelFormat` = rgba8888, bgra8888, rgbaFloat32, rFloat32);
  Windows texture API accepts only RGBA8888/BGRA8888; Linux accepts only GL_RGBA8 ("Flutter only accepts textures in
  GL_RGBA8 format"); Android `pushImage` documents no pixel format; macOS `FlutterTexture` also accepts
  `kCVPixelFormatType_420YpCbCr8BiPlanar*` (NV12). RGBA8 is the one format every platform accepts. Ceyx side:
  `native/src/pipeline/decode_into_display_surface.cpp:80` and Ceyx `INVARIANTS.md` section "Rulings 2026-10-25 (viewer
  pixel format)".
- **適用平台**: all.
- **驗證方式**: grep `kHalcyonDecodeOutputFormat` (yuv420, buffer decodes only); the viewer path is the display surface
  (RGBA8) in the Ceyx plugin.
- **對應測試名**: none — grep.
- **裁決出處**: user statement 2026-10-25 (the full-resolution viewer outputs RGBA8, not yuv420, because Dart/Flutter only
  supports RGB8) plus the doc evidence above.

## INV-16 iOS is not a release target and has no native decoder

- **行為**: iOS is built only on request (`--no-codesign`) and ships no ceyx native library, so none of the native-decoder
  invariants (INV-2, INV-3, INV-10) apply to it. No iOS decoder port exists, and the code is not changed for it.
- **適用平台**: iOS.
- **驗證方式**: grep `scripts/build_apps.py`: the `ios` target help says "not a release target" (`:143`), and the comment at `:160`
  says a target absent from `NATIVE_SPECS` (web, ios, linux) has no native decoder; `NATIVE_SPECS` has no `ios` entry.
- **對應測試名**: none — grep.
- **裁決出處**: user ruling 2026-11-14 (release train v0.1.35 / v1.0.22, ruling 6): iOS is not a release target and has no native decoder.

## INV-17 No UI operation without an explicit user request

- **行為**: No agent or tool operates Halcyon's or any other user interface without an explicit request from the user: no keystroke or mouse injection (osascript / System Events, cliclick, xdotool, SendInput, adb input), no driving the app's windows, and no screenshots of the user's desktop. UI steps are done by the user; agents prepare launchers, logs and dumps and read them afterwards.
- **適用平台**: every machine the agents reach (macOS workstation, Windows test machines, Android devices).
- **驗證方式**: review of worker prompts and transcripts; UI input sent without a user request is reported to the user at once with the exact keys, text and times.
- **對應測試名**: none (agent conduct rule).
- **裁決出處**: user ruling 2026-11-24 「如果沒有user明確要求，禁止對ui介面進行操作」.

## INV-18 Flutter is pinned to the commit with the Windows ANGLE crash fix

Background: on Windows the Flutter engine raster thread presents through ANGLE (D3D11) while the IO thread uploads
images into the same D3D11 context without a shared lock; Halcyon then crashes in the Intel or AMD driver
(flutter/flutter#196618). The engine fix enables D3D11 multithread protection (flutter/flutter PR #196991). No tagged
release contains it yet.

- **行為**: Every Halcyon build uses Flutter framework commit `585c4cfb06f0a5de26f31c5ae57ffca3a2146a25` (branch
  `flutter-3.50-candidate.0`, engine `243fd893673d44defeb76ee3f6d310a5f386b419`). CI installs it from git: the three
  `subosito/flutter-action` steps (`ci.yml` verify and build, `release.yml` release) use `channel: 'master'` with
  `flutter-version: <commit>`, and the linux-arm leg runs `scripts/ci/install_flutter.py --ref <commit>`
  (`scripts/ci/targets.py`). `prepush` toolchain step and `test_policy.py` keep all sites equal. When Flutter 3.50.2
  is tagged, every site moves to 3.50.2 on `stable` (ruling D1). The SDK on each development machine (macOS
  `~/project/flutter`, Windows `C:\tools\flutter`) is moved to the pinned commit in place, with no second SDK copy
  beside it (ruling K1). The Ceyx plugin's Flutter floor is `>=3.51.0-1.0.pre-50`, the version string the pinned
  commit reports; it moves again with 3.50.2 (rulings D5, F1).
- **適用平台**: all; the crash fix itself is Windows engine code.
- **驗證方式**: `flutter --version` reports framework revision 585c4cfb06 and engine revision 243fd89367 on the Mac
  and on win-arc; a stress app on win-arc crashed 3 of 5 runs in `igd10umt64xe.DLL` before the pin and exited 0 in
  12 of 12 runs (1440 s) after it; the user's 10-minute Halcyon run on the pinned build had zero crash events and zero
  dumps; `python3 scripts/ci.py prepush` RC=0 on the pin commit. Evidence (ceyx working tree, gitignored):
  `docs/logs/2026-12-04/fix-a-evidence.md`, `docs/logs/2026-12-04/pin-evidence.md`.
- **對應測試名**: `TestWorkflowPinnedLiteralsAgree`, `TestFlutterGitRefMatchesWorkflows` (`scripts/ci/tests/test_policy.py`)
  keep the pin sites equal; the crash checks are one-time runs.
- **裁決出處**: user rulings 2026-12-04 D1 (pin the candidate commit now, 3.50.2 when tagged), K1 (install in place),
  D5 and F1 (plugin floor); contract `docs/logs/2026-12-04/windows-angle-crash-contract.md` (ceyx).

## INV-19 Residual ANGLE SwapChain11 race is a known limitation

- **行為**: A remaining ANGLE `SwapChain11` state race (ANGLE state touched by Present without the ANGLE global lock) is
  accepted until upstream flutter/flutter#197238 ships the ANGLE-fork lock; then the pin moves to the Flutter release
  that contains it and the Windows stress check is run again.
- **適用平台**: Windows.
- **驗證方式**: track flutter/flutter#197238; rerun the stress protocol of `docs/logs/2026-12-04/fix-a-evidence.md` (ceyx).
- **對應測試名**: none.
- **裁決出處**: user ruling 2026-12-04 D2.

## INV-20 Stress-test window app on win-arc is allowed

- **行為**: An agent may start a stress-test window app on the Windows test machine win-arc (it opens a window; no
  keystroke, mouse or other input is sent). This is the one explicit user request under INV-17; every other UI step
  stays with the user.
- **適用平台**: the Windows test machine win-arc.
- **驗證方式**: worker prompts and transcripts; runs are started by a one-shot scheduled task
  (`docs/logs/2026-12-04/fix-a-evidence.md` A3, ceyx).
- **對應測試名**: none (agent conduct rule).
- **裁決出處**: user ruling 2026-12-04 D4.

## INV-21 The sidebar CPU thumbnail experiment is dropped

- **行為**: The sidebar CPU thumbnail experiment (branch `sidebar-cpu-thumbnail`: `sidebarCacheBytes` decoded on the CPU,
  and the Ceyx CPU JPEG entry point with its still-decode refactor) is dropped entirely; nothing of it, the refactor
  included, is ported to main. It does not fix the ANGLE crash. This replaces ruling D3, which kept the Ceyx refactor.
- **適用平台**: all.
- **驗證方式**: `git branch -a` shows no `sidebar-cpu` branch in either repository.
- **對應測試名**: none.
- **裁決出處**: user ruling 2026-12-04 K2.

## INV-22 macOS apps start with MallocLargeCache=0 (idle memory return on macOS 27)

- **行為**: On macOS 27 the system allocator (xzone malloc) keeps freed blocks of 128 KiB and more in a deferred-reclaim
  cache, and the Ceyx idle funnel's `malloc_zone_pressure_relief` returns 0. Halcyon therefore starts with the
  environment variable `MallocLargeCache=0` (`macos/Runner/Info.plist` `LSEnvironment`), so `free()` returns those
  pages to the OS at once and idle memory comes back down. Same setting as the Ceyx app and the Ceyx test entry.
  Decode speed with the variable is unchanged within noise.
- **適用平台**: macOS.
- **驗證方式**: `ps -wwE` of the app started by `open` shows `MallocLargeCache=0`; Ceyx
  `python3 native/tests/run_tests.py --group memory` RC=0 (`docs/logs/2026-12-04/f12-evidence.md` Round 3, ceyx).
- **對應測試名**: Ceyx `IdleFunnel F9_allocator_trim_returns_free_pages`, `IdleFunnel F12_first_decode_memory_returned_after_idle`.
- **裁決出處**: user ruling 2026-12-04 G4.

## INV-23 The Windows file-association generator stays and runs on plain Dart

- **行為**: `scripts/gen_windows_associations.dart` and its Windows build step are kept. The tool runs with plain
  `dart run` (no Flutter engine). It reads the supported extensions from `package:ceyx/supported_formats.dart`
  (via `lib/models/supported_photo_formats.dart`), never from `package:ceyx/ceyx.dart`, which is Flutter-only.
- **適用平台**: all (the generated `.reg` is consumed on Windows; the tool runs on every build host).
- **驗證方式**: `dart run scripts/gen_windows_associations.dart` RC=0 on macOS; the build step "Build windows (release)" in CI.
- **對應測試名**: the INV-24 guard (no dedicated unit test).
- **裁決出處**: user ruling 2026-12-05 R2.

## INV-24 No `scripts/**/*.dart` tool reaches dart:ui or Flutter

- **行為**: The import closure of every tracked `scripts/**/*.dart` tool (outside `scripts/tmp/`, all conditional
  branches followed) contains no `dart:ui`, `package:flutter*` or `package:sky_engine`. `python3 scripts/run_tests.py`
  fails before any group, printing the import chain, when a tool reaches one.
- **適用平台**: all (the check runs on every platform).
- **驗證方式**: `python3 scripts/run_tests.py` pre-group check `flutter_reach_violations`; red on a tree where the
  closure reaches Flutter, green otherwise.
- **對應測試名**: `flutter_reach_violations` pre-group check in `scripts/run_tests.py`.
- **裁決出處**: user ruling 2026-12-05 R4 (Halcyon part).

## INV-25 Sidebar thumbnails that leave the window stay in a 64 MiB retention area

- **行為**: Sidebar thumbnails inside the visible range ±20 photos are always kept. Thumbnails that leave that window
  stay in a retention area capped at 64 MiB (`kSidebarThumbnailRetentionAreaByteBudget`), evicted
  farthest from the current photo first; scrolling back to a retained thumbnail does no file re-read and no re-derive. Retained
  thumbnails never keep a full-size payload alive (the payload retention set counts only the window). A folder switch
  clears it. Decoded thumbnails never enter Flutter's image cache; they exist only while a thumbnail is on screen. This supersedes
  user ruling 2026-08-30 ("scrolling fills the payload cache") for thumbnails served from the retention area only.
  The thumbnail payload state is independent of the full-size payload state. A tile evicted while its full-size payload
  is still resident is remade from that payload (queue 5), never from the original file. Decoded thumbnails are
  produced by queue 4 for rows on screen only.
- **適用平台**: all.
- **驗證方式**: `python3 scripts/run_tests.py` RC=0; macOS perf log `sidebar.retention|...|servedFromRetention=` > 0 on
  scroll-back with no repeated production request (`docs/logs/2026-12-05/sidebar-cache-impl-test-evidence.md`, ceyx).
- **對應測試名**: `TC-374 INV-25: window tiles plus a 64 MiB retention area evicted farthest from the current photo first`, `TC-1486 decoded thumbnails never enter the global ImageCache`, `recoverThumbnail derives from the resident payload and does nothing when none is resident` (`test/services/image_pipeline/sidebar_thumbnails_test.dart`); `full-size present, thumbnail missing: queue 5 without the 100 ms hold, never while the thumbnail is producing` (`queue_routing_test.dart`).
- **裁決出處**: user ruling 2026-12-05 (approach A, 64 MiB cap); user ruling 2026-12-06: over 64 MiB, evict the thumbnail farthest from the current photo first); user ruling 2026-12-06: queue 5 recovery from the full-size payload.

## INV-27 Layout is chosen by window geometry, not by platform

- **行為**: `MainScreen` hands every theme one `LayoutGeometry` (window size minus the safe-area insets, device pixel
  ratio, input kind) and calls `LayoutTheme.buildSurface`, which switches on the size class: width ≥ height gives the
  column surface, width < height the stack surface with the persistent bottom bar (INV-32), desktop windows
  included. No `Platform` or `kIsWeb` test selects the layout. The input kind changes only target sizes: it is `touch` after a pointer-down of kind touch
  and `pointer` after any other pointer-down. **Provisional start rule**: before the first pointer-down, a window whose
  short side is ≤ 600 logical px starts as `touch` (`touchStartShortSideMaximum` in
  `lib/views/layout/common/layout_geometry.dart`, the one place it lives). It is pending a device probe on Android and
  on a Windows touch device; if the probe shows the wrong kind, the rule is reported to the user before it changes.
- **適用平台**: all.
- **驗證方式**: `grep -n "Platform\.\|kIsWeb" lib/views/main_screen.dart` finds nothing; one-off scratch widget pump of
  `MainScreen` (1440×900 → `layout.surface.column`, 900×1440 → `layout.surface.stack`, 1440×900 after a touch →
  column surface with touch targets of 48 px); scratch parity check of `adaptive_geometry.dart` against the approved
  JS module (`docs/logs/2026-12-05/adaptive-layout/`).
- **對應測試名**: none (user ruling 2026-12-05 T1: no committed suite test; the checks run once in scratch).
- **裁決出處**: user ruling 2026-12-05 D1, portrait arrangement revised by T5 (2026-12-06)
  (`docs/logs/2026-12-05/adaptive-layout/DECISIONS.md`).

## INV-28 Photo size against the column

- **行為**: The photo is full window height whenever (width − column) ≥ 1.5 × height. On 3:2, 4:3 and √2:1 landscape
  windows it may shrink only by the column width. A column wider than 90 px pushes the photo aside and never covers it.
- **適用平台**: all, in column mode (landscape windows).
- **驗證方式**: `verify-layout.js` photo rule over the widget rectangles of each theme (one-off scratch check).
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user rulings 2026-12-05 D2 and D3 (the 2026-09-03 ruling on wide columns stands).

## INV-29 Photo centred on the window

- **行為**: When the side space beside the photo is wider than the column, the photo is centred on the whole window, not
  on the area beside the column. `PhotoViewport` places the contained photo at `layout['photo']` inside
  `layout['viewport']` (`PhotoPlacement`).
- **適用平台**: all.
- **驗證方式**: scratch parity check of `adaptive_geometry.dart`; at 2520×1080 the left and right gutters of the photo
  are equal within 0.5 px in the widget rectangle dump.
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user ruling 2026-12-05 D4.

## INV-30 All chrome scales by one factor from the logical short edge (1.0–2.0)

- **行為**: Every piece of chrome — type, spacing, buttons, thumbnails, the column rest width and the column drag
  range — is multiplied by one factor s = clamp(logical short edge / 1080, 1, 2). It is about 2.0 at 4K with device
  pixel ratio 1 and never below 1.0. The factor is computed from the logical size, so operating-system scaling is not
  applied twice. This replaces the earlier 1.0–1.25 rule and its "column width never scaled" clause.
- **適用平台**: all.
- **驗證方式**: one-off scratch parity check of `adaptive_geometry.dart` against the approved JS module; widget
  rectangle dumps per theme at the matrix sizes (4K included).
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user rulings D5 (2026-12-05), replaced by T4 and T5 (2026-12-06), mockups accepted in T7
  (`docs/logs/2026-12-05/adaptive-layout/DECISIONS.md`).

## INV-31 One thumbnail rule, 40–200 px column (base values, scaled by INV-30)

- **行為**: All themes use one chip rule (`chipLaw`) with per-theme parameters. Below 90 px all themes use paper's
  small-thumbnail form (31 px at 40). Widths here are base values; INV-30 multiplies them, and INV-35 caps the
  thumbnail size. The column drag floor is max(40, button size): 48 px on touch input
  (`ResizableColumnDrag`), and a column resting below it is lifted when the input turns to touch. No column width is
  worse than a narrower one on both frame count and chip size.
- **適用平台**: all.
- **驗證方式**: one-off scratch check of the two-axis property for every integer width 40–200 × 3 themes, with one
  synthetic violation that must fail first.
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user rulings 2026-12-05 D6 and D7; scaled range by T4, thumbnail cap by T6 (2026-12-06)
  (`docs/logs/2026-12-05/adaptive-layout/DECISIONS.md`).

## INV-32 Persistent bottom bar in every portrait window

- **行為**: In every portrait window (width < height; all themes, desktop and phone) the landscape side column moves
  to the bottom as a persistent bottom bar. It holds the same content as the column: the thumbnail strip, scrolling
  horizontally, plus the column's counter and controls, so the user can always preview the other photos'
  thumbnails. Buttons are ≥ 48 px on touch input. The status message never covers the caption or the strip. Every
  theme is drawn inside the safe area (`MainScreen` wraps the surface in `SafeArea` and removes the same insets from
  `LayoutGeometry`). This replaces the earlier portrait band.
- **適用平台**: all, in stack mode (portrait windows).
- **驗證方式**: `verify-layout.js` overlap checks over the widget rectangles of each theme (one-off scratch check).
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user ruling D8 (2026-12-05), portrait band replaced by T5 (2026-12-06), mockups accepted in T7
  (`docs/logs/2026-12-05/adaptive-layout/DECISIONS.md`).

## INV-33 Desktop window size and ratio are restored after a restart

- **行為**: macOS, Windows and Linux share one restore rule (`restoreWindowBounds` in
  `lib/services/window/window_bounds_restore.dart`). With no record, or a record that cannot be parsed (logged), the
  window gets the default: the largest "90 px column + 3:2 photo" window inside 80 % of the primary display's work
  area, centred (1440×900 work area → 1152×708). Target display: the same display id first, else the display with the
  largest overlap with the record, else the primary display. When less than 120×32 of the title band (width × 32 px)
  is visible in the work area, the window is centred. On a smaller display the window shrinks and keeps its ratio.
  Minimum window 480×420. The maximized state is kept. The position is clamped into the work area. The window starts
  hidden and is restored and shown through Halcyon's own channel `halcyon/window` only after the restore. No runner sets a default size.
- **適用平台**: macOS, Windows, Linux (on Android and iOS the operating system owns the window bounds; not called).
- **驗證方式**: one-off scratch check of 7 cases (no record, off-screen, display changed, smaller display keeps the
  ratio, below 480×420, maximized, unparsable record); on macOS and Windows a relaunch done by the user, restored
  bounds equal within 1 logical px. **Linux exception (user ruling 2026-12-05 T2)**: no live run on Linux; Linux is
  verified by a successful build plus the one-off unit checks. This is the user's written exception to the
  multi-platform live-run rule.
- **對應測試名**: none (user ruling 2026-12-05 T1); one-off check `scratch/adaptive-layout/w1/restore_check.dart`.
- **裁決出處**: user rulings 2026-12-05 D10, T1 and T2.

## INV-34 Dart SDK floor 3.14.2; window memory uses Halcyon's own native channel

- **行為**: `pubspec.yaml` `environment: sdk: ^3.14.2`. Window memory uses no third-party window package. macOS,
  Windows and Linux read and write the window frame, read the display work areas and show the window through one
  channel, `halcyon/window`, with the same method names and argument shapes. The restore rule is written once, in Dart
  (`lib/services/window/window_bounds_restore.dart`). The native side is only an adapter; the Dart side has no
  platform branch.
- **適用平台**: the SDK floor applies to all platforms; the channel applies to macOS, Windows and Linux.
- **驗證方式**: read `pubspec.yaml`; the three desktop runners build; on macOS and Windows a relaunch done by the user;
  Linux per user ruling 2026-12-05 T2 (a successful build plus the one-off unit checks).
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user rulings 2026-12-05 D10 and T3.

## INV-35 A thumbnail is never displayed larger than its source

- **行為**: The thumbnail size cap is the current maximum thumbnail source resolution (long edge 200 px today).
  Displayed physical width ≤ source long edge, that is logical width ≤ source long edge / device pixel ratio. The cap
  is derived from the one source-size constant, not from a separate literal. It applies to the column, the portrait
  bottom bar and all themes, after the INV-30 scale factor.
- **適用平台**: all.
- **驗證方式**: one-off scratch check over the widget rectangles of each theme: every thumbnail's logical width ×
  device pixel ratio ≤ the source long edge, at the matrix sizes including 4K and device pixel ratio 1 and 2.
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user ruling T6 (2026-12-06), mockups accepted in T7
  (`docs/logs/2026-12-05/adaptive-layout/DECISIONS.md`).

## INV-36 At rest at least 3 thumbnails are visible

- **行為**: At rest at least 3 thumbnails are visible. Portrait: when fewer than 3 fit beside the controls in the
  bottom bar, the controls move to a second row under the strip, and the strip row lowers its rest height just
  enough, never below the touch minimum. Landscape: when fewer than 3 fit in the column at rest (short touch phones),
  the controls move to a second column beside the strip, and the photo yields that width.
- **適用平台**: all (both orientations, all themes).
- **驗證方式**: one-off scratch check over the widget rectangles of each theme at the matrix sizes, at rest: count
  the thumbnails fully inside the strip (≥ 3), and check that the strip height is ≥ the touch minimum on touch input.
- **對應測試名**: none (user ruling 2026-12-05 T1).
- **裁決出處**: user ruling T7a (2026-12-06, accepted with T7) (`docs/logs/2026-12-05/adaptive-layout/DECISIONS.md`).

## INV-37 Sidebar thumbnails come only from the shared full-size payload

- **行為**: A sidebar thumbnail payload is derived only from the photo's full-size payload: in the same queue-1/2 job
  right after the full-size payload is stored, or by queue 5 (recovery) from a resident full-size payload. There is no
  second producer and no decode of the original for the sidebar. Thumbnail work never waits behind original-file
  decodes. Transient failures (timeout, encoder, memory, superseded) are retried only on the next trigger event; only an
  unreadable file is a permanent miss for the folder. A derivation not settled 2 s after its start is a transient
  failure; a late success still writes. Payload production for sidebar rows is requested only after the sidebar has been
  still for 100 ms.
- **適用平台**: all.
- **驗證方式**: `python3 scripts/run_tests.py` RC=0.
- **對應測試名**: `(a) makeThumbnail stores a tile and reports thumb settled`, `(c) a payload evicted during makeThumbnail still becomes a tile`, `(f) a thumbnail past 2 s is reported transient, and its late success still writes`, `(g) the still callback fires only after the sidebar is still 100 ms` (`test/services/image_pipeline/sidebar_thumbnails_test.dart`); `a sidebar-only row is requested only after the sidebar is still, and never demotes a navigation rank`, `unreadable photos get no entry; a transient failure is not retried when the clock advances, and is retried on the next trigger` (`test/services/image_pipeline/queue_routing_test.dart`).
- **裁決出處**: user ruling 2026-08-30 (derive from the payload, never a second producer), reconfirmed 2026-12-06
  (`docs/logs/2026-12-06/thumb-rewrite/round1-requirements.md`).

## INV-38 Decode work is served nearest-first in both directions

- **行為**: Every queue is ordered nearest-first, alternating both directions (queue 3: distance from the main image;
  queue 4: sidebar rule). It never serves all of one direction before the other: main image order is 0, +1, −1, +2, −2 …;
  sidebar rows on screen come first, ordered by distance from the centre of the visible range, then off-screen rows by
  distance from the nearer visible edge, both sides alternating. Queue 1 holds only the main image and is served before queue 2. Queue 2 order:
  rest of the main-image window > sidebar rows on screen > sidebar rows off screen. A photo's rank is the best of its
  current demands; a sidebar request never demotes a navigation entry.
- **適用平台**: all.
- **驗證方式**: `python3 scripts/run_tests.py` RC=0.
- **對應測試名**: `INV-38: sidebar rows are served nearest-first, alternating` (`test/services/image_pipeline/lane_priority_test.dart`); `a sidebar-only row is requested only after the sidebar is still, and never demotes a navigation rank` (`test/services/image_pipeline/queue_routing_test.dart`).
- **裁決出處**: user ruling 2026-12-06 (`docs/logs/2026-12-06/thumb-rewrite/round1-requirements.md` section 六).

## INV-39 Image work runs in five queues with one routing rule

- **行為**: Image work runs in five queues: (1) main image without payload: screen decode first, then memory decode and
  compression; (2) other photos without payload: memory decode and compression; (3) full-size payload → display
  pixels; (4) thumbnail payload → sidebar pixels; (5) full-size payload present, thumbnail missing → thumbnail remade
  from the full-size payload, never from the original. Routing on every trigger event: has a full-size payload → use
  it, never decode the original again; else main → queue 1; else → queue 2. Each queue holds at most one entry per
  photo; queues 1 and 2 together hold at most one; queues 3, 4 and 5 are not deduplicated against each other, and a
  photo may be in queue 1 or 2 and queue 4 at once. Encoded-bitstream photos (JPG/PNG/WebP, and RAW with an embedded
  preview large enough) obtain their JPEG bytes once in queue 1/2 (file bytes or extracted preview): queue 1 sends those
  same bytes to the screen and builds the payload from them. A stored payload JPEG that cannot be decoded (queues 3
  and 5) is discarded and remade once from the original with the RAW decoder; if that also fails the photo is marked
  unreadable (permanent). A byte reservation belongs to one running job and is released exactly once. No queue retries
  on a timer; a transient failure is retried on the next trigger event (main image change, sidebar range change,
  payload evicted, folder switch, file delete/move/rename). The thumbnail encoder never refuses work for the session.
  If it cannot start any worker the status line says so at most once per folder open. Rename and rename-undo move each
  photo's payload, thumbnail and state from the old id to the new id using the rename id map, with no re-decode and no
  per-file size/mtime check on reload; files changed by other programs are not detected. Decoding a stored payload JPEG
  takes 15–20 ms (user record), far faster and steadier than decoding the RAW.
- **適用平台**: all (same Dart code everywhere).
- **驗證方式**: `python3 scripts/run_tests.py` RC=0; grep `lib/` for `DecodeLane|PublicationPacer|DisplaySurfaceBand|PixelPayload` = 0 hits.
- **對應測試名**: `request on a running id adds no entry and the ledger returns to zero`, `closing a ticket twice releases once` (`test/services/image_pipeline/photo_queue_test.dart`); `a photo with a full-size payload gets no queue 1 or 2 entry`, `queues 1 and 2 never hold one photo twice`, `thumbnail present, full-size evicted, main: queue 1 and queue 4 at once`, `full-size present, thumbnail missing: queue 5 without the 100 ms hold, never while the thumbnail is producing`, `a broken payload is remade once with the full decoder, then marked unreadable` (`test/services/image_pipeline/queue_routing_test.dart`); `a photo requested again while its decode runs releases its bytes exactly once` (`test/services/image_pipeline/leak_regression_test.dart`).
- **裁決出處**: user rulings 2026-12-06 (five-queue pipeline): a photo with a payload is never decoded from the original
  again; only queues 1 and 2 are deduplicated and a photo may be in queue 2 and queue 4 at once; the display surface
  shrinks to the main image only; a broken stored payload is remade once from the original with the RAW decoder, then
  unreadable; encoded-bitstream photos read their bytes once; thumbnail encoder start failure shows the status message
  「縮圖編碼器無法啟動，部分縮圖暫時無法顯示」 once per folder open; rename and rename-undo remap payloads by id map;
  payload JPEG decode measured at 15–20 ms.
