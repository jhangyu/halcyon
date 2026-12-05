import 'package:material_ui/material_ui.dart';

import 'common/adaptive_geometry.dart';
import 'common/layout_geometry.dart';
import 'main_surface.dart';

/// One case per shipped theme. Deleting a theme = delete its directory and
/// delete its case here; `layoutThemeFor`'s exhaustive switch turns any
/// leftover reference into a compile error.
enum LayoutThemeId { gallery, paper, darkroom }

abstract class LayoutTheme {
  const LayoutTheme();

  LayoutThemeId get id;

  /// The theme owns the whole palette, for both brightnesses, including the
  /// theme extensions it registers.
  ThemeData themeDataFor(Brightness brightness);

  /// The one entry point. The arrangement is chosen by window geometry only
  /// (INVARIANTS.md INV-27): width >= height gives the column surface,
  /// width < height the stack (phone band) surface, on every platform.
  /// The wrapper key names the chosen surface for layout checks.
  Widget buildSurface(
    BuildContext context,
    MainSurface surface,
    LayoutGeometry geometry,
  ) {
    final mode = sizeClassFor(
      geometry.logicalWidth,
      geometry.logicalHeight,
      geometry.inputKind,
    ).mode;
    return KeyedSubtree(
      key: ValueKey('layout.surface.${mode.name}'),
      child: switch (mode) {
        LayoutMode.column => buildMainSurface(context, surface, geometry),
        LayoutMode.stack => buildMobileSurface(context, surface, geometry),
      },
    );
  }

  /// Column mode: the photo beside the resizable thumbnail column. Chosen by
  /// [buildSurface] only, never by platform.
  Widget buildMainSurface(
    BuildContext context,
    MainSurface surface,
    LayoutGeometry geometry,
  );

  /// Stack mode: the photo above the band of label, actions and strip.
  /// Chosen by [buildSurface] only, never by platform.
  Widget buildMobileSurface(
    BuildContext context,
    MainSurface surface,
    LayoutGeometry geometry,
  );
}

/// Hands the current [LayoutGeometry] to widgets below the surface that are
/// not given it directly (the column drag floor reads the input kind here).
class LayoutGeometryScope extends InheritedWidget {
  const LayoutGeometryScope({
    super.key,
    required this.geometry,
    required super.child,
  });

  final LayoutGeometry geometry;

  /// The geometry of the enclosing surface. Fails loudly when used outside
  /// `MainScreen`: every surface is built inside one.
  static LayoutGeometry of(BuildContext context) {
    final scope = context.getInheritedWidgetOfExactType<LayoutGeometryScope>();
    if (scope == null) {
      throw FlutterError(
        'LayoutGeometryScope.of: expected a LayoutGeometryScope above '
        '${context.widget.runtimeType}, found none.',
      );
    }
    return scope.geometry;
  }

  @override
  bool updateShouldNotify(LayoutGeometryScope oldWidget) =>
      geometry != oldWidget.geometry;
}
