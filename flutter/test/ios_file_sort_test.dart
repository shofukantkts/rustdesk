import 'dart:convert';
import 'dart:io';

import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/ios_file_sort.dart';
import 'package:flutter_hbb/models/ios_file_sort_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Entry _entry({
  required String name,
  String? path,
  int modified = 0,
  int size = 0,
  int type = 4,
}) {
  return Entry()
    ..name = name
    ..path = path ?? '/dir/$name'
    ..modifiedTime = modified
    ..size = size
    ..entryType = type;
}

IosFileSortKey _key(Entry entry) => IosFileSortKey(
      name: entry.name,
      path: entry.path,
      size: entry.size,
      modifiedTime: entry.modifiedTime > 0 ? entry.modifiedTime : null,
      isDirectory: entry.isDirectory,
      isDrive: entry.isDrive,
    );

List<String> _names(
  List<Entry> entries,
  IosFileSortField field,
  bool ascending,
) {
  return sortIosFileItems(
    entries,
    field: field,
    ascending: ascending,
    keyOf: _key,
  ).map((entry) => entry.name).toList();
}

void main() {
  test('name and size sorting keep directories first in both directions', () {
    final entries = [
      _entry(name: 'zeta.txt', size: 5),
      _entry(name: 'alpha.txt', size: 5),
      _entry(name: 'beta.txt', size: 20),
      _entry(name: 'z-folder', type: 0),
      _entry(name: 'a-folder', type: 0),
    ];

    expect(
      _names(entries, IosFileSortField.name, true),
      ['a-folder', 'z-folder', 'alpha.txt', 'beta.txt', 'zeta.txt'],
    );
    expect(
      _names(entries, IosFileSortField.name, false),
      ['z-folder', 'a-folder', 'zeta.txt', 'beta.txt', 'alpha.txt'],
    );
    expect(
      _names(entries, IosFileSortField.size, true),
      ['a-folder', 'z-folder', 'alpha.txt', 'zeta.txt', 'beta.txt'],
    );
    expect(
      _names(entries, IosFileSortField.size, false),
      ['a-folder', 'z-folder', 'beta.txt', 'alpha.txt', 'zeta.txt'],
    );
  });

  test('missing dates stay at each group tail and ties use name then path', () {
    final entries = [
      _entry(name: 'missing-file', modified: 0),
      _entry(name: 'old-file', modified: 100),
      _entry(name: 'new-file', modified: 200),
      _entry(name: 'tie-b', path: '/b/tie', modified: 150),
      _entry(name: 'tie-a', path: '/a/tie', modified: 150),
      _entry(name: 'missing-dir', type: 0, modified: -1),
      _entry(name: 'dated-dir', type: 0, modified: 50),
      _entry(name: 'other-dir', type: 0, modified: 50),
    ];

    expect(
      _names(entries, IosFileSortField.modified, false),
      [
        'dated-dir',
        'other-dir',
        'missing-dir',
        'new-file',
        'tie-a',
        'tie-b',
        'old-file',
        'missing-file',
      ],
    );
    expect(
      _names(entries, IosFileSortField.modified, true),
      [
        'dated-dir',
        'other-dir',
        'missing-dir',
        'old-file',
        'tie-a',
        'tie-b',
        'new-file',
        'missing-file',
      ],
    );
  });

  test('type sorting stays deterministic in both directions', () {
    final entries = [
      _entry(name: 'photo.png'),
      _entry(name: 'notes.txt'),
      _entry(name: 'data.bin'),
      _entry(name: 'folder', type: 0),
    ];

    expect(
      _names(entries, IosFileSortField.type, true),
      ['folder', 'data.bin', 'photo.png', 'notes.txt'],
    );
    expect(
      _names(entries, IosFileSortField.type, false),
      ['folder', 'notes.txt', 'photo.png', 'data.bin'],
    );
  });

  test('iOS FileDirectory grouping sorts files and drives independently', () {
    final directory = FileDirectory()
      ..path = '/root'
      ..entries = [
        _entry(name: 'new.txt', modified: 300),
        _entry(name: 'missing.txt'),
        _entry(name: 'old.txt', modified: 100),
        _entry(name: 'drive', type: 3, modified: 50),
        _entry(name: 'folder', type: 0, modified: 200),
      ];

    directory.format(
      false,
      sort: SortBy.modified,
      ascending: false,
      iosGrouping: true,
    );

    expect(
      directory.entries.map((entry) => entry.name),
      ['folder', 'drive', 'new.txt', 'old.txt', 'missing.txt'],
    );
  });

  test('four independent iOS sort views persist and damaged values fall back',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_file_sort_preferences_',
    );
    final preferences = IosFileSortPreferences(
      supportDirectory: () async => root,
    );
    try {
      const saved = <IosFileSortView, IosFileSortPreference>{
        IosFileSortView.panelComputer: IosFileSortPreference(
          field: IosFileSortField.size,
          ascending: false,
        ),
        IosFileSortView.panelDownloaded: IosFileSortPreference(
          field: IosFileSortField.name,
          ascending: true,
        ),
        IosFileSortView.pageLocal: IosFileSortPreference(
          field: IosFileSortField.modified,
          ascending: false,
        ),
        IosFileSortView.pageRemote: IosFileSortPreference(
          field: IosFileSortField.type,
          ascending: false,
        ),
      };
      for (final entry in saved.entries) {
        await preferences.save(entry.key, entry.value);
      }
      for (final entry in saved.entries) {
        final loaded = await preferences.load(entry.key);
        expect(loaded.field, entry.value.field);
        expect(loaded.ascending, entry.value.ascending);
      }

      final file = File(
        p.join(root.path, 'ios_file_sort_preferences.json'),
      );
      await file.writeAsString(
        jsonEncode({
          'panelComputer': {
            'field': 'obsolete-field',
            'ascending': false,
          },
          'pageLocal': {
            'field': 'size',
            'ascending': false,
          },
          'pageRemote': 'broken',
          'panelDownloaded': {
            'field': 'type',
            'ascending': true,
          },
        }),
      );

      final computer = await preferences.load(IosFileSortView.panelComputer);
      expect(computer.field, IosFileSortField.name);
      expect(computer.ascending, isTrue);
      final local = await preferences.load(IosFileSortView.pageLocal);
      expect(local.field, IosFileSortField.size);
      expect(local.ascending, isFalse);
      final remote = await preferences.load(IosFileSortView.pageRemote);
      expect(remote.field, IosFileSortField.name);
      expect(remote.ascending, isTrue);
      final downloaded =
          await preferences.load(IosFileSortView.panelDownloaded);
      expect(downloaded.field, IosFileSortField.modified);
      expect(downloaded.ascending, isFalse);

      await file.writeAsString('{not-json');
      final computerFallback =
          await preferences.load(IosFileSortView.panelComputer);
      expect(computerFallback.field, IosFileSortField.name);
      expect(computerFallback.ascending, isTrue);
    } finally {
      await root.delete(recursive: true);
    }
  });

  test('drives only group with directories when isDrive is passed', () {
    final entries = [
      _entry(name: 'zeta-drive', type: 3),
      _entry(name: 'alpha.txt'),
    ];
    List<String> names({required bool driveFlag}) {
      return sortIosFileItems(
        entries,
        field: IosFileSortField.name,
        ascending: true,
        keyOf: (entry) => IosFileSortKey(
          name: entry.name,
          path: entry.path,
          size: entry.size,
          modifiedTime: null,
          isDirectory: entry.isDirectory,
          isDrive: driveFlag && entry.isDrive,
        ),
      ).map((entry) => entry.name).toList();
    }

    expect(names(driveFlag: true), ['zeta-drive', 'alpha.txt']);
    expect(names(driveFlag: false), ['alpha.txt', 'zeta-drive']);
  });

  test('page sort preference revisions are tracked per side', () {
    final revisions = IosPageSortPreferenceRevisions();
    final snapshot = revisions.capture();
    expect(snapshot.isLocalCurrent(revisions), isTrue);
    expect(snapshot.isRemoteCurrent(revisions), isTrue);

    revisions.recordChange(isLocal: true);
    expect(snapshot.isLocalCurrent(revisions), isFalse);
    expect(snapshot.isRemoteCurrent(revisions), isTrue);

    revisions.recordChange(isLocal: false);
    expect(snapshot.isRemoteCurrent(revisions), isFalse);

    final second = revisions.capture();
    revisions.recordChange(isLocal: true);
    expect(second.isLocalCurrent(revisions), isFalse);
    expect(second.isRemoteCurrent(revisions), isTrue);
  });

  test('preferences replace the file atomically without temp leftovers',
      () async {
    final root = await Directory.systemTemp.createTemp(
      'ios_file_sort_atomic_',
    );
    final preferences = IosFileSortPreferences(
      supportDirectory: () async => root,
    );
    try {
      await Future.wait([
        preferences.save(
          IosFileSortView.pageLocal,
          const IosFileSortPreference(
            field: IosFileSortField.size,
            ascending: false,
          ),
        ),
        preferences.save(
          IosFileSortView.pageRemote,
          const IosFileSortPreference(
            field: IosFileSortField.modified,
            ascending: true,
          ),
        ),
        preferences.save(
          IosFileSortView.panelComputer,
          const IosFileSortPreference(
            field: IosFileSortField.name,
            ascending: false,
          ),
        ),
      ]);

      final entries = await root
          .list(followLinks: false)
          .map((entity) => p.basename(entity.path))
          .toList();
      expect(entries, ['ios_file_sort_preferences.json']);
      final decoded = jsonDecode(
        await File(p.join(root.path, 'ios_file_sort_preferences.json'))
            .readAsString(),
      ) as Map;
      expect(
        decoded.keys.toSet(),
        {'pageLocal', 'pageRemote', 'panelComputer'},
      );
      expect(
        (await preferences.load(IosFileSortView.pageLocal)).field,
        IosFileSortField.size,
      );
      expect(
        (await preferences.load(IosFileSortView.pageRemote)).ascending,
        isTrue,
      );
    } finally {
      await root.delete(recursive: true);
    }
  });
}
