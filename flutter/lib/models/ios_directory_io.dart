import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'ios_directory_paths.dart';

const int iosFileEntryTypeDirectory = 0;
const int iosFileEntryTypeDirectoryLink = 2;
const int iosFileEntryTypeDirectoryDrive = 3;
const int iosFileEntryTypeFile = 4;
const int iosFileEntryTypeFileLink = 5;

bool isIosFileDirectoryLinkEntryType(int entryType) {
  return entryType == iosFileEntryTypeDirectoryLink;
}

bool isIosDownloadableEntryType(int entryType) {
  return entryType == iosFileEntryTypeDirectory ||
      entryType == iosFileEntryTypeFile;
}

class IosDirectoryCreateException implements Exception {
  const IosDirectoryCreateException(
    this.message, {
    this.timedOut = false,
  });

  final String message;
  final bool timedOut;

  @override
  String toString() => message;
}

class IosLocalDirectoryEnumeration {
  const IosLocalDirectoryEnumeration({
    required this.emptyRelativePaths,
    required this.skippedSymlinks,
    required this.errors,
    this.fatalError,
  });

  final List<String> emptyRelativePaths;
  final List<String> skippedSymlinks;
  final List<String> errors;
  final String? fatalError;

  bool get isComplete => fatalError == null && errors.isEmpty;
}

class IosUploadDirectoryPreparation {
  const IosUploadDirectoryPreparation({
    required this.totalCount,
    required this.confirmedCount,
    required this.failedCount,
    required this.timeoutCount,
    required this.notSubmittedCount,
    required this.stoppedEarly,
    required this.stoppedAfterFailure,
    required this.blocked,
    required this.errors,
    required this.skippedSymlinks,
  });

  final int totalCount;
  final int confirmedCount;
  final int failedCount;
  final int timeoutCount;
  final int notSubmittedCount;
  final bool stoppedEarly;
  final bool stoppedAfterFailure;
  final bool blocked;
  final List<String> errors;
  final List<String> skippedSymlinks;

  bool get partial =>
      failedCount > 0 ||
      timeoutCount > 0 ||
      notSubmittedCount > 0 ||
      stoppedEarly ||
      stoppedAfterFailure;

  bool get canProceed => !blocked && !stoppedEarly;

  String? get errorSummary {
    if (!partial) return null;
    final detail = errors.isEmpty ? '' : '：${errors.first}';
    final counts = '已确认创建 $confirmedCount/$totalCount 个目录，'
        '$failedCount 个失败，$timeoutCount 个超时未确认，'
        '$notSubmittedCount 个未提交';
    if (stoppedEarly) {
      return '目录创建未完成：权限已撤销或会话已变更，'
          '已停止后续目录创建，$counts$detail';
    }
    if (timeoutCount > 0) {
      return '部分目录创建结果未确认：$counts$detail';
    }
    if (stoppedAfterFailure) {
      return '部分目录未能创建：已停止后续目录创建，$counts$detail';
    }
    return '部分目录未能创建：$counts$detail';
  }

  String? get warning => partial ? errorSummary : null;
}

class IosDownloadDirectoryPreparation {
  const IosDownloadDirectoryPreparation({
    required this.createdCount,
    required this.rejected,
    this.degraded = false,
    this.degradedReason,
  });

  final int createdCount;
  final List<String> rejected;
  final bool degraded;
  final String? degradedReason;

  bool get hasWarning => degraded || rejected.isNotEmpty;

  String? get warning {
    if (degraded) {
      final detail = degradedReason == null ? '' : '（$degradedReason）';
      return '远端不支持枚举空目录或读取失败$detail；'
          '已继续下载文件，空目录可能缺失';
    }
    if (rejected.isNotEmpty) {
      return '部分远端空目录路径无效或未能创建（${rejected.length} 个），'
          '已拒收：${rejected.first}';
    }
    return null;
  }
}

