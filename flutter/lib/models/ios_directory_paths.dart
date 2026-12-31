import 'package:path/path.dart' as p;

class IosRelativeDirectoryPath {
  const IosRelativeDirectoryPath(this.segments);

  final List<String> segments;

  bool get isSourceRoot => segments.isEmpty;

  String get posixPath => segments.join('/');
}

class IosDirectoryPathValidation {
  const IosDirectoryPathValidation._({
    this.path,
    this.error,
  });

  factory IosDirectoryPathValidation.valid(IosRelativeDirectoryPath path) {
    return IosDirectoryPathValidation._(path: path);
  }

  factory IosDirectoryPathValidation.invalid(String error) {
    return IosDirectoryPathValidation._(error: error);
  }

  final IosRelativeDirectoryPath? path;
  final String? error;

  bool get isValid => path != null;
}

IosDirectoryPathValidation validateIosDirectoryDescendantPath({
  required String sourceRoot,
  required String candidatePath,
  required bool sourceIsWindows,
}) {
  if (candidatePath.trim().isEmpty) {
    return IosDirectoryPathValidation.invalid('空路径');
  }
  if (candidatePath.contains('\x00')) {
    return IosDirectoryPathValidation.invalid('包含非法 NUL 字符');
  }
  if (sourceRoot.trim().isEmpty || sourceRoot.contains('\x00')) {
    return IosDirectoryPathValidation.invalid('源目录路径无效');
  }
  if (_hasMixedSeparators(sourceRoot, sourceIsWindows) ||
      _hasMixedSeparators(candidatePath, sourceIsWindows)) {
    return IosDirectoryPathValidation.invalid('路径包含混淆的分隔符或 UNC 前缀');
  }

  final parsedSource = _parseAbsolutePath(sourceRoot, sourceIsWindows);
  if (parsedSource == null) {
    return IosDirectoryPathValidation.invalid('源目录不是受支持的绝对路径');
  }

  List<String> relativeSegments;
  if (_isAbsoluteCandidate(candidatePath, sourceIsWindows)) {
    final parsedCandidate =
        _parseAbsolutePath(candidatePath, sourceIsWindows);
    if (parsedCandidate == null) {
      return IosDirectoryPathValidation.invalid('候选路径包含无效组件或 UNC 前缀');
    }
    if (!_sameRoot(parsedSource, parsedCandidate, sourceIsWindows)) {
      return IosDirectoryPathValidation.invalid(
        '绝对路径不在所选源目录下（驱动器或根路径不一致）',
      );
    }
    if (parsedCandidate.components.length <
        parsedSource.components.length) {
      return IosDirectoryPathValidation.invalid('绝对路径不在所选源目录下');
    }
    for (var index = 0; index < parsedSource.components.length; index++) {
      if (!_sameSegment(
        parsedSource.components[index],
        parsedCandidate.components[index],
        sourceIsWindows,
      )) {
        return IosDirectoryPathValidation.invalid('绝对路径不在所选源目录下');
      }
    }
    relativeSegments =
        parsedCandidate.components.sublist(parsedSource.components.length);
  } else {
    if (sourceIsWindows &&
        (candidatePath.startsWith('\\') ||
            RegExp(r'^[A-Za-z]:').hasMatch(candidatePath))) {
      return IosDirectoryPathValidation.invalid(
        '不允许根相对路径或驱动器相对路径',
      );
    }
    final parsedRelative = _parseRelativeComponents(
      candidatePath,
      sourceIsWindows,
    );
    if (parsedRelative == null) {
      return IosDirectoryPathValidation.invalid(
        '路径包含空组件、点组件、驱动器切换或无效字符',
      );
    }
    relativeSegments = parsedRelative;
  }

  final segments = <String>[];
  for (final segment in relativeSegments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      return IosDirectoryPathValidation.invalid('路径段无效');
    }
    if (segment.contains('\x00') || segment.contains('/')) {
      return IosDirectoryPathValidation.invalid('路径段包含非法字符');
    }
    if (sourceIsWindows && _isDrivePrefixedSegment(segment)) {
      return IosDirectoryPathValidation.invalid('不允许切换驱动器');
    }
    if (!_isSafeLocalIosSegment(segment)) {
      return IosDirectoryPathValidation.invalid('路径段无法安全映射到 iOS 目录');
    }
    segments.add(segment);
  }
  return IosDirectoryPathValidation.valid(
    IosRelativeDirectoryPath(List<String>.unmodifiable(segments)),
  );
}

