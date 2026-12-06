import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../../providers/app_state.dart';
import 'photo_viewport.dart' show PhotoPlacement, WindowCentredPhoto;

/// A band neighbour drawn by id during a swipe. Reads photos the band already
/// holds; never decodes, never reports a viewport size, never touches zoom.
/// Placed by the same [WindowCentredPhoto] rule as the main photo.
class NeighbourPhoto extends StatelessWidget {
  const NeighbourPhoto({super.key, required this.photoId});

  final String photoId;

  @override
  Widget build(BuildContext context) {
    final state = context.read<AppState>();
    return ListenableBuilder(
      listenable: state.payloadStateFor(photoId),
      builder: (context, _) {
        final provider = state.isFullSizeReadyFor(photoId)
            ? state.fullResProviderFor(photoId)
            : null;
        if (provider == null) {
          return const Center(child: CircularProgressIndicator());
        }
        return WindowCentredPhoto(
          windowCentreX: PhotoPlacement.windowCentreXOf(context),
          child: Image(
            image: provider,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            errorBuilder: (context, error, stackTrace) =>
                const Icon(Icons.broken_image, size: 64),
          ),
        );
      },
    );
  }
}
