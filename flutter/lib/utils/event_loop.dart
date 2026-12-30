import 'dart:async';

import 'package:flutter/foundation.dart';

typedef EventCallback<Data> = Future<dynamic> Function(Data data);

abstract class BaseEvent<EventType, Data> {
  EventType type;
  Data data;

  /// Constructor.
  BaseEvent(this.type, this.data);

  /// Consume this event.
  @visibleForTesting
  Future<dynamic> consume() async {
    final cb = findCallback(type);
    if (cb == null) {
      return null;
    } else {
      return cb(data);
    }
  }

  EventCallback<Data>? findCallback(EventType type);
}

abstract class BaseEventLoop<EventType, Data> {
  final List<BaseEvent<EventType, Data>> _evts = [];
  Timer? _timer;
  int _generation = 0;
  bool _started = false;

  List<BaseEvent<EventType, Data>> get evts => _evts;

  Future<void> onReady() async {
    if (_started) return;
    _started = true;
    // Poll every 100ms.
    _timer = Timer.periodic(Duration(milliseconds: 100), _handleTimer);
  }

  /// An Event is about to be consumed.
  Future<void> onPreConsume(BaseEvent<EventType, Data> evt) async {}
  /// An Event was consumed.
  Future<void> onPostConsume(BaseEvent<EventType, Data> evt) async {}
  /// Events are all handled and cleared.
  Future<void> onEventsClear() async {}
  /// Events start to consume.
  Future<void> onEventsStartConsuming() async {}
  /// An event failed to consume.
  Future<void> onEventError(BaseEvent<EventType, Data> evt, Object error,
      StackTrace stackTrace) async {}

  Future<void> _handleTimer(Timer timer) async {
    final generation = _generation;
    if (!_started || generation != _generation) {
      return;
    }
    if (_evts.isEmpty) {
      return;
    }
    timer.cancel();
    _timer = null;
    try {
      await onEventsStartConsuming();
      while (_evts.isNotEmpty) {
        if (!_started || generation != _generation) {
          return;
        }
        final evt = _evts.first;
        _evts.remove(evt);
        await onPreConsume(evt);
        if (!_started || generation != _generation) {
          return;
        }
        try {
          await evt.consume();
        } catch (error, stackTrace) {
          debugPrint('Event consume failed: $error\n$stackTrace');
          await onEventError(evt, error, stackTrace);
        }
        if (!_started || generation != _generation) {
          return;
        }
        await onPostConsume(evt);
      }
      await onEventsClear();
    } catch (error, stackTrace) {
      debugPrint('Event loop failed: $error\n$stackTrace');
    } finally {
      if (!_started || generation != _generation || _timer != null) {
        return;
      }
      _timer = Timer.periodic(Duration(milliseconds: 100), _handleTimer);
    }
  }

  Future<void> close() async {
    _started = false;
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  void pushEvent(BaseEvent<EventType, Data> evt) {
    _evts.add(evt);
  }

  void clear() {
    _evts.clear();
  }
}
