import 'dart:ui' as ui show Image;

import 'package:flutter/widgets.dart';
import '../../models/photo_item.dart';
import '../../models/rename_rule.dart' show ExifMetadata;

/// Everything a layout theme is allowed to arrange. Constructed once per build
/// by MainScreen from AppState; contains no theme-specific field.
@immutable
class MainSurface {
  const MainSurface({
    required this.viewport,
    required this.statusOverlay,
    required this.strip,
    required this.identity,
    required this.actions,
  });

  /// The photo itself: empty state, spinner, unreadable state or the
  /// InteractiveViewer. Already built; a theme only positions it.
  final Widget viewport;

  /// The transient status toast. A theme positions it; timing is not its call.
  final Widget statusOverlay;

  final PhotoStripModel strip;

  /// Null when no folder is loaded.
  final PhotoIdentity? identity;

  final PhotoActions actions;
}

@immutable
class PhotoStripModel {
  const PhotoStripModel({
    required this.items,
    required this.selectedId,
    required this.recycleMode,
    required this.onSelect,
    required this.imageFor,
    required this.tilesChanged,
    required this.onVisibleRange,
  });

  final List<PhotoItem> items;
  final String? selectedId;
  final bool recycleMode;
  final void Function(String id) onSelect;
  final ui.Image? Function(String id) imageFor;

  /// Fires when any row's tile object changed. ONE long-lived notifier for
  /// the whole strip: each [StripTile] listens to it and rebuilds only when
  /// its own row's tile identity differs from the one it last built.
  final Listenable tilesChanged;

  /// AD-014 contract: the strip reports the PURE visible index range once per
  /// frame, from `itemBuilder` builds and from a scroll-controller listener
  /// (`VisibleRangeReporter`); prefetch margin is the controller's business,
  /// not the view's.
  final void Function(int firstIndex, int lastIndex) onVisibleRange;
}

/// One strip row. Listens to [PhotoStripModel.tilesChanged] and rebuilds only
/// when THIS row's image object (read back through [PhotoStripModel.imageFor])
/// is not the one it last built, so a landing for one row cannot repaint 40
/// others.
class StripTile extends StatefulWidget {
  const StripTile({
    super.key,
    required this.strip,
    required this.id,
    required this.builder,
  });

  final PhotoStripModel strip;
  final String id;
  final Widget Function(BuildContext context, ui.Image? image) builder;

  @override
  State<StripTile> createState() => _StripTileState();
}

class _StripTileState extends State<StripTile> {
  late ui.Image? _image = widget.strip.imageFor(widget.id);

  @override
  void initState() {
    super.initState();
    widget.strip.tilesChanged.addListener(_onTilesChanged);
  }

  @override
  void didUpdateWidget(StripTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.strip.tilesChanged != widget.strip.tilesChanged) {
      oldWidget.strip.tilesChanged.removeListener(_onTilesChanged);
      widget.strip.tilesChanged.addListener(_onTilesChanged);
    }
  }

  @override
  void dispose() {
    widget.strip.tilesChanged.removeListener(_onTilesChanged);
    super.dispose();
  }

  void _onTilesChanged() {
    final image = widget.strip.imageFor(widget.id);
    if (identical(image, _image)) return;
    setState(() => _image = image);
  }

  @override
  Widget build(BuildContext context) {
    // A parent rebuild may rebind [id]; read the image fresh rather than
    // trust the cached one.
    _image = widget.strip.imageFor(widget.id);
    return widget.builder(context, _image);
  }
}

@immutable
class PhotoIdentity {
  const PhotoIdentity({
    required this.displayName,
    required this.indexInFolder, // 1-based, for "24 / 318"
    required this.folderCount,
    required this.status,
    required this.exif, // null while unread or unreadable
    this.starredCount = 0,
    this.trashedCount = 0,
  });

  final String displayName;
  final int indexInFolder;
  final int folderCount;
  final PhotoStatus status;
  final ExifMetadata? exif;

  /// Folder-wide aggregates, for the themes whose mockup draws a marked-count
  /// readout (darkroom `.counter .s`, paper `.overcount`). Defaulted to 0 so a
  /// theme test that does not care about them constructs an identity exactly
  /// as it did before these fields existed.
  final int starredCount;
  final int trashedCount;
}

@immutable
class PhotoActions {
  const PhotoActions({
    required this.recycleMode,
    required this.onStar,
    required this.onTrash,
    required this.onToggleRecycleMode,
    required this.onOpenFolder,
    required this.menu,
  });

  final bool recycleMode;
  final VoidCallback onStar;
  final VoidCallback onTrash;
  final VoidCallback onToggleRecycleMode;
  final VoidCallback onOpenFolder;

  /// The overflow menu, already built with its enable/disable rules and its
  /// dialog-opening handlers. A theme chooses where to hang it, never what is
  /// in it.
  final Widget menu;
}