import 'dart:async';

/// [rounds] zero-delay event-loop turns (microtasks + zero-duration timers).
/// NO default on purpose: every call site states its round count, so the
/// historic 24 / 40 / 8 drift between the old local copies stays visible.
Future<void> pumpEventLoop(int rounds) async {
  for (var i = 0; i < rounds; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Runs a scheduled frame callback immediately (synchronously) instead of
/// waiting for a real frame, which a headless test binding never produces.
void immediateFrameCallback(void Function() callback) => callback();

/// A debounce clock the test drives: a timer made by [create] fires only when
/// the test calls [fireAll], never because wall time passed. Pass [create] as
/// a `createTimer` argument.
class ManualTimers {
  final List<_ManualTimer> _timers = [];

  Timer create(Duration duration, void Function() callback) {
    final timer = _ManualTimer(callback);
    _timers.add(timer);
    return timer;
  }

  /// Timers created and neither fired nor cancelled.
  int get activeCount => _timers.where((timer) => timer.isActive).length;

  /// Fires every active timer once, in creation order. A timer a callback
  /// creates waits for the next call.
  void fireAll() {
    final due = _timers.where((timer) => timer.isActive).toList();
    _timers.clear();
    for (final timer in due) {
      timer.fire();
    }
  }
}

class _ManualTimer implements Timer {
  _ManualTimer(this._callback);

  void Function()? _callback;

  @override
  bool get isActive => _callback != null;

  @override
  int get tick => 0;

  @override
  void cancel() => _callback = null;

  void fire() {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }
}
