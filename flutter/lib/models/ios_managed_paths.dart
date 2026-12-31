import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Path checks used before local deletions on iOS so aliases and symlinks
/// cannot route a generic delete into the managed downloads directory.
class IosManagedDownloadsPathGuard {
  static String? resolveCanonicalPath(String path) {
    if (path.isEmpty) return null;
    try {
      return p.normalize(File(path).resolveSymbolicLinksSync());
    } on FileSystemException {
      final parent = p.dirname(path);
      if (parent == path || parent.isEmpty) return null;
      final resolvedParent = resolveCanonicalPath(parent);
      if (resolvedParent == null) return null;
      final base = p.basename(path);
      if (base.isEmpty) return null;
      return p.normalize(p.join(resolvedParent, base));
    } catch (_) {
      return null;
    }
  }

  static bool touchesResolvedRoot({
    required String rootCanonical,
    required String candidateCanonical,
  }) {
    return p.equals(candidateCanonical, rootCanonical) ||
        p.isWithin(rootCanonical, candidateCanonical) ||
        p.isWithin(candidateCanonical, rootCanonical);
  }

  static bool _isAtOrInsideRoot({
    required String rootCanonical,
    required String candidateCanonical,
  }) {
    return p.equals(candidateCanonical, rootCanonical) ||
        p.isWithin(rootCanonical, candidateCanonical);
  }

  static List<String> _ancestors(String path) {
    final ancestors = <String>[];
    var current = p.normalize(path);
    while (current.isNotEmpty) {
      ancestors.add(current);
      final parent = p.dirname(current);
      if (parent == current || parent.isEmpty) break;
      current = parent;
    }
    return ancestors;
  }

  static Future<String?> managedDeleteBlockReason(
    Iterable<String> paths, {
    String? documentsPath,
  }) async {
    final documents =
        documentsPath ?? (await getApplicationDocumentsDirectory()).path;
    final rawRoot = p.normalize(p.join(documents, 'RustDeskDownloads'));
    final root = resolveCanonicalPath(rawRoot);
    if (root == null) {
      return '无法安全确认受管下载目录，已阻止本地删除';
    }
    for (final raw in paths) {
      if (raw.isEmpty) {
        return '无法安全确认本地删除路径，已阻止删除';
      }
      final normalizedRaw = p.normalize(raw);
      final candidate = resolveCanonicalPath(normalizedRaw);
      if (candidate == null) {
        return '无法安全确认本地删除路径，已阻止删除';
      }
      if (touchesResolvedRoot(
        rootCanonical: root,
        candidateCanonical: candidate,
      )) {
        return '受管下载目录中的项目只能通过安全删除入口处理';
      }
      for (final ancestor in _ancestors(normalizedRaw)) {
        if (_isAtOrInsideRoot(
              rootCanonical: root,
              candidateCanonical: ancestor,
            ) ||
            _isAtOrInsideRoot(
              rootCanonical: rawRoot,
              candidateCanonical: ancestor,
            )) {
          return '受管下载目录中的项目只能通过安全删除入口处理';
        }
        final resolvedAncestor = resolveCanonicalPath(ancestor);
        if (resolvedAncestor != null &&
            (_isAtOrInsideRoot(
                  rootCanonical: root,
                  candidateCanonical: resolvedAncestor,
                ) ||
                _isAtOrInsideRoot(
                  rootCanonical: rawRoot,
                  candidateCanonical: resolvedAncestor,
                ))) {
          return '受管下载目录中的项目只能通过安全删除入口处理';
        }
      }
      for (final ancestor in _ancestors(candidate)) {
        if (_isAtOrInsideRoot(
          rootCanonical: root,
          candidateCanonical: ancestor,
        )) {
          return '受管下载目录中的项目只能通过安全删除入口处理';
        }
      }
    }
    return null;
  }

  /// Whether [entryPath] names a real, non-link regular file whose direct
  /// parent directory resolves to [rootCanonical]. A link outside the managed
  /// root that points at a managed file, or a link inside it, must never be
  /// treated as a managed entry to delete by resolved basename.
  static bool isDirectManagedRegularEntry({
    required String rootCanonical,
    required String entryPath,
  }) {
    final normalized = p.normalize(entryPath);
    final name = p.basename(normalized);
    if (name.isEmpty || name == '.' || name == '..') return false;
    final resolvedParent = resolveCanonicalPath(p.dirname(normalized));
    if (resolvedParent == null || !p.equals(resolvedParent, rootCanonical)) {
      return false;
    }
    return FileSystemEntity.typeSync(normalized, followLinks: false) ==
        FileSystemEntityType.file;
  }
}
