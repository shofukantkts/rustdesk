import 'dart:ui' show Offset;

class _IosTouchCandidate {
  const _IosTouchCandidate(this.pointer, this.position, this.timeStamp);

  final int pointer;
  final Offset position;
  final Duration timeStamp;
}

class _IosMouseCandidate {
  const _IosMouseCandidate(this.pointer, this.position, this.timeStamp);

  final int pointer;
  final Offset position;
  final Duration timeStamp;
}

/// Pairs physical mouse events on iOS with touch events the OS synthesizes for
/// the same click. Matching uses event timestamps (never wall-clock time) and
/// is one-shot in both arrival orders:
///
/// * mouse-first: the forwarded mouse down can suppress exactly one matching
///   synthesized touch down;
/// * touch-first: a forwarded touch down is remembered as a candidate and a
///   matching physical mouse down consumes (revokes) it so the touch pointer
///   can be cancelled before it produces a gesture.
class IosMouseTouchDedup {
  static const Duration window = Duration(milliseconds: 40);
  static const double distance = 16.0;

  final List<_IosMouseCandidate> _forwardedMouseDowns = <_IosMouseCandidate>[];
  final List<_IosTouchCandidate> _forwardedTouchDowns = <_IosTouchCandidate>[];
  final Map<int, _IosMouseCandidate> _mouseByPointer =
      <int, _IosMouseCandidate>{};
  final Set<int> _suppressedTouchPointers = <int>{};
  final Set<int> _suppressedMousePointers = <int>{};
  final Set<int> _activeTouchPointers = <int>{};

  bool get hasForwardedMouseDown => _mouseByPointer.isNotEmpty;

  bool _withinWindow(Duration a, Duration b) {
    final diff = a - b;
    return diff >= -window && diff <= window;
  }

  void _prune(Duration now) {
    final cutoff = now - window;
    _forwardedMouseDowns
        .removeWhere((candidate) => candidate.timeStamp < cutoff);
    _forwardedTouchDowns
        .removeWhere((candidate) => candidate.timeStamp < cutoff);
  }

  /// True when a touch down duplicates a recently forwarded physical mouse
  /// down. The matching mouse candidate is consumed so nearby genuine touches
  /// are not swallowed repeatedly. `synthesized` is auxiliary evidence: a
  /// synthesized touch only needs a timestamp match inside the window.
  bool isDuplicateTouch({
    int? pointer,
    required Offset position,
    required Duration timeStamp,
    bool synthesized = false,
  }) {
    if (pointer != null && _suppressedTouchPointers.contains(pointer)) {
      return true;
    }
    _prune(timeStamp);
    final index = _forwardedMouseDowns.indexWhere((candidate) =>
        _withinWindow(candidate.timeStamp, timeStamp) &&
        (synthesized || (candidate.position - position).distance <= distance));
    if (index < 0) return false;
    _forwardedMouseDowns.removeAt(index);
    if (pointer != null) {
      _suppressedTouchPointers.add(pointer);
    }
    return true;
  }

  /// Remembers a forwarded touch down so a following physical mouse down can
  /// supersede it (touch-first order).
  void recordForwardedTouchDown({
    required int pointer,
    required Offset position,
    required Duration timeStamp,
  }) {
    if (_suppressedTouchPointers.contains(pointer)) return;
    _forwardedTouchDowns.removeWhere((c) => c.pointer == pointer);
    _forwardedTouchDowns.add(_IosTouchCandidate(pointer, position, timeStamp));
    _activeTouchPointers.add(pointer);
  }

  /// Matches a physical mouse down against an earlier forwarded touch down.
  /// Returns the touch pointer to revoke, if any, and consumes the candidate
  /// so it cannot swallow a later genuine mouse click.
  int? matchTouchForMouseDown({
    required Offset position,
    required Duration timeStamp,
  }) {
    _prune(timeStamp);
    final index = _forwardedTouchDowns.indexWhere((candidate) =>
        _withinWindow(candidate.timeStamp, timeStamp) &&
        (candidate.position - position).distance <= distance);
    if (index < 0) return null;
    final touch = _forwardedTouchDowns.removeAt(index);
    if (_activeTouchPointers.contains(touch.pointer)) {
      _suppressedTouchPointers.add(touch.pointer);
    }
    return touch.pointer;
  }

  /// Records a physical mouse down only after it was actually forwarded.
  void recordForwardedMouseDown({
    required int pointer,
    required Offset position,
    required Duration timeStamp,
  }) {
    final candidate = _IosMouseCandidate(pointer, position, timeStamp);
    _forwardedMouseDowns.add(candidate);
    _mouseByPointer[pointer] = candidate;
  }

  bool isSuppressedMouse(int pointer) =>
      _suppressedMousePointers.contains(pointer);

  /// Marks a mouse pointer as suppressed because it duplicated an earlier
  /// forwarded touch.
  void suppressMouse(int pointer) {
    _suppressedMousePointers.add(pointer);
  }

  /// Clears per-pointer state when a mouse pointer is released or cancelled.
  /// Returns true only when its down was actually forwarded.
  bool consumeMouseUp(int pointer) {
    _suppressedMousePointers.remove(pointer);
    return _mouseByPointer.remove(pointer) != null;
  }

  /// Clears per-pointer state when a touch pointer is released or cancelled.
  ///
  /// The touch-first candidate is kept until a later physical mouse down
  /// consumes it or the time window expires: the synthesized touch can lift
  /// while the physical down is still waiting for its FFI send, and only that
  /// physical down can confirm the earlier touch was a duplicate.
  void releaseTouch(int pointer) {
    _suppressedTouchPointers.remove(pointer);
    _activeTouchPointers.remove(pointer);
  }

  void reset() {
    _forwardedMouseDowns.clear();
    _forwardedTouchDowns.clear();
    _mouseByPointer.clear();
    _suppressedTouchPointers.clear();
    _suppressedMousePointers.clear();
    _activeTouchPointers.clear();
  }
}
