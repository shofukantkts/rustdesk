import 'dart:io';

import 'package:flutter_hbb/mobile/widgets/ios_wallpaper_cache.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pngHeader = <int>[
    0x89,
    0x50,
    0x4e,
    0x47,
    0x0d,
    0x0a,
    0x1a,
    0x0a,
  ];
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'ios_wallpaper_cache_test_',
    );
  });

  tearDown(() async {
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  test('reads custom, then Linux, then deterministic legacy fallback',
      () async {
    final legacy = File('${directory.path}/host_linux.jpg');
    await legacy.writeAsBytes(<int>[1]);
    final cache = IosWallpaperCache.forTesting(directory);
    await cache.ensureLoaded();

    expect(
      cache.fileForGroup('host:linux')?.path,
      legacy.path,
    );

    expect(
      await cache.saveLinuxBytes(
        groupId: 'host:linux',
        version: '7',
        bytes: pngHeader,
      ),
      isTrue,
    );
    final linuxFile = cache.fileForGroup('host:linux');
    expect(linuxFile, isNotNull);
    expect(linuxFile!.path, isNot(legacy.path));
    expect(cache.linuxVersionForGroup('host:linux'), '7');

    expect(
      await cache.saveCustomBytes(
        groupId: 'host:linux',
        bytes: <int>[2, 3, 4],
        name: 'custom.jpg',
      ),
      isTrue,
    );
    final customFile = cache.fileForGroup('host:linux');
    expect(customFile, isNotNull);
    expect(customFile!.path, endsWith('.jpg'));

    expect(await cache.clearCustom('host:linux'), isTrue);
    expect(cache.fileForGroup('host:linux')?.path, linuxFile.path);
    expect(legacy.existsSync(), isTrue);
  });

  test('uses modification time and filename for legacy ties', () async {
    final jpg = File('${directory.path}/host.jpg');
    final png = File('${directory.path}/host.png');
    await jpg.writeAsBytes(<int>[1]);
    await png.writeAsBytes(<int>[2]);
    final timestamp = DateTime.utc(2026, 12, 31, 12);
    await jpg.setLastModified(timestamp);
    await png.setLastModified(timestamp);

    final cache = IosWallpaperCache.forTesting(directory);
    await cache.ensureLoaded();

    expect(cache.fileForGroup('host')?.path, jpg.path);

    await png.setLastModified(timestamp.add(const Duration(seconds: 1)));
    final newerCache = IosWallpaperCache.forTesting(directory);
    await newerCache.ensureLoaded();
    expect(newerCache.fileForGroup('host')?.path, png.path);
  });

  test('versioned replacements use new paths and clean same-source files',
      () async {
    final cache = IosWallpaperCache.forTesting(directory);
    await cache.ensureLoaded();

    expect(
      await cache.saveLinuxBytes(
        groupId: 'group-a',
        version: '1',
        bytes: pngHeader,
      ),
      isTrue,
    );
    final firstLinux = cache.fileForGroup('group-a')!;
    expect(
      await cache.saveLinuxBytes(
        groupId: 'group-a',
        version: '1',
        bytes: pngHeader,
      ),
      isTrue,
    );
    final secondLinux = cache.fileForGroup('group-a')!;

    expect(secondLinux.path, isNot(firstLinux.path));
    expect(await firstLinux.exists(), isFalse);
    expect(await secondLinux.exists(), isTrue);

    expect(
      await cache.saveCustomBytes(
        groupId: 'group-a',
        bytes: <int>[1],
        name: 'first.jpg',
      ),
      isTrue,
    );
    final firstCustom = cache.fileForGroup('group-a')!;
    expect(
      await cache.saveCustomBytes(
        groupId: 'group-a',
        bytes: <int>[2],
        name: 'second.png',
      ),
      isTrue,
    );
    final secondCustom = cache.fileForGroup('group-a')!;

    expect(secondCustom.path, isNot(firstCustom.path));
    expect(await firstCustom.exists(), isFalse);
    expect(await secondCustom.exists(), isTrue);
    expect(await secondLinux.exists(), isTrue);
  });

  test('a pending custom write prevents an in-flight Linux commit', () async {
    final cache = IosWallpaperCache.forTesting(directory);
    await cache.ensureLoaded();
    expect(
      await cache.saveLinuxBytes(
        groupId: 'group-a',
        version: '1',
        bytes: pngHeader,
      ),
      isTrue,
    );

    final linuxWrite = cache.saveLinuxBytes(
      groupId: 'group-a',
      version: '2',
      bytes: pngHeader,
    );
    final customWrite = cache.saveCustomBytes(
      groupId: 'group-a',
      bytes: <int>[3, 4, 5],
      name: 'chosen.png',
    );

    expect(await linuxWrite, isFalse);
    expect(await customWrite, isTrue);
    expect(cache.linuxVersionForGroup('group-a'), '1');
    expect(cache.hasCustomForGroup('group-a'), isTrue);
  });
}
