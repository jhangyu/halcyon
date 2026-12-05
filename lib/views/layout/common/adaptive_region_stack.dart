import 'package:flutter/widgets.dart';

import 'adaptive_geometry.dart';

/// Builds the widget for one layout region.
typedef RegionWidgetBuilder =
    Widget Function(BuildContext context, LayoutRegion region);

/// Places one [Positioned] per region of an [AdaptiveLayout], straight from its
/// rectangle, so a surface holds no hand-written offsets.
///
/// Each child is keyed `ValueKey('layout.<regionName>')`; tests and probes find
/// a region's widget by that key. A region without an entry in [builders] is
/// structural (for example chips, drawn by their strip) and is skipped. A
/// builder name that matches no region is a typo and fails loudly in debug.
/// Regions paint in layout order: later regions paint above earlier ones.
class AdaptiveRegionStack extends StatelessWidget {
  const AdaptiveRegionStack({
    super.key,
    required this.layout,
    required this.builders,
    this.includeSummoned = false,
  });

  final AdaptiveLayout layout;
  final Map<String, RegionWidgetBuilder> builders;

  /// Also place the regions that show only after a centre tap.
  final bool includeSummoned;

  static ValueKey<String> keyFor(String regionName) =>
      ValueKey('layout.$regionName');

  @override
  Widget build(BuildContext context) {
    assert(() {
      for (final name in builders.keys) {
        if (!layout.has(name)) {
          throw StateError(
            'AdaptiveRegionStack: expected builders only for layout regions, '
            'got "$name" in ${layout.sizeClass.mode.name} mode',
          );
        }
      }
      return true;
    }());
    final regions = includeSummoned
        ? [...layout.regions, ...layout.summonedRegions]
        : layout.regions;
    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        for (final region in regions)
          if (builders[region.name] case final builder?)
            Positioned(
              key: keyFor(region.name),
              left: region.rect.x,
              top: region.rect.y,
              width: region.rect.width,
              height: region.rect.height,
              child: builder(context, region),
            ),
      ],
    );
  }
}