Future<IosLocalDirectoryEnumeration> enumerateIosLocalEmptyDirectories(
  String rootPath, {
  int maxDepth = 64,
  int maxEntries = 100000,
  bool includeHidden = true,
  bool Function(String relativePosixPath)? isProtected,
}) async {
  final emptyRelativePaths = <String>[];
  final skippedSymlinks = <String>[];
  final errors = <String>[];
  final rootType = await FileSystemEntity.type(rootPath, followLinks: false);
  if (rootType == FileSystemEntityType.link) {
    return const IosLocalDirectoryEnumeration(
      emptyRelativePaths: <String>[],
      skippedSymlinks: <String>[],
      errors: <String>[],
      fatalError: '源目录是符号链接，未枚举空目录',
    );
  }
  if (rootType != FileSystemEntityType.directory) {
    return IosLocalDirectoryEnumeration(
      emptyRelativePaths: const <String>[],
      skippedSymlinks: const <String>[],
      errors: const <String>[],
      fatalError: rootType == FileSystemEntityType.notFound
          ? '源目录不存在'
          : '源目录不是真实目录',
    );
  }

  var visitedEntries = 0;

  Future<void> visit(
    String directoryPath,
    List<String> relativeSegments,
    int depth,
  ) async {
    final relativePosix = relativeSegments.join('/');
    if (relativePosix.isNotEmpty &&
        (isProtected?.call(relativePosix) ?? false)) {
      skippedSymlinks.add(relativePosix);
      return;
    }
    if (depth > maxDepth) {
      errors.add('${relativePosix.isEmpty ? '.' : relativePosix}: 目录层级过深');
      return;
    }
    final type =
        await FileSystemEntity.type(directoryPath, followLinks: false);
    if (type == FileSystemEntityType.link) {
      skippedSymlinks.add(relativePosix.isEmpty ? '.' : relativePosix);
      return;
    }
    if (type != FileSystemEntityType.directory) {
      errors.add('${relativePosix.isEmpty ? '.' : relativePosix}: 不是真实目录');
      return;
    }
    List<FileSystemEntity> children;
    try {
      children = await Directory(directoryPath).list(followLinks: false).toList();
    } catch (error) {
      errors.add(
        '${relativePosix.isEmpty ? '.' : relativePosix}: 读取目录失败（$error）',
      );
      return;
    }
    var hasRealEntry = false;
    for (final child in children) {
      final name = p.posix.basename(child.path);
      if (name.isEmpty ||
          name == '.' ||
          name == '..' ||
          name.contains('\x00')) {
        errors.add('${relativePosix.isEmpty ? '.' : relativePosix}: 非法目录项');
        continue;
      }
      if (!includeHidden && name.startsWith('.')) {
        continue;
      }
      visitedEntries++;
      if (visitedEntries > maxEntries) {
        errors.add('${relativePosix.isEmpty ? '.' : relativePosix}: 目录项过多');
        return;
      }
      final childSegments = <String>[...relativeSegments, name];
      final childRelative = childSegments.join('/');
      if (child is Link) {
        skippedSymlinks.add(childRelative);
        continue;
      }
      if (child is Directory) {
        hasRealEntry = true;
        await visit(child.path, childSegments, depth + 1);
      } else if (child is File) {
        hasRealEntry = true;
      } else {
        errors.add('$childRelative: 不支持的条目类型');
      }
    }
    if (!hasRealEntry && relativeSegments.isNotEmpty) {
      emptyRelativePaths.add(relativePosix);
    }
  }

  await visit(rootPath, const <String>[], 0);
  return IosLocalDirectoryEnumeration(
    emptyRelativePaths: List<String>.unmodifiable(emptyRelativePaths),
    skippedSymlinks: List<String>.unmodifiable(skippedSymlinks),
    errors: List<String>.unmodifiable(errors),
  );
}

Future<IosUploadDirectoryPreparation> prepareIosUploadEmptyDirectories({
  required String localRootPath,
  required String destinationDirectoryPath,
  required String directoryName,
  required bool remoteIsWindows,
  required bool includeHidden,
  required Future<void> Function(String remotePath) createDirectory,
  required bool Function() canContinue,
  bool Function(String relativePosixPath)? isProtected,
}) async {
  final enumeration = await enumerateIosLocalEmptyDirectories(
    localRootPath,
    includeHidden: includeHidden,
    isProtected: isProtected,
  );
  final errors = <String>[
    if (enumeration.fatalError != null) enumeration.fatalError!,
    ...enumeration.errors,
  ];
  final rootPath = joinIosRemoteDirectoryPath(
    destinationDirectoryPath,
    <String>[directoryName],
    isWindows: remoteIsWindows,
  );
  if (rootPath == null) {
    errors.add('无法构造远端根目录路径');
  }
  final targets = <String>[];
  if (enumeration.fatalError == null && rootPath != null) {
    targets.add(rootPath);
    for (final relative in enumeration.emptyRelativePaths) {
      final segments = relative.split('/');
      final remotePath = joinIosRemoteDirectoryPath(
        rootPath,
        segments,
        isWindows: remoteIsWindows,
      );
      if (remotePath == null) {
        errors.add('$relative: 远端目录名无效');
        continue;
      }
      if (!targets.contains(remotePath)) targets.add(remotePath);
    }
  }

  var confirmed = 0;
  var failed = errors.length;
  var timeouts = 0;
  var notSubmitted = 0;
  var stoppedEarly = false;
  var stoppedAfterFailure = false;
  final total = targets.length + errors.length;
  final blocked = enumeration.fatalError != null || rootPath == null;
  if (blocked) {
    notSubmitted = targets.length;
  } else {
    for (var index = 0; index < targets.length; index++) {
      if (!canContinue()) {
        stoppedEarly = true;
        notSubmitted += targets.length - index;
        break;
      }
      var stoppedByFailure = false;
      try {
        await createDirectory(targets[index]);
        confirmed++;
      } catch (error) {
        if (error is IosDirectoryCreateException && error.timedOut) {
          timeouts++;
        } else {
          failed++;
        }
        errors.add('${targets[index]}: $error');
        stoppedAfterFailure = true;
        notSubmitted += targets.length - index - 1;
        stoppedByFailure = true;
      }
      if (!canContinue()) {
        stoppedEarly = true;
        if (!stoppedByFailure) {
          notSubmitted += targets.length - index - 1;
        }
      }
      if (stoppedByFailure || stoppedEarly) break;
    }
  }
  if (!blocked && !canContinue()) {
    stoppedEarly = true;
  }
  return IosUploadDirectoryPreparation(
    totalCount: total,
    confirmedCount: confirmed,
    failedCount: failed,
    timeoutCount: timeouts,
    notSubmittedCount: notSubmitted,
    stoppedEarly: stoppedEarly,
    stoppedAfterFailure: stoppedAfterFailure,
    blocked: blocked,
    errors: List<String>.unmodifiable(errors),
    skippedSymlinks: enumeration.skippedSymlinks,
  );
}