String? joinIosRemoteDirectoryPath(
  String base,
  List<String> relativeSegments, {
  required bool isWindows,
}) {
  if (base.trim().isEmpty || base.contains('\x00')) return null;
  final context = isWindows ? p.windows : p.posix;
  if (!context.isAbsolute(base)) return null;
  var result = context.normalize(base);
  for (final segment in relativeSegments) {
    if (!_isValidRemoteSegment(segment, isWindows)) return null;
    result = context.join(result, segment);
  }
  return result;
}

String? joinIosLocalDownloadPath(
  String stagingRoot,
  List<String> relativeSegments,
) {
  if (stagingRoot.trim().isEmpty ||
      stagingRoot.contains('\x00') ||
      !p.posix.isAbsolute(stagingRoot)) {
    return null;
  }
  var result = p.posix.normalize(stagingRoot);
  for (final segment in relativeSegments) {
    if (!_isSafeLocalIosSegment(segment)) return null;
    result = p.posix.join(result, segment);
  }
  if (!p.posix.equals(result, p.posix.normalize(stagingRoot)) &&
      !p.posix.isWithin(p.posix.normalize(stagingRoot), result)) {
    return null;
  }
  return result;
}

bool _isSafeLocalIosSegment(String segment) {
  return segment.isNotEmpty &&
      segment != '.' &&
      segment != '..' &&
      !segment.contains('/') &&
      !segment.contains('\\') &&
      !segment.contains('\x00');
}

bool _isValidRemoteSegment(String segment, bool isWindows) {
  if (!_isSafeLocalIosSegment(segment)) return false;
  if (!isWindows) {
    return true;
  }
  if (RegExp(r'[<>:"/\\|?*\x00-\x1F]').hasMatch(segment)) return false;
  if (segment.endsWith('.') || segment.endsWith(' ')) return false;
  final stem = segment.split('.').first.toUpperCase();
  final reserved = <String>{
    'CON',
    'PRN',
    'AUX',
    'NUL',
    for (var index = 1; index <= 9; index++) 'COM$index',
    for (var index = 1; index <= 9; index++) 'LPT$index',
  };
  return !reserved.contains(stem);
}

bool _hasMixedSeparators(String value, bool isWindows) {
  if (isWindows) {
    return value.contains('/') || value.startsWith(r'\\');
  }
  return value.contains('\\') || value.startsWith('//');
}

bool _isAbsoluteCandidate(String value, bool isWindows) {
  if (!isWindows) return value.startsWith('/');
  return RegExp(r'^[A-Za-z]:\\').hasMatch(value);
}

_RawAbsolutePath? _parseAbsolutePath(String value, bool isWindows) {
  if (!isWindows) {
    if (!value.startsWith('/') || value.startsWith('//')) return null;
    final rest = value.substring(1);
    if (rest.isEmpty) {
      return const _RawAbsolutePath('/', <String>[]);
    }
    final components = rest.split('/');
    if (components.any(_isInvalidRawComponent)) return null;
    return _RawAbsolutePath('/', components);
  }
  if (value.startsWith(r'\\') || value.contains('/')) return null;
  final match = RegExp(r'^([A-Za-z]:)\\').firstMatch(value);
  if (match == null) return null;
  final prefix = '${match.group(1)!.toUpperCase()}\\';
  final rest = value.substring(3);
  if (rest.isEmpty) {
    return _RawAbsolutePath(prefix, const <String>[]);
  }
  final components = rest.split('\\');
  if (components.any(_isInvalidRawComponent)) return null;
  return _RawAbsolutePath(prefix, components);
}

List<String>? _parseRelativeComponents(String value, bool isWindows) {
  if (_hasMixedSeparators(value, isWindows)) return null;
  final components =
      value.split(isWindows ? '\\' : '/').toList(growable: false);
  if (components.any(_isInvalidRawComponent)) return null;
  if (isWindows && components.any(_isDrivePrefixedSegment)) return null;
  return components;
}

bool _isInvalidRawComponent(String component) {
  return component.isEmpty || component == '.' || component == '..';
}

bool _sameRoot(
  _RawAbsolutePath source,
  _RawAbsolutePath candidate,
  bool isWindows,
) {
  if (source.prefix == candidate.prefix) return true;
  return isWindows &&
      source.prefix.toUpperCase() == candidate.prefix.toUpperCase();
}

bool _sameSegment(String left, String right, bool isWindows) {
  if (left == right) return true;
  return isWindows && left.toLowerCase() == right.toLowerCase();
}

bool _isDrivePrefixedSegment(String segment) {
  return RegExp(r'^[A-Za-z]:').hasMatch(segment);
}

class _RawAbsolutePath {
  const _RawAbsolutePath(this.prefix, this.components);

  final String prefix;
  final List<String> components;
}
