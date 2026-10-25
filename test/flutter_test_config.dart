// The shared explicit-release teardown. `flutter test` wraps every test file
// under test/ (and the generated group entries in test/_groups/) in
// [testExecutable], so every test ends with this check without opting in.
import 'dart:async';

import 'package:ceyx/ceyx.dart'
    show CeyxDisplaySurface, CeyxNativeBufferPool;
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_display_surface.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  tearDown(expectExplicitReleases);
  await testMain();
}

/// Fails the running test when a Ceyx pool buffer is still checked out, the
/// pool's GC safety net reclaimed a buffer, or a display surface (real or
/// fake) was not disposed. Each message names the buffer or surface (and the
/// acquiring site).
void expectExplicitReleases() {
  final defects = <String>[
    ...CeyxNativeBufferPool.debugTakeReleaseDefects(),
    for (final surface in <Object>[
      ...CeyxDisplaySurface.debugLiveSurfaces,
      ...FakeDisplaySurface.live,
    ])
      if (_reportedSurfaces.add(surface)) 'display surface not disposed: $surface',
  ];
  if (defects.isNotEmpty) {
    fail('explicit release missing at test end:\n${defects.join('\n')}');
  }
}

/// Live surfaces already reported, so one leak fails one test.
final Set<Object> _reportedSurfaces = <Object>{};
