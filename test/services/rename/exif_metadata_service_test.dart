import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/rename/exif_metadata_service.dart';

void main() {
  test('stops taking chunks once cancelled and does not throw', () async {
    const chunks = 40;
    final paths = List.generate(
      chunks * kExifChunkSize,
      (i) => '/nonexistent/exif_cancel_$i.jpg',
    );
    var cancelled = false;
    var progressCalls = 0;
    final result = await ExifMetadataService.readBatch(
      paths,
      onProgress: (_, __) {
        progressCalls++;
        cancelled = true;
      },
      isCancelled: () => cancelled,
    );
    expect(result.length, paths.length);
    expect(progressCalls, greaterThan(0));
    expect(progressCalls, lessThan(chunks));
  });

  test(
    'callbacks that capture an unsendable Timer do not reach the isolate',
    () async {
      final timer = Timer(const Duration(hours: 1), () {});
      addTearDown(timer.cancel);
      final result = await ExifMetadataService.readBatch(
        ['/nonexistent/exif_timer.jpg'],
        onProgress: (_, __) => timer.isActive,
        isCancelled: () => !timer.isActive,
      );
      expect(result, [null]);
    },
  );
}
