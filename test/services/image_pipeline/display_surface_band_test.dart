import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/models/photo_item.dart';
import 'package:halcyon_flutter/services/image_pipeline/display_surface_band.dart';
import 'package:halcyon_flutter/services/image_pipeline/prefetch_scheduler.dart';

import '../../support/fake_display_surface.dart';

const int _kBandSize = kFullResolutionBandBefore + kFullResolutionBandAfter + 1;

void main() {
  // Every band move must give back the surfaces of the slots that left: the
  // live surface count never exceeds the band, whatever the navigation pattern.
  test('live display surfaces stay within the band across many band moves', () async {
    final items = [
      for (var i = 0; i < 60; i++) PhotoItem(id: 'p$i', files: [File('/x/p$i.dng')]),
    ];
    Completer<void>? idle;
    late DisplaySurfaceBand band;
    band = DisplaySurfaceBand(
      createSurface: fakeDisplaySurfaceFactory,
      orientationFor: (_) async => 1,
      viewsThroughSurface: (_) async => true,
      onSettled: () {
        if (band.isIdle) idle?.complete();
      },
    );
    addTearDown(band.dispose);
    Future<void> settle() {
      idle = Completer<void>();
      return idle!.future;
    }

    var maxLive = 0;
    for (var i = 0; i < items.length; i++) {
      band.update(items, i);
      await settle();
      maxLive = maxLive > FakeDisplaySurface.live.length
          ? maxLive
          : FakeDisplaySurface.live.length;
      expect(FakeDisplaySurface.live.length, lessThanOrEqualTo(_kBandSize));
    }
    // Rapid navigation: several moves before anything settles, with decodes
    // in flight when slots leave the band.
    for (var burst = 0; burst < 10; burst++) {
      for (var i = 0; i < 6; i++) {
        band.update(items, burst * 5 + i);
      }
      await settle();
      expect(FakeDisplaySurface.live.length, lessThanOrEqualTo(_kBandSize));
    }
    expect(maxLive, _kBandSize, reason: 'non-vacuity: the band did fill');

    band.reset();
    expect(FakeDisplaySurface.live, isEmpty);
  });
}
