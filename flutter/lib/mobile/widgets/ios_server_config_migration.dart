import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../consts.dart';

/// Serializes default-server initialization, server settings saves and the
/// one-time P2P defaults migration so they never interleave across awaits.
class IosServerConfigMigrationCoordinator {
  static Future<void> _tail = Future<void>.value();

  static Future<T> run<T>(Future<T> Function() action) async {
    final previous = _tail;
    final gate = Completer<void>();
    _tail = gate.future;
    await previous;
    try {
      return await action();
    } finally {
      gate.complete();
    }
  }

  @visibleForTesting
  static void resetForTesting() {
    _tail = Future<void>.value();
  }
}

class IosServerConfig {
  const IosServerConfig({
    required this.rendezvousServer,
    required this.key,
    required this.relayServer,
  });

  final String rendezvousServer;
  final String key;
  final String relayServer;
}

/// Completes initialization of the built-in default hbbs and applies its
/// one-time P2P defaults without overwriting an explicit custom server.
class IosServerConfigMigration {
  IosServerConfigMigration({
    required String Function(String key) readOption,
    required String Function(String key) readLocalOption,
    FutureOr<String?> Function(String key)? readLocalOptionRaw,
    required Future<void> Function(String key, String value) writeOption,
    required Future<void> Function(String key, String value) writeLocalOption,
  })  : _readOption = readOption,
        _readLocalOption = readLocalOption,
        _readLocalOptionRaw = readLocalOptionRaw,
        _writeOption = writeOption,
        _writeLocalOption = writeLocalOption;

  static const String defaultHbbsHost = '82.109.96.193';
  static const String defaultHbbsKey = 'BGun0V9ZwxzGqqLVnWfUd0t7MTX8WUrYPAsz4cQ0PFA=';
  static const String p2pMigrationMarkerKey = 'ios-p2p-defaults-v2';
  static const String rendezvousServerKey = 'custom-rendezvous-server';
  static const String keyOptionKey = 'key';
  static const String relayServerKey = 'relay-server';

  final String Function(String key) _readOption;
  final String Function(String key) _readLocalOption;
  final FutureOr<String?> Function(String key)? _readLocalOptionRaw;
  final Future<void> Function(String key, String value) _writeOption;
  final Future<void> Function(String key, String value) _writeLocalOption;

  static const Set<String> _defaultNFallbackKeys = {
    kOptionEnableUdpPunch,
    kOptionEnableIpv6Punch,
    kOptionEnableWebrtc,
  };

  IosServerConfig _readConfig() => IosServerConfig(
        rendezvousServer: _readOption(rendezvousServerKey).trim(),
        key: _readOption(keyOptionKey).trim(),
        relayServer: _readOption(relayServerKey).trim(),
      );

  /// True when the configuration is empty, is the built-in default or is a
  /// partially written built-in default. Any explicit custom server, key or
  /// relay server marks the configuration as custom and must not be touched.
  static bool isBuiltInDefaultTarget({
    required String rendezvousServer,
    required String key,
    required String relayServer,
  }) {
    final server = rendezvousServer.trim();
    final keyValue = key.trim();
    return relayServer.trim().isEmpty &&
        (server.isEmpty || server == defaultHbbsHost) &&
        (keyValue.isEmpty || keyValue == defaultHbbsKey);
  }

  static bool _isExactDefault(IosServerConfig config) =>
      config.relayServer.isEmpty &&
      config.rendezvousServer == defaultHbbsHost &&
      config.key == defaultHbbsKey;

  bool _stillDefault() {
    final config = _readConfig();
    return _isExactDefault(config);
  }

  Future<bool> _verifyLocalOption(String key, String value) async {
    if (!_stillDefault()) return false;
    final rawReader = _readLocalOptionRaw;
    if (rawReader != null) {
      return await rawReader(key) == value;
    }
    if (value == 'N' && _defaultNFallbackKeys.contains(key)) {
      return false;
    }
    return _readLocalOption(key) == value;
  }

  /// Saves the ID server fields shown in the settings dialog without touching
  /// an explicitly configured relay server.
  static Future<void> saveIdServer({
    required String rendezvousServer,
    required String key,
    required Future<void> Function(String key, String value) writeOption,
  }) {
    return IosServerConfigMigrationCoordinator.run(() async {
      await writeOption(rendezvousServerKey, rendezvousServer.trim());
      await writeOption(keyOptionKey, key.trim());
    });
  }

  /// Returns true when the built-in default configuration is complete and the
  /// one-time P2P migration has been applied (or is not applicable because the
  /// user configured a custom server).
  Future<bool> ensureDefaultServer() async {
    var config = _readConfig();
    if (!isBuiltInDefaultTarget(
      rendezvousServer: config.rendezvousServer,
      key: config.key,
      relayServer: config.relayServer,
    )) {
      return false;
    }
    if (config.rendezvousServer != defaultHbbsHost) {
      await _writeOption(rendezvousServerKey, defaultHbbsHost);
      config = _readConfig();
      if (config.rendezvousServer != defaultHbbsHost ||
          !isBuiltInDefaultTarget(
        rendezvousServer: config.rendezvousServer,
        key: config.key,
        relayServer: config.relayServer,
      )) {
        return false;
      }
    }
    if (config.key != defaultHbbsKey) {
      await _writeOption(keyOptionKey, defaultHbbsKey);
      config = _readConfig();
      if (config.key != defaultHbbsKey ||
          !isBuiltInDefaultTarget(
        rendezvousServer: config.rendezvousServer,
        key: config.key,
        relayServer: config.relayServer,
      )) {
        return false;
      }
    }
    if (!_isExactDefault(config)) {
      return false;
    }
    if (_readLocalOption(p2pMigrationMarkerKey) == 'Y') {
      return true;
    }
    if (!_stillDefault()) return false;
    await _writeLocalOption(kOptionEnableUdpPunch, 'Y');
    if (!_stillDefault()) return false;
    await _writeLocalOption(kOptionEnableIpv6Punch, 'Y');
    if (!_stillDefault()) return false;
    await _writeLocalOption(kOptionEnableWebrtc, 'N');
    if (!_stillDefault()) return false;
    await _writeLocalOption(kOptionEnableTcpPunch, 'N');
    if (!await _verifyLocalOption(kOptionEnableUdpPunch, 'Y') ||
        !await _verifyLocalOption(kOptionEnableIpv6Punch, 'Y') ||
        !await _verifyLocalOption(kOptionEnableWebrtc, 'N') ||
        !await _verifyLocalOption(kOptionEnableTcpPunch, 'N')) {
      return false;
    }
    await _writeLocalOption(p2pMigrationMarkerKey, 'Y');
    return _readLocalOption(p2pMigrationMarkerKey) == 'Y';
  }
}
