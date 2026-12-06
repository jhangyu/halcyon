import 'package:ceyx/ceyx.dart' show CeyxDisplaySurface;

/// A GPU-free stand-in for the ceyx display surface, so the suite drives the
/// production display-surface route (ruling D9) without a native library.
/// [decodeFile] completes at once and records the path it was given.
class FakeDisplaySurface implements CeyxDisplaySurface {
  FakeDisplaySurface() {
    live.add(this);
    created++;
  }

  /// Fakes ever created; a test resets it before it counts.
  static int created = 0;

  /// Every path any fake surface was asked to decode, in call order.
  static final List<String> decodedPaths = [];

  /// Fakes created and not yet disposed; the shared test teardown
  /// (test/flutter_test_config.dart) fails a test that ends with any.
  static final Set<FakeDisplaySurface> live = {};

  bool disposed = false;

  /// The last path this fake decoded, to name it in a leak report.
  String? lastPath;

  @override
  String toString() => 'FakeDisplaySurface(last decode: $lastPath)';

  @override
  int get textureId => 0;

  @override
  int get width => 1;

  @override
  int get height => 1;

  @override
  int get textureWidth => 1;

  @override
  int get textureHeight => 1;

  @override
  int get address => 0;

  @override
  void fillTestPattern() {}

  @override
  Future<void> decodeFile(String filePath, {int exifOrientation = 1}) async {
    decodedPaths.add(filePath);
    lastPath = filePath;
  }

  @override
  Future<void> present() async {}

  @override
  Future<void> resize(int width, int height) async {}

  @override
  Future<void> dispose() async {
    disposed = true;
    live.remove(this);
  }
}

/// The `createDisplaySurface` argument every test passes.
Future<CeyxDisplaySurface> fakeDisplaySurfaceFactory() async =>
    FakeDisplaySurface();
