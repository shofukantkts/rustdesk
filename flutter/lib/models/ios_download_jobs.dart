import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

class IosDownloadJobRegistration {
  const IosDownloadJobRegistration({
    required this.jobId,
    required this.fileName,
    required this.temporaryPath,
    required this.targetPath,
    required this.isDirectory,
    required this.ownerToken,
    required this.sessionId,
    required this.sessionToken,
  });

  final int jobId;
  final String fileName;
  final String temporaryPath;
  final String targetPath;
  final bool isDirectory;
  final Object ownerToken;
  final UuidValue sessionId;
  final Object sessionToken;
}

/// In-process linkage between Rust transfer jobs and the Dart publish queue.
/// A job that is not present here (for example after a cold restart) must not
/// be auto-resumed because its output could not be published exclusively.
class IosDownloadJobRegistry {
  static final Map<int, IosDownloadJobRegistration> _registrations = {};

  static void register(IosDownloadJobRegistration registration) {
    _registrations[registration.jobId] = registration;
  }

  static void unregister(int jobId, {Object? ownerToken}) {
    if (ownerToken != null) {
      final existing = _registrations[jobId];
      if (existing == null ||
          !identical(existing.ownerToken, ownerToken)) {
        return;
      }
    }
    _registrations.remove(jobId);
  }

  static void unregisterOwnedBy(Object ownerToken) {
    _registrations.removeWhere(
      (_, registration) => identical(registration.ownerToken, ownerToken),
    );
  }

  static IosDownloadJobRegistration? lookup(
    int jobId, {
    Object? ownerToken,
    Object? sessionToken,
  }) {
    final registration = _registrations[jobId];
    if (ownerToken != null &&
        !identical(registration?.ownerToken, ownerToken)) {
      return null;
    }
    if (sessionToken != null &&
        !identical(registration?.sessionToken, sessionToken)) {
      return null;
    }
    return registration;
  }

  static bool canRestore({
    required int jobId,
    required String destinationPath,
    required String stagingRootPath,
    required UuidValue sessionId,
    required Object sessionToken,
    Object? ownerToken,
  }) {
    final registration = lookup(
      jobId,
      ownerToken: ownerToken,
      sessionToken: sessionToken,
    );
    if (registration == null ||
        registration.isDirectory ||
        registration.sessionId != sessionId ||
        !identical(registration.sessionToken, sessionToken)) {
      return false;
    }
    final temporaryPath = p.normalize(p.absolute(registration.temporaryPath));
    final destination = p.normalize(p.absolute(destinationPath));
    final stagingRoot = p.normalize(p.absolute(stagingRootPath));
    if (temporaryPath != destination) return false;
    if (!p.isWithin(stagingRoot, temporaryPath)) return false;
    final relative = p.relative(temporaryPath, from: stagingRoot);
    final segments = p.split(relative);
    if (segments.length != 2) return false;
    if (!segments[0].startsWith('${jobId}_')) return false;
    final fileName = segments[1];
    return fileName.isNotEmpty &&
        fileName != '.' &&
        fileName != '..' &&
        p.basename(fileName) == fileName;
  }

  @visibleForTesting
  static void resetForTesting() {
    _registrations.clear();
  }
}
