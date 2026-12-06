// Queue 3 job body (TierTwoRegistry.display) and band-leaver eviction.
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:halcyon_flutter/services/image_pipeline/photo_payload.dart';
import 'package:halcyon_flutter/services/image_pipeline/tier_two_registry.dart';

/// A valid 1x1 PNG.
final Uint8List _png = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0B, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0x0F, 0x04, 0x00,
  0x09, 0xFB, 0x03, 0xFD, 0xFB, 0x5E, 0x6B, 0x2B, 0x00, 0x00, 0x00, 0x00,
  0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

ImageProvider _provider(EncodedPayload p) => MemoryImage(p.bytes);

void main() {
  late ImageCache imageCache;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
  });

  tearDown(() {
    imageCache.clear();
    imageCache.clearLiveImages();
  });

  Future<void> show(TierTwoRegistry r, String id,
          {bool detached = false, List<String>? broken}) =>
      r.display(id,
          detached: () => detached,
          providerFor: _provider,
          onBrokenPayload: (b) => broken?.add(b));

  testWidgets(
      'queue 3 display resolves the payload into ImageCache and reports ready',
      (tester) async {
    final payload = EncodedPayload(Uint8List.fromList(_png));
    final registry = TierTwoRegistry(currentPayloadFor: (_) => payload);
    addTearDown(registry.clear);
    await tester.runAsync(() => show(registry, 'a'));
    expect(registry.isReady('a'), isTrue);
    expect(registry.fullResProviderFor('a'), isNotNull);
  });

  testWidgets(
      'queue 3 display of undecodable payload bytes reports a broken payload '
      'and leaves no entry', (tester) async {
    final payload = EncodedPayload(Uint8List.fromList([1, 2, 3, 4]));
    final registry = TierTwoRegistry(currentPayloadFor: (_) => payload);
    addTearDown(registry.clear);
    final broken = <String>[];
    await tester.runAsync(() => show(registry, 'a', broken: broken));
    expect(broken, ['a']);
    expect(registry.keyFor('a'), isNull);
    expect(registry.isReady('a'), isFalse);
    // The same payload object is never retried or re-reported.
    await tester.runAsync(() => show(registry, 'a', broken: broken));
    expect(broken, ['a']);
  });

  testWidgets('retainOnly evicts registered ids outside the band and keeps '
      'the band', (tester) async {
    final payloads = {
      for (final id in ['a', 'b', 'c'])
        id: EncodedPayload(Uint8List.fromList(_png)),
    };
    final registry = TierTwoRegistry(currentPayloadFor: (id) => payloads[id]);
    addTearDown(registry.clear);
    await tester.runAsync(() async {
      for (final id in payloads.keys) {
        await show(registry, id);
      }
    });
    registry.retainOnly({'b'});
    expect(registry.keyIds, {'b'});
    expect(registry.isReady('b'), isTrue);
    expect(registry.isReady('a'), isFalse);
  });

  testWidgets('a detached queue 3 job registers nothing', (tester) async {
    final payload = EncodedPayload(Uint8List.fromList(_png));
    final registry = TierTwoRegistry(currentPayloadFor: (_) => payload);
    addTearDown(registry.clear);
    await tester.runAsync(() => show(registry, 'a', detached: true));
    expect(registry.keyIds, isEmpty);
  });
}
