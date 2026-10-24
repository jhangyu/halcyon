import 'package:ceyx/ceyx.dart' show CeyxDisplaySurface;

/// A GPU-free stand-in for the ceyx display surface, so the suite drives the
/// production display-surface route (ruling D9) without a native library.
/// [decodeFile] completes at once and records the path it was given.
class FakeDisplaySurface implements CeyxDisplaySurface {
  /// Every path any fake surface was asked to decode, in call order.
  static final List<String> decodedPaths = [];

  bool disposed = false;

  @override
  int get textureId => 0;

  @override
  int get width => 1;

  @override
  int get height => 1;

  @override
  int get address => 0;

  @override
  void fillTestPattern() {}

  @override
  Future<void> decodeFile(String filePath, {int exifOrientation = 1}) async {
    decodedPaths.add(filePath);
  }

  @override
  Future<void> present() async {}

  @override
  Future<void> resize(int width, int height) async {}

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

/// The `createDisplaySurface` argument every test passes.
Future<CeyxDisplaySurface> fakeDisplaySurfaceFactory() async =>
    FakeDisplaySurface();
