import 'dart:io' show Platform;
import 'package:ceyx/ceyx.dart'
    show
        CeyxDecodePool,
        CeyxDisplaySurface,
        DngDecoderService,
        ceyxPhysicalMemoryBytes;
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'memory_pressure_wiring.dart';
import 'perf/perf_driver.dart'; // PERF-INSTRUMENTATION
import 'perf/perf_log.dart'; // PERF-INSTRUMENTATION (D1)
import 'models/status_message.dart';
import 'providers/app_state.dart';
import 'providers/legacy_prefs_migration.dart';
import 'services/image_pipeline/cache_budget.dart';
import 'services/image_pipeline/full_decoder_dispatch.dart';
import 'services/image_pipeline/retention_policy.dart';
import 'services/platform/gpu_choice_channel.dart';
import 'services/platform/open_with_channel.dart';
import 'services/window/window_geometry_service.dart';
import 'views/layout/layout_registry.dart';
import 'views/main_screen.dart';

// ImageCache budget: derived below (S3.1), not Flutter's 100MB default.

void configureImageCache() {
  // The budget is derived from the DECODED-PIXEL working set of the -1..+2
  // band, sized for the largest full-resolution image seen so far and grown
  // as larger ones arrive (ImageCacheBudget, memory-reclamation campaign
  // M2.2). Machine memory plays no part. Surplus memory is deliberately left
  // to the operating system file cache. Full derivation:
  // lib/services/image_pipeline/cache_budget.dart.
  ImageCacheBudget.configure();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // PERF-INSTRUMENTATION (D1): interactive debug-logging path, distinct from
  // PerfDriver's benchmark harness below. `kPerfLog` is a const
  // bool.fromEnvironment('HALCYON_PERF_LOG') check, so this whole branch
  // tree-shakes out of a release build when the flag is not passed.
  if (kPerfLog) {
    PerfLog.initForInteractiveSession();
  }
  // D5 measurement builds only (compile-time HALCYON_PERF_DRIVER): an in-memory
  // prefs store, so a measured process never touches the user's real store.
  // Every other build imports, once, the settings store orphaned by 12f5c06
  // (Windows CompanyName / Linux APPLICATION_ID change), before AppState
  // hydrates from the same SharedPreferences singleton.
  if (PerfDriver.active) {
    PerfDriver.installIsolatedPrefs();
  } else {
    await runLegacyPrefsMigration();
  }
  // Desktop window memory: the runners start the window hidden; this sets the
  // restored bounds and shows it (spec-scaling.md §9). Phones: no-op.
  await WindowGeometryService.start(
    preferences: await SharedPreferences.getInstance(),
  );
  // GPU pipeline cache file (Vulkan pipeline cache, Metal binary archive),
  // set before the first decode so compiled GPU pipelines persist across
  // launches. A failing setup throws and stops startup: the call names the
  // path and the native code.
  final cacheDirectory = await getApplicationCacheDirectory();
  DngDecoderService().setPipelineCachePath(
    '${cacheDirectory.path}/dng_pipeline.cache',
  );
  // ONE reading, taken before runApp, from the same native function the
  // ceyx decoder's own width recommendation reads (fork A2 removed).
  final physicalMemoryBytes = ceyxPhysicalMemoryBytes();
  // Retention is resolved here for AppState. It no longer feeds the
  // image-cache budget: spec v2 made that budget band-derived and
  // rung-independent.
  final retention = retentionPolicyFor(
    physicalMemoryBytes: physicalMemoryBytes,
  );
  configureImageCache();
  // D3 (docs/logs/2026-09-04/occupancy-attribution-contract.md): round-2
  // found the original build.stamp (in PerfLog.init) samples
  // imageCache.maximumSizeBytes BEFORE this call runs, so it always reads
  // the Flutter-default 100MB rather than the actually-configured budget.
  // This second stamp closes that gap without touching the first one.
  if (PerfLog.enabled) {
    PerfLog.log(
      'build.stamp.effective'
      '|imageCacheMaxBytes=${PaintingBinding.instance.imageCache.maximumSizeBytes}',
    );
  }
  final processors = Platform.numberOfProcessors;
  // The one line that makes the mechanism self-reporting: without it, "the
  // app adapts to this machine" is a claim about code rather than an
  // observed fact. Compared against `sysctl -n hw.memsize` on macOS.
  debugPrint(
    'startup.memory|bytes=$physicalMemoryBytes|policy=$retention'
    '|processors=$processors',
  );
  // Composition root: injects the real RAW decoder. When dngDecoder is null
  // (tests, and any platform without the native dylib) a DNG carrying no
  // embedded preview is a PERMANENT MISS -- there is no legacy decode channel
  // left to fall back to; it was deleted in M6. See the dngDecoder comment in
  // AppState's constructor.
  // The DISPATCHING decoder, not the RAW-only one: this single argument is
  // what makes TIFF reach pixels in the detail view AND in the export path,
  // because AppState forwards the same value into PhotoExportService and into
  // ImagePreloadController.
  final appState = AppState(
    dngDecoder: halcyonFullDecoder,
    orientingDngDecoder: halcyonOrientingFullDecoder,
    retention: retention,
    physicalMemoryBytes: physicalMemoryBytes,
    requestNativeReclaim: CeyxDecodePool.shared.requestReclaim,
    // Ruling D9: full-resolution RAW views decode into native GPU display
    // surfaces; `decodeFile` resizes a surface to the decoded extent.
    createDisplaySurface: () => CeyxDisplaySurface.create(1, 1),
  );
  // PERF-INSTRUMENTATION (P0, docs/logs/2026-09-05/pool-round-contract.md
  // AC7 / pipeline-architecture-v2.md §5-P0): decodeLaneWidth is only known
  // once AppState's async `_initPrefs` resolves the stored pref (it is not
  // available synchronously at `build.stamp.effective` above, which fires
  // before AppState even exists) -- so this is a SEPARATE one-shot event
  // rather than an extra field appended to that earlier line. A one-shot
  // listener is the only hook available from here without reaching into
  // AppState's private `_initPrefs` (out of this task's file ownership):
  // `_initPrefs` calls `notifyListeners()` exactly once after every pref
  // (including decodeLaneWidth) is hydrated, so the first notification is
  // guaranteed to observe the resolved value.
  if (PerfLog.enabled) {
    late final VoidCallback logLaneWidthOnce;
    logLaneWidthOnce = () {
      PerfLog.log('lane.width|width=${appState.decodeLaneWidth}');
      appState.removeListener(logLaneWidthOnce);
    };
    appState.addListener(logLaneWidthOnce);
  }
  // Finder "Open With" / shell association: load the file's folder and select
  // that photo. Registered before runApp so a launch-time file isn't missed.
  OpenWithChannel.listen(appState.openPhotoAtPath);
  // Operating-system memory pressure (WP4.4 / S3.4): generous in calm, shrink
  // under pressure. Registered before runApp for the same reason as the line
  // above -- a pressure event pushed during startup is held by Flutter's
  // channel buffers and delivered as soon as this handler exists. The returned
  // responder is intentionally dropped: its lifetime is the process's.
  startMemoryPressureResponse(appState);
  runApp(
    ChangeNotifierProvider.value(
      value: appState,
      child: const HalcyonApp(),
    ),
  );
  // The engine may not be on the GPU the runner chose (three or more GPUs, or
  // an OS override); the decoder follows the engine, so decoding continues,
  // and the user is told which GPU is in use.
  if (GpuChoiceChannel.supported) {
    GpuChoiceChannel.loadState().then(
      (state) {
        final warnings = state.warnings;
        if (warnings.isNotEmpty) {
          appState.showStatus(
            StatusMessage(warnings.join('；'), isFailure: true),
          );
        }
      },
      onError: (Object error) => appState.showStatus(
        StatusMessage('GPU 狀態讀取失敗：$error', isFailure: true),
      ),
    );
  }
  // PERF-INSTRUMENTATION: requires --dart-define=HALCYON_PERF_DRIVER=1 at
  // build time AND HALCYON_PERF_DIR at run time (see kPerfDriver).
  if (PerfDriver.active) {
    PerfDriver.run(appState);
  }
}

class HalcyonApp extends StatelessWidget {
  const HalcyonApp({super.key});

  @override
  Widget build(BuildContext context) {
    // Watches AppState (already an ancestor provider) rather than reading a
    // constant: both the appearance mode and the layout theme are persisted
    // user settings now, so the MaterialApp has to rebuild when either
    // changes. `ThemeMode.system` remains the DEFAULT, not the hardcoding.
    final state = context.watch<AppState>();
    final layout = layoutThemeFor(state.layoutThemeId);
    return MaterialApp(
      title: 'Halcyon',
      themeMode: state.themeMode,
      theme: layout.themeDataFor(Brightness.light),
      darkTheme: layout.themeDataFor(Brightness.dark),
      home: const MainScreen(),
      debugShowCheckedModeBanner: false,
    );
  }
}