Future<IosDownloadDirectoryPreparation>
    readAndPrepareIosDownloadDirectories({
  required String sourceRoot,
  required bool sourceIsWindows,
  required String stagingRoot,
  required Future<List<String>> Function() readEmptyDirs,
  Future<void> Function(String localPath)? createDirectory,
}) async {
  List<String> returnedPaths;
  try {
    returnedPaths = await readEmptyDirs();
  } catch (error) {
    debugPrint(
      'Remote empty directory enumeration failed for $sourceRoot: $error',
    );
    return IosDownloadDirectoryPreparation(
      createdCount: 0,
      rejected: const <String>[],
      degraded: true,
      degradedReason: '$error',
    );
  }
  return prepareIosDownloadStagingDirectories(
    sourceRoot: sourceRoot,
    sourceIsWindows: sourceIsWindows,
    stagingRoot: stagingRoot,
    emptyDirectoryPaths: returnedPaths,
    createDirectory: createDirectory,
  );
}

Future<IosDownloadDirectoryPreparation>
    prepareIosDownloadStagingDirectories({
  required String sourceRoot,
  required bool sourceIsWindows,
  required String stagingRoot,
  required Iterable<String> emptyDirectoryPaths,
  Future<void> Function(String localPath)? createDirectory,
}) async {
  final rejected = <String>[];
  final created = <String>{};
  for (final rawPath in emptyDirectoryPaths) {
    final validation = validateIosDirectoryDescendantPath(
      sourceRoot: sourceRoot,
      candidatePath: rawPath,
      sourceIsWindows: sourceIsWindows,
    );
    if (!validation.isValid) {
      final description = rawPath.isEmpty ? '(空)' : rawPath;
      rejected.add('$description: ${validation.error}');
      debugPrint(
        'Rejected remote empty directory path "$description": '
        '${validation.error}',
      );
      continue;
    }
    final relative = validation.path!;
    if (relative.isSourceRoot) continue;
    final localPath = joinIosLocalDownloadPath(stagingRoot, relative.segments);
    if (localPath == null) {
      rejected.add('$rawPath: 无法安全映射到私有暂存目录');
      debugPrint(
        'Rejected remote empty directory path "$rawPath": '
        'cannot map safely into private staging',
      );
      continue;
    }
    final normalizedRoot = p.posix.normalize(stagingRoot);
    final normalizedLocal = p.posix.normalize(localPath);
    if (!p.posix.isWithin(normalizedRoot, normalizedLocal)) {
      rejected.add('$rawPath: 映射结果不在私有暂存目录内');
      debugPrint(
        'Rejected remote empty directory path "$rawPath": '
        'mapped path escapes private staging',
      );
      continue;
    }
    if (!created.add(normalizedLocal)) continue;
    try {
      if (createDirectory != null) {
        await createDirectory(normalizedLocal);
      } else {
        await Directory(normalizedLocal).create(recursive: true);
      }
    } catch (error) {
      created.remove(normalizedLocal);
      rejected.add('$rawPath: 创建暂存目录失败（$error）');
      debugPrint(
        'Failed to create staged empty directory $normalizedLocal: $error',
      );
    }
  }
  return IosDownloadDirectoryPreparation(
    createdCount: created.length,
    rejected: List<String>.unmodifiable(rejected),
  );
}
