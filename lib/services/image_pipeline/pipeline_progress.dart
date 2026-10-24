import 'dart:async';

import 'package:flutter/foundation.dart';

/// Builds the one-shot timer behind a debounce. Production passes [Timer.new];
/// the parameter exists so the clock that drives a debounce is injectable
/// instead of being the real wall clock.
typedef TimerFactory = Timer Function(Duration duration, void Function() callback);

/// The image pipeline's completion signal.
///
/// Notifies its listeners every time a unit of pipeline work settles: a
/// decode-lane body, a derive job, an off-lane load or finish, a debounced
/// sweep, a payload-state change or a full-size landing/eviction. Nothing is
/// carried with the notification: a listener re-reads whatever state it is
/// waiting for, which is how a caller waits for the pipeline to reach a state
/// without polling on a clock.
///
/// [track] also counts work that runs outside every queue (an `unawaited`
/// future), so [inFlight] together with the queues' own counts tells whether
/// the pipeline has gone quiet.
///
/// Never disposed by its owner: an in-flight body may still settle after the
/// owner is disposed, and notifying a disposed [ChangeNotifier] throws. It
/// holds nothing but its listener list.
class PipelineProgress extends ChangeNotifier {
  int _inFlight = 0;

  /// Futures handed to [track] that have not completed yet.
  int get inFlight => _inFlight;

  /// Reports that one unit of work settled.
  void markSettled() => notifyListeners();

  /// Runs [work] unawaited, counting it in [inFlight] until it completes and
  /// reporting it through [markSettled] when it does. An error in [work]
  /// still reaches the zone's uncaught-error handler, as a bare `unawaited`
  /// would.
  void track(Future<void> work) {
    _inFlight++;
    unawaited(
      work.whenComplete(() {
        _inFlight--;
        markSettled();
      }),
    );
  }
}
