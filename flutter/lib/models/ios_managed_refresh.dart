import 'dart:async';

/// Defers a managed-download directory refresh until an in-flight navigation
/// settles. Failures are handled the same as successes: once no request is
/// pending, the refresh runs if the page is still on the managed directory.
class IosManagedDirectoryRefreshGate {
  IosManagedDirectoryRefreshGate({
    required this.hasPendingRequest,
    required this.waitForIdle,
    required this.isManagedDirectory,
    required this.refresh,
  });

  final bool Function() hasPendingRequest;
  final Future<void> Function() waitForIdle;
  final bool Function() isManagedDirectory;
  final Future<bool> Function() refresh;

  bool _needsRefresh = false;
  bool _waiting = false;

  bool get needsRefresh => _needsRefresh;
  bool get isWaiting => _waiting;

  bool schedule() {
    _needsRefresh = true;
    if (_waiting) return false;
    _waiting = true;
    unawaited(_flush());
    return true;
  }

  Future<void> _flush() async {
    try {
      while (_needsRefresh) {
        if (hasPendingRequest()) {
          await waitForIdle();
          continue;
        }
        final managed = isManagedDirectory();
        _needsRefresh = false;
        if (!managed) return;
        final completed = await refresh();
        if (!completed) {
          _needsRefresh = true;
        }
      }
    } finally {
      _waiting = false;
      if (_needsRefresh) schedule();
    }
  }
}
