import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'ios_file_sort.dart';

class IosPageSortPreferenceRevisions {
  int _local = 0;
  int _remote = 0;

  int get local => _local;
  int get remote => _remote;

  void recordChange({required bool isLocal}) {
    if (isLocal) {
      _local++;
    } else {
      _remote++;
    }
  }

  IosPageSortPreferenceSnapshot capture() {
    return IosPageSortPreferenceSnapshot(local: _local, remote: _remote);
  }
}

class IosPageSortPreferenceSnapshot {
  const IosPageSortPreferenceSnapshot({
    required this.local,
    required this.remote,
  });

  final int local;
  final int remote;

  bool isLocalCurrent(IosPageSortPreferenceRevisions revisions) =>
      local == revisions.local;

  bool isRemoteCurrent(IosPageSortPreferenceRevisions revisions) =>
      remote == revisions.remote;
}

class IosFileSortPreferences {
  IosFileSortPreferences({Future<Directory> Function()? supportDirectory})
      : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  static final IosFileSortPreferences shared = IosFileSortPreferences();

  final Future<Directory> Function() _supportDirectory;
  Future<void> _writeQueue = Future<void>.value();

  static IosFileSortPreference defaultFor(IosFileSortView view) {
    switch (view) {
      case IosFileSortView.panelComputer:
        return const IosFileSortPreference(
          field: IosFileSortField.name,
          ascending: true,
        );
      case IosFileSortView.panelDownloaded:
        return const IosFileSortPreference(
          field: IosFileSortField.modified,
          ascending: false,
        );
      case IosFileSortView.pageLocal:
      case IosFileSortView.pageRemote:
        return const IosFileSortPreference(
          field: IosFileSortField.name,
          ascending: true,
        );
    }
  }

  Future<IosFileSortPreference> load(IosFileSortView view) async {
    final fallback = defaultFor(view);
    try {
      final file = await _preferencesFile();
      if (!await file.exists()) return fallback;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return fallback;
      final preference = IosFileSortPreference.tryParse(decoded[view.name]);
      if (preference != null && _isSupported(view, preference.field)) {
        return preference;
      }
      return fallback;
    } catch (_) {
      return fallback;
    }
  }

  Future<void> save(
    IosFileSortView view,
    IosFileSortPreference preference,
  ) async {
    final previous = _writeQueue;
    final next = Completer<void>();
    _writeQueue = next.future;
    await previous;
    try {
      final file = await _preferencesFile();
      var values = <String, Object>{};
      if (await file.exists()) {
        try {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map) {
            for (final key in IosFileSortView.values) {
              final parsed = IosFileSortPreference.tryParse(decoded[key.name]);
              if (parsed != null) values[key.name] = parsed.toJson();
            }
          }
        } catch (_) {
          values = <String, Object>{};
        }
      }
      final effective =
          _isSupported(view, preference.field) ? preference : defaultFor(view);
      values[view.name] = effective.toJson();
      final temp = File(
        '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      try {
        await temp.writeAsString(jsonEncode(values), flush: true);
        await temp.rename(file.path);
      } catch (_) {
        try {
          if (await temp.exists()) await temp.delete();
        } catch (_) {}
        rethrow;
      }
    } finally {
      next.complete();
    }
  }

  Future<File> _preferencesFile() async {
    final support = await _supportDirectory();
    return File(p.join(support.path, 'ios_file_sort_preferences.json'));
  }

  static bool _isSupported(IosFileSortView view, IosFileSortField field) {
    if (view == IosFileSortView.panelComputer ||
        view == IosFileSortView.panelDownloaded) {
      return field != IosFileSortField.type;
    }
    return true;
  }
}
