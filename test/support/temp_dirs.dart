import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Registers a teardown that removes [dir] after the current test finishes.
///
/// One code path on every platform, and no retry: a test must close every
/// handle it opens inside [dir] before it ends. On Windows a still-open handle
/// makes the delete throw (errno 32), and that failure is reported rather than
/// waited out, because it names a handle the test leaked.
void addTempDirTeardown(FileSystemEntity dir) {
  addTearDown(() => deleteTempDir(dir));
}

/// Recursive delete of a scratch temp entity; a missing entity is already
/// clean. Use this directly inside a `tearDown`/`tearDownAll` body (which
/// already IS a teardown, so [addTempDirTeardown] would double-register).
Future<void> deleteTempDir(FileSystemEntity dir) async {
  if (!await dir.exists()) return;
  await dir.delete(recursive: true);
}

/// `Directory.systemTemp.createTemp(prefix)` plus [addTempDirTeardown]: a
/// scratch dir that is removed after the current test -- or, when called from
/// `setUpAll`, after the group's last test.
Future<Directory> makeTempDir(String prefix) async {
  final dir = await Directory.systemTemp.createTemp(prefix);
  addTempDirTeardown(dir);
  return dir;
}

/// Synchronous twin of [makeTempDir] for sites that create their dir with
/// `createTempSync` (statement order in their bodies stays unchanged).
Directory makeTempDirSync(String prefix) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  addTempDirTeardown(dir);
  return dir;
}
