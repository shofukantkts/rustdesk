import UIKit
import Flutter
import Network
import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import QuickLook
import UniformTypeIdentifiers
import Darwin

private struct IosFilesBridgeFailure: Error {
  let code: String
  let message: String
  let details: Any?

  var flutterError: FlutterError {
    FlutterError(code: code, message: message, details: details)
  }
}

private struct IosManagedFileIdentity {
  let device: Int64
  let inode: Int64
  let size: Int64
  let mtimeSec: Int64
  let mtimeNsec: Int64

  init(
    device: Int64,
    inode: Int64,
    size: Int64,
    mtimeSec: Int64,
    mtimeNsec: Int64
  ) {
    self.device = device
    self.inode = inode
    self.size = size
    self.mtimeSec = mtimeSec
    self.mtimeNsec = mtimeNsec
  }

  init(fileStat: stat) {
    device = Int64(fileStat.st_dev)
    inode = Int64(fileStat.st_ino)
    size = Int64(fileStat.st_size)
    mtimeSec = Int64(fileStat.st_mtimespec.tv_sec)
    mtimeNsec = Int64(fileStat.st_mtimespec.tv_nsec)
  }

  init?(arguments: [String: Any]) {
    guard let device = (arguments["dev"] as? NSNumber)?.int64Value,
      let inode = (arguments["ino"] as? NSNumber)?.int64Value,
      let size = (arguments["size"] as? NSNumber)?.int64Value,
      let mtimeSec = (arguments["mtimeSec"] as? NSNumber)?.int64Value,
      let mtimeNsec = (arguments["mtimeNsec"] as? NSNumber)?.int64Value
    else {
      return nil
    }
    self.device = device
    self.inode = inode
    self.size = size
    self.mtimeSec = mtimeSec
    self.mtimeNsec = mtimeNsec
  }

  func matches(_ other: IosManagedFileIdentity) -> Bool {
    device == other.device &&
      inode == other.inode &&
      size == other.size &&
      mtimeSec == other.mtimeSec &&
      mtimeNsec == other.mtimeNsec
  }

  var dictionary: [String: Any] {
    [
      "dev": NSNumber(value: device),
      "ino": NSNumber(value: inode),
      "size": NSNumber(value: size),
      "mtimeSec": NSNumber(value: mtimeSec),
      "mtimeNsec": NSNumber(value: mtimeNsec),
    ]
  }
}

private func openNoFollow(
  _ url: URL,
  flags: Int32
) -> (fd: Int32, error: Int32) {
  url.withUnsafeFileSystemRepresentation { path in
    guard let path = path else {
      return (-1, EINVAL)
    }
    let fd = open(path, flags)
    if fd >= 0 {
      return (fd, 0)
    }
    return (-1, errno)
  }
}

private func createDirectoryNoFollow(
  parentFD: Int32,
  name: String,
  mode: mode_t
) -> (result: Int32, error: Int32) {
  name.withCString { entry in
    let result = mkdirat(parentFD, entry, mode)
    if result == 0 {
      return (0, 0)
    }
    return (result, errno)
  }
}

private func openDirectoryNoFollow(
  parentFD: Int32,
  name: String
) -> (fd: Int32, error: Int32) {
  let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
  return name.withCString { entry in
    let fd = openat(parentFD, entry, flags)
    if fd >= 0 {
      return (fd, 0)
    }
    return (-1, errno)
  }
}

private func statDescriptor(_ fd: Int32) -> (value: stat?, error: Int32) {
  var info = stat()
  if fstat(fd, &info) == 0 {
    return (info, 0)
  }
  return (nil, errno)
}

private func statEntry(
  dirFD: Int32,
  name: String,
  followLinks: Bool
) -> (value: stat?, error: Int32) {
  var info = stat()
  return name.withCString { entry in
    let result = fstatat(
      dirFD,
      entry,
      &info,
      followLinks ? 0 : AT_SYMLINK_NOFOLLOW
    )
    if result == 0 {
      return (info, 0)
    }
    return (nil, errno)
  }
}

private func iosFilesIOFailure(
  operation: String,
  errorNumber: Int32,
  codeOverride: String? = nil
) -> IosFilesBridgeFailure {
  let code: String
  switch errorNumber {
  case EEXIST:
    code = "eexist"
  case EXDEV:
    code = "exdev"
  case EACCES, EPERM:
    code = "permission_denied"
  case ENOSPC, EDQUOT:
    code = "no_space"
  case ENOENT:
    code = "missing"
  case ELOOP, ENOTDIR:
    code = "invalid_entry"
  case EINVAL, ENOTSUP:
    code = "exclusive_rename_unsupported"
  default:
    code = "io_error"
  }
  let systemMessage = String(cString: strerror(errorNumber))
  return IosFilesBridgeFailure(
    code: codeOverride ?? code,
    message: "\(operation) failed (errno \(errorNumber)): \(systemMessage)",
    details: ["errno": Int(errorNumber)]
  )
}

private func moveEntryExclusive(
  sourceDirectory: Int32,
  sourceName: String,
  destinationDirectory: Int32,
  destinationName: String
) -> Int32 {
  sourceName.withCString { source in
    destinationName.withCString { destination in
      let result = renameatx_np(
        sourceDirectory,
        source,
        destinationDirectory,
        destination,
        UInt32(RENAME_EXCL)
      )
      if result == 0 {
        return 0
      }
      return errno
    }
  }
}

private final class IosExportSnapshot {
  private let lock = NSLock()
  private let directoryURL: URL
  private var discarded = false

  init(directoryURL: URL) {
    self.directoryURL = directoryURL
  }

  func discard() {
    lock.lock()
    let shouldRemove = !discarded
    discarded = true
    lock.unlock()
    if shouldRemove {
      try? FileManager.default.removeItem(at: directoryURL)
    }
  }

  deinit {
    discard()
  }
}

private struct IosPresentationFile {
  let url: URL
  let snapshot: IosExportSnapshot?
}

private enum IosManagedFileStorage {
  private static let downloadsDirectoryName = "RustDeskDownloads"
  private static let quarantineDirectoryName = "RustDeskQuarantine"
  private static let quarantineManifestName = ".manifest.json"
  private static let exportSnapshotsDirectoryName = "export_snapshots"
  private static let maxQuarantineNameAttempts = 16
  private static let maxManifestBytes = 4 * 1024 * 1024
  private static let maxDirectoryPublishAttempts = 1000
  private static let maxDirectoryStagingDepth = 64

  private struct QuarantineRecord: Codable {
    let quarantineName: String
    let originalName: String
    let dev: Int64
    let ino: Int64
    let size: Int64
    let mtimeSec: Int64
    let mtimeNsec: Int64
    let timestamp: Double

    init(
      quarantineName: String,
      originalName: String,
      identity: IosManagedFileIdentity,
      timestamp: Double
    ) {
      self.quarantineName = quarantineName
      self.originalName = originalName
      dev = identity.device
      ino = identity.inode
      size = identity.size
      mtimeSec = identity.mtimeSec
      mtimeNsec = identity.mtimeNsec
      self.timestamp = timestamp
    }

    var identity: IosManagedFileIdentity {
      IosManagedFileIdentity(
        device: dev,
        inode: ino,
        size: size,
        mtimeSec: mtimeSec,
        mtimeNsec: mtimeNsec
      )
    }

    var dictionary: [String: Any] {
      [
        "quarantineName": quarantineName,
        "originalName": originalName,
        "dev": NSNumber(value: dev),
        "ino": NSNumber(value: ino),
        "size": NSNumber(value: size),
        "mtimeSec": NSNumber(value: mtimeSec),
        "mtimeNsec": NSNumber(value: mtimeNsec),
        "timestamp": NSNumber(value: timestamp),
      ]
    }
  }

  private static func documentsDirectoryURL() throws -> URL {
    guard
      let documents = FileManager.default.urls(
        for: .documentDirectory,
        in: .userDomainMask
      ).first
    else {
      throw IosFilesBridgeFailure(
        code: "missing_documents",
        message: "The app Documents directory is unavailable",
        details: nil
      )
    }
    return documents
  }

  private static func documentsDownloadsURL() throws -> URL {
    return try documentsDirectoryURL().appendingPathComponent(
      downloadsDirectoryName,
      isDirectory: true
    )
  }

  private static func applicationSupportURL() throws -> URL {
    return try FileManager.default.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )
  }

  private static func validBaseName(_ name: String) -> Bool {
    !name.isEmpty &&
      name != "." &&
      name != ".." &&
      !name.contains("/") &&
      !name.contains("\0")
  }

  private static func isRegularFile(_ fileStat: stat) -> Bool {
    (fileStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
  }

  private static func isDirectory(_ fileStat: stat) -> Bool {
    (fileStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
  }

  private static func openTrustedDirectory(
    _ url: URL,
    operation: String
  ) throws -> Int32 {
    let opened = openNoFollow(
      url,
      flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    )
    if opened.fd < 0 {
      throw iosFilesIOFailure(
        operation: operation,
        errorNumber: opened.error
      )
    }
    return opened.fd
  }

  private static func openDownloadsRoot(
    documentsFD: Int32,
    createIfMissing: Bool
  ) -> (fd: Int32, error: Int32) {
    var opened = openDirectoryNoFollow(
      parentFD: documentsFD,
      name: downloadsDirectoryName
    )
    if opened.fd < 0 && opened.error == ENOENT && createIfMissing {
      let created = createDirectoryNoFollow(
        parentFD: documentsFD,
        name: downloadsDirectoryName,
        mode: 0o700
      )
      if created.result != 0 && created.error != EEXIST {
        return (-1, created.error)
      }
      opened = openDirectoryNoFollow(
        parentFD: documentsFD,
        name: downloadsDirectoryName
      )
    }
    return opened
  }

  private static func openDirectoryChain(
    parentFD: Int32,
    components: [String]
  ) -> (fd: Int32, error: Int32) {
    guard !components.isEmpty else {
      return (-1, EINVAL)
    }
    var current = parentFD
    var ownsCurrent = false
    for component in components {
      guard validBaseName(component) else {
        if ownsCurrent {
          _ = close(current)
        }
        return (-1, EINVAL)
      }
      let opened = openDirectoryNoFollow(
        parentFD: current,
        name: component
      )
      if ownsCurrent {
        _ = close(current)
      }
      if opened.fd < 0 {
        return (-1, opened.error)
      }
      current = opened.fd
      ownsCurrent = true
    }
    return (current, 0)
  }

  private static func openOrCreateDirectoryNoFollow(
    parentFD: Int32,
    name: String,
    mode: mode_t
  ) -> (fd: Int32, error: Int32) {
    guard validBaseName(name), !name.contains("\\") else {
      return (-1, EINVAL)
    }
    var opened = openDirectoryNoFollow(parentFD: parentFD, name: name)
    if opened.fd < 0 && opened.error == ENOENT {
      let created = createDirectoryNoFollow(
        parentFD: parentFD,
        name: name,
        mode: mode
      )
      if created.result != 0 && created.error != EEXIST {
        return (-1, created.error)
      }
      opened = openDirectoryNoFollow(parentFD: parentFD, name: name)
    }
    return opened
  }

  private static func stagedDownloadPathComponents(
    _ rawPath: String
  ) throws -> (supportURL: URL, components: [String]) {
    guard !rawPath.isEmpty, !rawPath.contains("\0"), rawPath.hasPrefix("/")
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message: "A private staging path must be absolute",
        details: nil
      )
    }
    let rawComponents = rawPath.split(
      separator: "/",
      omittingEmptySubsequences: false
    )
    guard rawComponents.count > 1,
      !rawComponents.dropFirst().contains(where: { component in
        let name = String(component)
        return name.isEmpty || name == "." || name == ".."
      })
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message: "The private staging path contains an empty or dot component",
        details: nil
      )
    }

    let supportURL = try applicationSupportURL().standardizedFileURL
    let supportPrefix =
      supportURL.path.hasSuffix("/")
      ? supportURL.path
      : supportURL.path + "/"
    let stagedURL = URL(fileURLWithPath: rawPath).standardizedFileURL
    guard stagedURL.path.hasPrefix(supportPrefix) else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message:
          "Directory staging must stay inside the private staging area",
        details: nil
      )
    }
    let normalizedStagedPath =
      stagedURL.path.hasSuffix("/") && stagedURL.path.count > 1
      ? String(stagedURL.path.dropLast())
      : stagedURL.path
    let relativePath = String(
      normalizedStagedPath.dropFirst(supportPrefix.count)
    )
    let components = relativePath.split(
      separator: "/",
      omittingEmptySubsequences: false
    ).map(String.init)
    guard components.count >= 3,
      components.count <= 2 + maxDirectoryStagingDepth,
      components[0] == "RustDeskTransferStaging",
      components[1] == "downloads",
      components.allSatisfy({
        validBaseName($0) && !$0.contains("\\")
      })
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message:
          "Directory staging must be inside the controlled staging downloads tree",
        details: nil
      )
    }
    return (supportURL, components)
  }

  private static func removeDirectoryContents(directoryFD: Int32) throws {
    let duplicated = dup(directoryFD)
    if duplicated < 0 {
      let duplicateError = errno
      throw iosFilesIOFailure(
        operation: "Duplicating the private staging directory descriptor",
        errorNumber: duplicateError
      )
    }
    guard let stream = fdopendir(duplicated) else {
      let openError = errno
      _ = close(duplicated)
      throw iosFilesIOFailure(
        operation: "Reading the private staging directory",
        errorNumber: openError
      )
    }
    defer { _ = closedir(stream) }

    var names: [String] = []
    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        let readError = errno
        if readError != 0 {
          throw iosFilesIOFailure(
            operation: "Reading the private staging directory entries",
            errorNumber: readError
          )
        }
        break
      }
      var rawName = entry.pointee.d_name
      let name = withUnsafeBytes(of: &rawName) { raw -> String in
        guard let base = raw.bindMemory(to: CChar.self).baseAddress else {
          return ""
        }
        return String(cString: base)
      }
      if name == "." || name == ".." {
        continue
      }
      guard validBaseName(name), !name.contains("\\") else {
        throw IosFilesBridgeFailure(
          code: "invalid_directory_entry",
          message: "The private staging directory contains an invalid entry name",
          details: nil
        )
      }
      names.append(name)
    }

    for name in names {
      let inspected = statEntry(
        dirFD: directoryFD,
        name: name,
        followLinks: false
      )
      if inspected.error == ENOENT {
        continue
      }
      guard inspected.error == 0, let entryStat = inspected.value else {
        throw iosFilesIOFailure(
          operation: "Inspecting a private staging entry during cleanup",
          errorNumber: inspected.error
        )
      }
      let entryType = entryStat.st_mode & mode_t(S_IFMT)
      if entryType == mode_t(S_IFDIR) {
        let child = openDirectoryNoFollow(
          parentFD: directoryFD,
          name: name
        )
        if child.fd < 0 {
          if child.error == ENOENT {
            continue
          }
          throw iosFilesIOFailure(
            operation:
              "Opening a private staging subdirectory for cleanup without following links",
            errorNumber: child.error,
            codeOverride: "invalid_staging_path"
          )
        }
        let childStat = statDescriptor(child.fd)
        guard let childInfo = childStat.value,
          childStat.error == 0,
          isDirectory(childInfo),
          childInfo.st_dev == entryStat.st_dev,
          childInfo.st_ino == entryStat.st_ino
        else {
          let statError = childStat.error
          _ = close(child.fd)
          if statError != 0 {
            throw iosFilesIOFailure(
              operation: "Verifying a private staging subdirectory for cleanup",
              errorNumber: statError,
              codeOverride: "invalid_staging_path"
            )
          }
          throw IosFilesBridgeFailure(
            code: "invalid_directory_entry",
            message: "A private staging subdirectory changed during cleanup",
            details: ["name": name]
          )
        }
        do {
          try removeDirectoryContents(directoryFD: child.fd)
        } catch {
          _ = close(child.fd)
          throw error
        }
        let closeResult = close(child.fd)
        let closeError = closeResult == 0 ? 0 : errno
        if closeError != 0 {
          throw iosFilesIOFailure(
            operation: "Closing a private staging subdirectory during cleanup",
            errorNumber: closeError
          )
        }
        let afterInspection = statEntry(
          dirFD: directoryFD,
          name: name,
          followLinks: false
        )
        if afterInspection.error == ENOENT {
          continue
        }
        guard afterInspection.error == 0,
          let afterStat = afterInspection.value,
          isDirectory(afterStat),
          afterStat.st_dev == entryStat.st_dev,
          afterStat.st_ino == entryStat.st_ino
        else {
          throw IosFilesBridgeFailure(
            code: "invalid_directory_entry",
            message:
              "A private staging subdirectory changed before cleanup removal",
            details: ["name": name]
          )
        }
        let unlink = name.withCString {
          entry -> (result: Int32, error: Int32) in
          let result = unlinkat(directoryFD, entry, AT_REMOVEDIR)
          return (result, result == 0 ? 0 : errno)
        }
        if unlink.result != 0 {
          let unlinkError = unlink.error
          if unlinkError != ENOENT {
            throw iosFilesIOFailure(
              operation: "Removing a private staging subdirectory",
              errorNumber: unlinkError,
              codeOverride: "invalid_staging_path"
            )
          }
        }
      } else {
        let afterInspection = statEntry(
          dirFD: directoryFD,
          name: name,
          followLinks: false
        )
        if afterInspection.error == ENOENT {
          continue
        }
        guard afterInspection.error == 0,
          let afterStat = afterInspection.value,
          afterStat.st_dev == entryStat.st_dev,
          afterStat.st_ino == entryStat.st_ino
        else {
          throw IosFilesBridgeFailure(
            code: "invalid_directory_entry",
            message: "A private staging entry changed before cleanup removal",
            details: ["name": name]
          )
        }
        let unlink = name.withCString {
          entry -> (result: Int32, error: Int32) in
          let result = unlinkat(directoryFD, entry, 0)
          return (result, result == 0 ? 0 : errno)
        }
        if unlink.result != 0 {
          let unlinkError = unlink.error
          if unlinkError != ENOENT {
            throw iosFilesIOFailure(
              operation: "Removing a private staging entry",
              errorNumber: unlinkError
            )
          }
        }
      }
    }
  }

  static func prepareStagedDownloadDirectory(
    arguments: [String: Any]
  ) throws -> [String: Any] {
    guard let rawPath = arguments["path"] as? String else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message: "A private staging directory path is required",
        details: nil
      )
    }
    let parsed = try stagedDownloadPathComponents(rawPath)
    let supportFD = try openTrustedDirectory(
      try applicationSupportURL(),
      operation: "Opening the app Application Support directory"
    )
    defer { _ = close(supportFD) }

    var currentFD = supportFD
    var ownsCurrentFD = false
    for component in parsed.components {
      let opened = openOrCreateDirectoryNoFollow(
        parentFD: currentFD,
        name: component,
        mode: 0o700
      )
      if ownsCurrentFD {
        _ = close(currentFD)
      }
      if opened.fd < 0 {
        let codeOverride: String? =
          (opened.error == ELOOP || opened.error == ENOTDIR)
          ? "invalid_staging_path"
          : nil
        throw iosFilesIOFailure(
          operation:
            "Creating or opening the private staging directory without following links",
          errorNumber: opened.error,
          codeOverride: codeOverride
        )
      }
      currentFD = opened.fd
      ownsCurrentFD = true
    }
    if ownsCurrentFD {
      _ = close(currentFD)
    }

    var preparedURL = parsed.supportURL
    for component in parsed.components {
      preparedURL.appendPathComponent(component, isDirectory: true)
    }
    return ["path": preparedURL.path]
  }

  static func discardStagedDownloadDirectory(
    arguments: [String: Any]
  ) throws -> [String: Any] {
    guard let rawPath = arguments["path"] as? String else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message: "A private staging directory path is required",
        details: nil
      )
    }
    let parsed = try stagedDownloadPathComponents(rawPath)
    let supportFD = try openTrustedDirectory(
      try applicationSupportURL(),
      operation: "Opening the app Application Support directory"
    )
    defer { _ = close(supportFD) }

    let staging = openDirectoryNoFollow(
      parentFD: supportFD,
      name: "RustDeskTransferStaging"
    )
    if staging.fd < 0 {
      if staging.error == ENOENT {
        return ["removed": false]
      }
      throw iosFilesIOFailure(
        operation: "Opening the private staging root without following links",
        errorNumber: staging.error,
        codeOverride: "invalid_staging_path"
      )
    }
    let stagingFD = staging.fd
    defer { _ = close(stagingFD) }

    let downloads = openDirectoryNoFollow(
      parentFD: stagingFD,
      name: "downloads"
    )
    if downloads.fd < 0 {
      if downloads.error == ENOENT {
        return ["removed": false]
      }
      throw iosFilesIOFailure(
        operation: "Opening the private download staging root without following links",
        errorNumber: downloads.error,
        codeOverride: "invalid_staging_path"
      )
    }
    let downloadsFD = downloads.fd
    defer { _ = close(downloadsFD) }

    let jobName = parsed.components[2]
    let job = openDirectoryNoFollow(
      parentFD: downloadsFD,
      name: jobName
    )
    if job.fd < 0 {
      if job.error == ENOENT {
        return ["removed": false]
      }
      throw iosFilesIOFailure(
        operation: "Opening the private staging job directory without following links",
        errorNumber: job.error,
        codeOverride: "invalid_staging_path"
      )
    }
    let jobFD = job.fd
    let jobInspection = statDescriptor(jobFD)
    guard let jobStat = jobInspection.value,
      jobInspection.error == 0
    else {
      let inspectionError = jobInspection.error
      _ = close(jobFD)
      throw iosFilesIOFailure(
        operation: "Inspecting the private staging job directory",
        errorNumber: inspectionError,
        codeOverride: "invalid_staging_path"
      )
    }
    guard isDirectory(jobStat) else {
      _ = close(jobFD)
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message: "The private staging job entry is not a real directory",
        details: nil
      )
    }
    var jobClosed = false
    defer {
      if !jobClosed {
        _ = close(jobFD)
      }
    }

    try removeDirectoryContents(directoryFD: jobFD)
    let closeResult = close(jobFD)
    let closeError = closeResult == 0 ? 0 : errno
    jobClosed = true
    if closeError != 0 {
      throw iosFilesIOFailure(
        operation: "Closing the private staging job directory",
        errorNumber: closeError
      )
    }
    let jobAfter = statEntry(
      dirFD: downloadsFD,
      name: jobName,
      followLinks: false
    )
    if jobAfter.error == ENOENT {
      return ["removed": false]
    }
    guard jobAfter.error == 0,
      let jobAfterStat = jobAfter.value,
      isDirectory(jobAfterStat),
      jobAfterStat.st_dev == jobStat.st_dev,
      jobAfterStat.st_ino == jobStat.st_ino
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message: "The private staging job directory changed before removal",
        details: nil
      )
    }
    let unlink = jobName.withCString {
      entry -> (result: Int32, error: Int32) in
      let result = unlinkat(downloadsFD, entry, AT_REMOVEDIR)
      return (result, result == 0 ? 0 : errno)
    }
    if unlink.result != 0 {
      let unlinkError = unlink.error
      if unlinkError != ENOENT {
        throw iosFilesIOFailure(
          operation: "Removing the private staging job directory",
          errorNumber: unlinkError,
          codeOverride: "invalid_staging_path"
        )
      }
    }
    return ["removed": true]
  }

  private static func openSupportSubdirectory(
    _ name: String,
    createIfMissing: Bool
  ) throws -> Int32? {
    let supportFD = try openTrustedDirectory(
      try applicationSupportURL(),
      operation: "Opening the app Application Support directory"
    )
    defer { _ = close(supportFD) }
    var opened = openDirectoryNoFollow(parentFD: supportFD, name: name)
    if opened.fd < 0 && opened.error == ENOENT && createIfMissing {
      let created = createDirectoryNoFollow(
        parentFD: supportFD,
        name: name,
        mode: 0o700
      )
      if created.result != 0 && created.error != EEXIST {
        throw iosFilesIOFailure(
          operation: "Creating the private \(name) directory",
          errorNumber: created.error
        )
      }
      opened = openDirectoryNoFollow(parentFD: supportFD, name: name)
    }
    if opened.fd < 0 {
      if opened.error == ENOENT {
        return nil
      }
      throw iosFilesIOFailure(
        operation: "Opening the private \(name) directory without following links",
        errorNumber: opened.error,
        codeOverride: "invalid_quarantine"
      )
    }
    return opened.fd
  }

  private static func inspectRegularFile(
    directoryFD: Int32,
    name: String,
    expectedSize: Int64
  ) throws -> IosManagedFileIdentity {
    let opened = name.withCString { entry -> (fd: Int32, error: Int32) in
      let fd = openat(
        directoryFD,
        entry,
        O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
      )
      if fd >= 0 {
        return (fd, 0)
      }
      return (-1, errno)
    }
    if opened.fd < 0 {
      throw iosFilesIOFailure(
        operation: "Opening the private download staging file",
        errorNumber: opened.error
      )
    }
    let inspected = statDescriptor(opened.fd)
    let closeResult = close(opened.fd)
    let closeError = closeResult == 0 ? 0 : errno
    guard let fileStat = inspected.value else {
      throw iosFilesIOFailure(
        operation: "Inspecting the private download staging file",
        errorNumber: inspected.error
      )
    }
    if closeError != 0 {
      throw iosFilesIOFailure(
        operation: "Closing the private download staging file",
        errorNumber: closeError
      )
    }
    guard isRegularFile(fileStat) else {
      throw IosFilesBridgeFailure(
        code: "non_regular",
        message: "The private download staging entry is not a regular file",
        details: nil
      )
    }
    guard fileStat.st_size == expectedSize else {
      throw IosFilesBridgeFailure(
        code: "size_mismatch",
        message:
          "The private download staging size does not match the completed transfer",
        details: [
          "actualSize": NSNumber(value: fileStat.st_size),
          "expectedSize": NSNumber(value: expectedSize),
        ]
      )
    }
    return IosManagedFileIdentity(fileStat: fileStat)
  }

  private struct ManagedEntryInspection {
    let identity: IosManagedFileIdentity?
    let isRegular: Bool
    let isDirectory: Bool
    let error: Int32

    var isSupportedQuarantineEntry: Bool { isRegular || isDirectory }
  }

  private static func inspectManagedEntry(
    rootDirectory: Int32,
    name: String
  ) -> ManagedEntryInspection {
    let opened = name.withCString { entry -> (fd: Int32, error: Int32) in
      let fd = openat(
        rootDirectory,
        entry,
        O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
      )
      if fd >= 0 {
        return (fd, 0)
      }
      return (-1, errno)
    }
    if opened.fd < 0 {
      return ManagedEntryInspection(
        identity: nil, isRegular: false, isDirectory: false, error: opened.error
      )
    }
    let inspected = statDescriptor(opened.fd)
    _ = close(opened.fd)
    guard let fileStat = inspected.value else {
      return ManagedEntryInspection(
        identity: nil, isRegular: false, isDirectory: false, error: inspected.error
      )
    }
    if isRegularFile(fileStat) {
      return ManagedEntryInspection(
        identity: IosManagedFileIdentity(fileStat: fileStat),
        isRegular: true,
        isDirectory: false,
        error: 0
      )
    }
    if isDirectory(fileStat) {
      return ManagedEntryInspection(
        identity: IosManagedFileIdentity(fileStat: fileStat),
        isRegular: false,
        isDirectory: true,
        error: 0
      )
    }
    return ManagedEntryInspection(
      identity: nil, isRegular: false, isDirectory: false, error: 0
    )
  }

  private struct ManagedEntryLstat {
    let identity: IosManagedFileIdentity?
    let isRegular: Bool
    let isDirectory: Bool
    let isSymlink: Bool
    let error: Int32

    var isSupportedQuarantineEntry: Bool {
      isRegular || isDirectory || isSymlink
    }
  }

  private static func inspectEntryNoFollow(
    directoryFD: Int32,
    name: String
  ) -> ManagedEntryLstat {
    let inspected = statEntry(
      dirFD: directoryFD,
      name: name,
      followLinks: false
    )
    guard let info = inspected.value, inspected.error == 0 else {
      return ManagedEntryLstat(
        identity: nil,
        isRegular: false,
        isDirectory: false,
        isSymlink: false,
        error: inspected.error
      )
    }
    let type = info.st_mode & mode_t(S_IFMT)
    return ManagedEntryLstat(
      identity: IosManagedFileIdentity(fileStat: info),
      isRegular: type == mode_t(S_IFREG),
      isDirectory: type == mode_t(S_IFDIR),
      isSymlink: type == mode_t(S_IFLNK),
      error: 0
    )
  }

  /// Resolves the file that Quick Look, the share sheet, or the document picker
  /// may present. Managed files are copied from the verified descriptor into a
  /// private snapshot so later path replacement cannot change the content.
  static func presentationFile(
    path: String,
    arguments: [String: Any]
  ) throws -> IosPresentationFile {
    let rawName = arguments["managedFileName"]
    let rawIdentity = arguments["expectedIdentity"]
    if rawName == nil && rawIdentity == nil {
      let url = URL(fileURLWithPath: path)
      guard FileManager.default.fileExists(atPath: url.path) else {
        throw IosFilesBridgeFailure(
          code: "file_missing",
          message: "File does not exist",
          details: nil
        )
      }
      return IosPresentationFile(url: url, snapshot: nil)
    }
    guard let managedFileName = rawName as? String,
      validBaseName(managedFileName),
      (path as NSString).lastPathComponent == managedFileName
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message: "A managed download basename is required",
        details: nil
      )
    }
    var expectedIdentity: IosManagedFileIdentity? = nil
    if let rawIdentity = rawIdentity {
      guard let identityArguments = rawIdentity as? [String: Any],
        let parsed = IosManagedFileIdentity(arguments: identityArguments)
      else {
        throw IosFilesBridgeFailure(
          code: "invalid_arguments",
          message:
            "expectedIdentity must include dev, ino, size, mtimeSec and mtimeNsec",
          details: nil
        )
      }
      expectedIdentity = parsed
    }

    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: false
    )
    if root.fd < 0 {
      if root.error == ENOENT {
        throw IosFilesBridgeFailure(
          code: "not_found",
          message: "The managed download is no longer present",
          details: nil
        )
      }
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads without following links",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    let rootFD = root.fd
    defer { _ = close(rootFD) }
    let rootInspection = statDescriptor(rootFD)
    guard let rootStat = rootInspection.value, isDirectory(rootStat) else {
      throw iosFilesIOFailure(
        operation: "Inspecting RustDeskDownloads",
        errorNumber: rootInspection.error,
        codeOverride: "invalid_root"
      )
    }

    let opened = managedFileName.withCString {
      entry -> (fd: Int32, error: Int32) in
      let fd = openat(
        rootFD,
        entry,
        O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
      )
      if fd >= 0 {
        return (fd, 0)
      }
      return (-1, errno)
    }
    if opened.fd < 0 {
      if opened.error == ENOENT {
        throw IosFilesBridgeFailure(
          code: "not_found",
          message: "The managed download is no longer present",
          details: nil
        )
      }
      if opened.error == ELOOP || opened.error == ENXIO ||
        opened.error == ENOTDIR || opened.error == EISDIR
      {
        throw IosFilesBridgeFailure(
          code: "identity_mismatch",
          message: "The managed download is no longer a regular file",
          details: ["errno": NSNumber(value: Int(opened.error))]
        )
      }
      throw iosFilesIOFailure(
        operation: "Opening the managed download without following links",
        errorNumber: opened.error
      )
    }
    let sourceFD = opened.fd
    var sourceClosed = false
    defer {
      if !sourceClosed {
        _ = close(sourceFD)
      }
    }
    let inspected = statDescriptor(sourceFD)
    guard let fileStat = inspected.value else {
      throw iosFilesIOFailure(
        operation: "Inspecting the managed download",
        errorNumber: inspected.error
      )
    }
    guard isRegularFile(fileStat) else {
      throw IosFilesBridgeFailure(
        code: "identity_mismatch",
        message: "The managed download is no longer a regular file",
        details: nil
      )
    }
    let actualIdentity = IosManagedFileIdentity(fileStat: fileStat)
    if let expectedIdentity = expectedIdentity,
      !expectedIdentity.matches(actualIdentity)
    {
      throw IosFilesBridgeFailure(
        code: "identity_mismatch",
        message: "The managed download changed before it could be opened",
        details: [
          "expected": expectedIdentity.dictionary,
          "actual": actualIdentity.dictionary,
        ]
      )
    }

    let supportURL = try applicationSupportURL()
    let supportFD = try openTrustedDirectory(
      supportURL,
      operation: "Opening the app Application Support directory"
    )
    defer { _ = close(supportFD) }
    var snapshots = openDirectoryNoFollow(
      parentFD: supportFD,
      name: exportSnapshotsDirectoryName
    )
    if snapshots.fd < 0 && snapshots.error == ENOENT {
      let created = createDirectoryNoFollow(
        parentFD: supportFD,
        name: exportSnapshotsDirectoryName,
        mode: 0o700
      )
      if created.result != 0 && created.error != EEXIST {
        throw iosFilesIOFailure(
          operation: "Creating the private export snapshot root",
          errorNumber: created.error
        )
      }
      snapshots = openDirectoryNoFollow(
        parentFD: supportFD,
        name: exportSnapshotsDirectoryName
      )
    }
    if snapshots.fd < 0 {
      throw iosFilesIOFailure(
        operation:
          "Opening the private export snapshot root without following links",
        errorNumber: snapshots.error,
        codeOverride: "invalid_export_snapshot"
      )
    }
    let snapshotsFD = snapshots.fd
    defer { _ = close(snapshotsFD) }

    let snapshotName = UUID().uuidString
    let snapshotCreated = createDirectoryNoFollow(
      parentFD: snapshotsFD,
      name: snapshotName,
      mode: 0o700
    )
    if snapshotCreated.result != 0 {
      throw iosFilesIOFailure(
        operation: "Creating the private export snapshot directory",
        errorNumber: snapshotCreated.error
      )
    }

    var snapshotDirFD: Int32 = -1
    var snapshotFileFD: Int32 = -1
    var snapshotDirPresent = true
    var snapshotFilePresent = false
    defer {
      if snapshotFileFD >= 0 {
        _ = close(snapshotFileFD)
      }
      if snapshotDirFD >= 0 {
        if snapshotFilePresent {
          _ = managedFileName.withCString {
            entry -> (result: Int32, error: Int32) in
            let result = unlinkat(snapshotDirFD, entry, 0)
            return (result, result == 0 ? 0 : errno)
          }
        }
        _ = close(snapshotDirFD)
      }
      if snapshotDirPresent {
        _ = snapshotName.withCString {
          entry -> (result: Int32, error: Int32) in
          let result = unlinkat(snapshotsFD, entry, AT_REMOVEDIR)
          return (result, result == 0 ? 0 : errno)
        }
      }
    }

    let snapshotDir = openDirectoryNoFollow(
      parentFD: snapshotsFD,
      name: snapshotName
    )
    if snapshotDir.fd < 0 {
      throw iosFilesIOFailure(
        operation:
          "Opening the private export snapshot directory without following links",
        errorNumber: snapshotDir.error
      )
    }
    snapshotDirFD = snapshotDir.fd

    let snapshotOpened = managedFileName.withCString {
      entry -> (fd: Int32, error: Int32) in
      let fd = openat(
        snapshotDirFD,
        entry,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
        mode_t(0o600)
      )
      if fd >= 0 {
        return (fd, 0)
      }
      return (-1, errno)
    }
    if snapshotOpened.fd < 0 {
      throw iosFilesIOFailure(
        operation: "Creating the private export snapshot file",
        errorNumber: snapshotOpened.error
      )
    }
    snapshotFileFD = snapshotOpened.fd
    snapshotFilePresent = true

    let expectedSize = Int64(fileStat.st_size)
    let copied = try copyDescriptors(
      sourceFD: sourceFD,
      destinationFD: snapshotFileFD,
      expectedSize: expectedSize
    )
    let sourceAfter = statDescriptor(sourceFD)
    guard let afterStat = sourceAfter.value,
      isRegularFile(afterStat),
      actualIdentity.matches(IosManagedFileIdentity(fileStat: afterStat))
    else {
      var details: [String: Any] = [
        "expected": actualIdentity.dictionary
      ]
      if let afterStat = sourceAfter.value {
        details["actual"] = IosManagedFileIdentity(
          fileStat: afterStat
        ).dictionary
      } else {
        details["fstatError"] = NSNumber(value: Int(sourceAfter.error))
      }
      throw IosFilesBridgeFailure(
        code: "identity_mismatch",
        message: "The managed download changed while it was being copied",
        details: details
      )
    }
    let snapshotInspection = statDescriptor(snapshotFileFD)
    guard let snapshotStat = snapshotInspection.value else {
      throw iosFilesIOFailure(
        operation: "Inspecting the private export snapshot",
        errorNumber: snapshotInspection.error
      )
    }
    guard isRegularFile(snapshotStat),
      Int64(snapshotStat.st_size) == copied
    else {
      throw IosFilesBridgeFailure(
        code: "io_error",
        message: "The private export snapshot did not match the copied bytes",
        details: [
          "expectedSize": NSNumber(value: copied),
          "actualSize": NSNumber(value: snapshotStat.st_size),
        ]
      )
    }

    let snapshotCloseResult = close(snapshotFileFD)
    let snapshotCloseError = snapshotCloseResult == 0 ? 0 : errno
    snapshotFileFD = -1
    if snapshotCloseError != 0 {
      throw iosFilesIOFailure(
        operation: "Closing the private export snapshot file",
        errorNumber: snapshotCloseError
      )
    }
    let sourceCloseResult = close(sourceFD)
    let sourceCloseError = sourceCloseResult == 0 ? 0 : errno
    sourceClosed = true
    if sourceCloseError != 0 {
      throw iosFilesIOFailure(
        operation: "Closing the managed download after copying",
        errorNumber: sourceCloseError
      )
    }

    snapshotFilePresent = false
    if snapshotDirFD >= 0 {
      _ = close(snapshotDirFD)
      snapshotDirFD = -1
    }
    snapshotDirPresent = false

    let snapshotDirectoryURL = supportURL
      .appendingPathComponent(
        exportSnapshotsDirectoryName,
        isDirectory: true
      )
      .appendingPathComponent(snapshotName, isDirectory: true)
    return IosPresentationFile(
      url: snapshotDirectoryURL.appendingPathComponent(
        managedFileName,
        isDirectory: false
      ),
      snapshot: IosExportSnapshot(directoryURL: snapshotDirectoryURL)
    )
  }

  private static func copyDescriptors(
    sourceFD: Int32,
    destinationFD: Int32,
    expectedSize: Int64
  ) throws -> Int64 {
    let bufferSize = 64 * 1024
    let buffer = UnsafeMutableRawPointer.allocate(
      byteCount: bufferSize,
      alignment: MemoryLayout<UInt8>.alignment
    )
    defer { buffer.deallocate() }
    var total: Int64 = 0
    while true {
      let readCount = read(sourceFD, buffer, bufferSize)
      if readCount < 0 {
        let readErr = errno
        if readErr == EINTR {
          continue
        }
        throw iosFilesIOFailure(
          operation:
            "Reading the managed download for the private export snapshot",
          errorNumber: readErr
        )
      }
      if readCount == 0 {
        break
      }
      if Int64(readCount) > expectedSize - total {
        let (observed, overflow) = total.addingReportingOverflow(
          Int64(readCount)
        )
        var details: [String: Any] = [
          "expectedSize": NSNumber(value: expectedSize)
        ]
        if !overflow {
          details["observedAtLeast"] = NSNumber(value: observed)
        }
        throw IosFilesBridgeFailure(
          code: "identity_mismatch",
          message: "The managed download grew while it was being copied",
          details: details
        )
      }
      var offset = 0
      while offset < readCount {
        let written = write(
          destinationFD,
          UnsafeRawPointer(buffer.advanced(by: offset)),
          readCount - offset
        )
        if written < 0 {
          let writeErr = errno
          if writeErr == EINTR {
            continue
          }
          throw iosFilesIOFailure(
            operation: "Writing the private export snapshot",
            errorNumber: writeErr
          )
        }
        if written == 0 {
          throw iosFilesIOFailure(
            operation: "Writing the private export snapshot",
            errorNumber: EIO
          )
        }
        offset += written
        total += Int64(written)
      }
    }
    if total != expectedSize {
      throw IosFilesBridgeFailure(
        code: "identity_mismatch",
        message: "The managed download changed size while it was being copied",
        details: [
          "expectedSize": NSNumber(value: expectedSize),
          "actualSize": NSNumber(value: total),
        ]
      )
    }
    return total
  }

  private static func inspectDownloadedFile(
    rootDirectory: Int32,
    name: String
  ) -> (identity: IosManagedFileIdentity?, isRegular: Bool, error: Int32) {
    let inspected = inspectManagedEntry(
      rootDirectory: rootDirectory,
      name: name
    )
    return (
      identity: inspected.isRegular ? inspected.identity : nil,
      isRegular: inspected.isRegular,
      error: inspected.error
    )
  }

  private static func readQuarantineManifest(
    quarantineFD: Int32
  ) -> [QuarantineRecord] {
    let opened = quarantineManifestName.withCString {
      entry -> (fd: Int32, error: Int32) in
      let fd = openat(
        quarantineFD,
        entry,
        O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
      )
      if fd >= 0 {
        return (fd, 0)
      }
      return (-1, errno)
    }
    if opened.fd < 0 {
      return []
    }
    defer { _ = close(opened.fd) }
    let inspected = statDescriptor(opened.fd)
    guard let info = inspected.value,
      isRegularFile(info),
      info.st_size >= 0,
      info.st_size <= Int64(maxManifestBytes)
    else {
      return []
    }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
      let readResult = buffer.withUnsafeMutableBytes {
        raw -> (count: Int, error: Int32) in
        guard let base = raw.baseAddress else { return (0, 0) }
        let count = read(opened.fd, base, raw.count)
        if count >= 0 {
          return (count, 0)
        }
        return (-1, errno)
      }
      if readResult.count < 0 {
        if readResult.error == EINTR {
          continue
        }
        return []
      }
      if readResult.count == 0 {
        break
      }
      data.append(contentsOf: buffer[0..<readResult.count])
      if data.count > maxManifestBytes {
        return []
      }
    }
    return (try? JSONDecoder().decode([QuarantineRecord].self, from: data))
      ?? []
  }

  private static func writeQuarantineManifest(
    quarantineFD: Int32,
    records: [QuarantineRecord]
  ) -> Int32 {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(records) else {
      return EINVAL
    }
    let tempName = ".manifest-\(UUID().uuidString).tmp"
    let opened = tempName.withCString { entry -> (fd: Int32, error: Int32) in
      let fd = openat(
        quarantineFD,
        entry,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
        0o600
      )
      if fd >= 0 {
        return (fd, 0)
      }
      return (-1, errno)
    }
    if opened.fd < 0 {
      return opened.error
    }
    var failure: Int32 = 0
    data.withUnsafeBytes { raw in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
        return
      }
      var offset = 0
      while offset < raw.count {
        let written = write(
          opened.fd,
          base + offset,
          raw.count - offset
        )
        if written < 0 {
          if errno == EINTR {
            continue
          }
          failure = errno
          return
        }
        if written == 0 {
          failure = EIO
          return
        }
        offset += written
      }
    }
    if failure == 0 {
      let syncResult = fsync(opened.fd)
      if syncResult != 0 {
        failure = errno
      }
    }
    let closeResult = close(opened.fd)
    if failure == 0 && closeResult != 0 {
      failure = errno
    }
    if failure != 0 {
      _ = tempName.withCString { entry -> (result: Int32, error: Int32) in
        let result = unlinkat(quarantineFD, entry, 0)
        return (result, result == 0 ? 0 : errno)
      }
      return failure
    }
    let renameError = tempName.withCString { oldName -> Int32 in
      quarantineManifestName.withCString { newName in
        if renameat(quarantineFD, oldName, quarantineFD, newName) == 0 {
          return 0
        }
        return errno
      }
    }
    if renameError != 0 {
      _ = tempName.withCString { entry -> (result: Int32, error: Int32) in
        let result = unlinkat(quarantineFD, entry, 0)
        return (result, result == 0 ? 0 : errno)
      }
      return renameError
    }
    _ = fsync(quarantineFD)
    return 0
  }

  private static func updateQuarantineManifest(
    quarantineFD: Int32,
    mutate: (inout [QuarantineRecord]) -> Void
  ) throws {
    var records = readQuarantineManifest(quarantineFD: quarantineFD)
    mutate(&records)
    let error = writeQuarantineManifest(
      quarantineFD: quarantineFD,
      records: records
    )
    if error != 0 {
      throw iosFilesIOFailure(
        operation: "Persisting the private quarantine manifest",
        errorNumber: error
      )
    }
  }

  private static func removeQuarantineRecord(
    quarantineFD: Int32,
    quarantineName: String
  ) {
    _ = try? updateQuarantineManifest(quarantineFD: quarantineFD) { records in
      records.removeAll { $0.quarantineName == quarantineName }
    }
  }

  private static func validateStagedDirectoryTree(
    directoryFD: Int32
  ) throws -> (fileCount: Int, totalBytes: Int64) {
    let duplicated = dup(directoryFD)
    if duplicated < 0 {
      let duplicateError = errno
      throw iosFilesIOFailure(
        operation: "Duplicating the private staged directory descriptor",
        errorNumber: duplicateError
      )
    }
    guard let stream = fdopendir(duplicated) else {
      let openError = errno
      _ = close(duplicated)
      throw iosFilesIOFailure(
        operation: "Reading the private staged directory",
        errorNumber: openError
      )
    }
    defer { _ = closedir(stream) }
    var fileCount = 0
    var totalBytes: Int64 = 0

    while true {
      errno = 0
      guard let entry = readdir(stream) else {
        let readError = errno
        if readError != 0 {
          throw iosFilesIOFailure(
            operation: "Reading the private staged directory entries",
            errorNumber: readError
          )
        }
        break
      }
      var rawName = entry.pointee.d_name
      let name = withUnsafeBytes(of: &rawName) { raw -> String in
        guard let base = raw.bindMemory(to: CChar.self).baseAddress else {
          return ""
        }
        return String(cString: base)
      }
      if name == "." || name == ".." {
        continue
      }
      guard !name.isEmpty,
        !name.contains("/"),
        !name.contains("\0")
      else {
        throw IosFilesBridgeFailure(
          code: "invalid_directory_entry",
          message: "The private staged directory contains an invalid entry name",
          details: nil
        )
      }
      let inspected = statEntry(
        dirFD: directoryFD,
        name: name,
        followLinks: false
      )
      guard inspected.error == 0, let entryStat = inspected.value else {
        throw iosFilesIOFailure(
          operation: "Inspecting a private staged directory entry",
          errorNumber: inspected.error
        )
      }
      let entryType = entryStat.st_mode & mode_t(S_IFMT)
      if entryType == mode_t(S_IFREG) {
        fileCount += 1
        let (sum, overflow) = totalBytes.addingReportingOverflow(
          Int64(entryStat.st_size)
        )
        guard !overflow else {
          throw IosFilesBridgeFailure(
            code: "invalid_directory_entry",
            message: "The private staged directory total size overflowed",
            details: ["name": name]
          )
        }
        totalBytes = sum
        continue
      }
      if entryType != mode_t(S_IFDIR) {
        throw IosFilesBridgeFailure(
          code: "invalid_directory_entry",
          message:
            "The private staged directory contains a symbolic link or unsupported entry",
          details: ["name": name]
        )
      }
      let child = openDirectoryNoFollow(
        parentFD: directoryFD,
        name: name
      )
      if child.fd < 0 {
        throw iosFilesIOFailure(
          operation: "Opening a private staged subdirectory without following links",
          errorNumber: child.error,
          codeOverride: "invalid_directory_entry"
        )
      }
      let childStat = statDescriptor(child.fd)
      guard let childInfo = childStat.value else {
        _ = close(child.fd)
        throw iosFilesIOFailure(
          operation: "Verifying a private staged subdirectory",
          errorNumber: childStat.error,
          codeOverride: "invalid_directory_entry"
        )
      }
      guard isDirectory(childInfo),
        childInfo.st_dev == entryStat.st_dev,
        childInfo.st_ino == entryStat.st_ino
      else {
        _ = close(child.fd)
        throw IosFilesBridgeFailure(
          code: "invalid_directory_entry",
          message: "A private staged subdirectory changed during validation",
          details: ["name": name]
        )
      }
      do {
        let childStats = try validateStagedDirectoryTree(
          directoryFD: child.fd
        )
        fileCount += childStats.fileCount
        let (sum, overflow) = totalBytes.addingReportingOverflow(
          childStats.totalBytes
        )
        guard !overflow else {
          throw IosFilesBridgeFailure(
            code: "invalid_directory_entry",
            message: "The private staged directory total size overflowed",
            details: ["name": name]
          )
        }
        totalBytes = sum
      } catch {
        _ = close(child.fd)
        throw error
      }
      _ = close(child.fd)
    }
    return (fileCount, totalBytes)
  }

  static func publishDirectory(arguments: [String: Any]) throws -> [String: Any] {
    guard let stagedPath = arguments["path"] as? String,
      !stagedPath.isEmpty,
      let candidateName = arguments["name"] as? String,
      validBaseName(candidateName),
      let expectedFileCountNumber = arguments["expectedFileCount"] as? NSNumber,
      let expectedTotalSizeNumber = arguments["expectedTotalSize"] as? NSNumber
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message:
          "A private staging directory path, basename, expectedFileCount and expectedTotalSize are required",
        details: nil
      )
    }
    let expectedFileCount = expectedFileCountNumber.intValue
    let expectedTotalSize = expectedTotalSizeNumber.int64Value
    guard expectedFileCount >= 0, expectedTotalSize >= 0 else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message: "Expected directory statistics must not be negative",
        details: nil
      )
    }

    let supportURL = try applicationSupportURL().standardizedFileURL
    let stagedURL = URL(fileURLWithPath: stagedPath).standardizedFileURL
    let supportPrefix =
      supportURL.path.hasSuffix("/")
      ? supportURL.path
      : supportURL.path + "/"
    guard stagedURL.path.hasPrefix(supportPrefix) else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message:
          "Directory staging must stay inside the private staging area",
        details: nil
      )
    }
    let normalizedStagedPath =
      stagedURL.path.hasSuffix("/") && stagedURL.path.count > 1
      ? String(stagedURL.path.dropLast())
      : stagedURL.path
    let relativePath = String(
      normalizedStagedPath.dropFirst(supportPrefix.count)
    )
    let components = relativePath.split(separator: "/").map(String.init)
    guard components.count == 4,
      components[0] == "RustDeskTransferStaging",
      components[1] == "downloads",
      validBaseName(components[2]),
      validBaseName(components[3])
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message:
          "Directory staging must be one job directory inside the controlled staging area",
        details: nil
      )
    }
    let jobDirectoryName = components[2]
    let stagedDirectoryName = components[3]

    let supportFD = try openTrustedDirectory(
      try applicationSupportURL(),
      operation: "Opening the app Application Support directory"
    )
    defer { _ = close(supportFD) }
    let sourceParent = openDirectoryChain(
      parentFD: supportFD,
      components: [
        "RustDeskTransferStaging",
        "downloads",
        jobDirectoryName,
      ]
    )
    if sourceParent.fd < 0 {
      throw iosFilesIOFailure(
        operation:
          "Opening the private directory staging job without following links",
        errorNumber: sourceParent.error,
        codeOverride: "invalid_staging_path"
      )
    }
    let sourceParentFD = sourceParent.fd
    defer { _ = close(sourceParentFD) }

    let source = openDirectoryNoFollow(
      parentFD: sourceParentFD,
      name: stagedDirectoryName
    )
    if source.fd < 0 {
      throw iosFilesIOFailure(
        operation:
          "Opening the private staged directory without following links",
        errorNumber: source.error,
        codeOverride: "invalid_staging_path"
      )
    }
    let sourceFD = source.fd
    defer { _ = close(sourceFD) }
    let sourceStat = statDescriptor(sourceFD)
    guard let sourceInfo = sourceStat.value, isDirectory(sourceInfo) else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message: "The private download staging entry is not a real directory",
        details: nil
      )
    }
    let stagedIdentity = IosManagedFileIdentity(fileStat: sourceInfo)
    let stagedStats = try validateStagedDirectoryTree(
      directoryFD: sourceFD
    )
    guard stagedStats.fileCount == expectedFileCount &&
      stagedStats.totalBytes == expectedTotalSize
    else {
      throw IosFilesBridgeFailure(
        code: "directory_stats_mismatch",
        message:
          "The private staged directory contains \(stagedStats.fileCount) files and \(stagedStats.totalBytes) bytes, expected \(expectedFileCount) files and \(expectedTotalSize) bytes",
        details: [
          "state": "not_published",
          "fileCount": stagedStats.fileCount,
          "totalBytes": stagedStats.totalBytes,
          "expectedFileCount": expectedFileCount,
          "expectedTotalSize": expectedTotalSize,
        ]
      )
    }
    let sourceAfter = statDescriptor(sourceFD)
    guard let sourceAfterStat = sourceAfter.value,
      isDirectory(sourceAfterStat),
      sourceAfterStat.st_dev == sourceInfo.st_dev,
      sourceAfterStat.st_ino == sourceInfo.st_ino
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message: "The private staged directory changed before publication",
        details: nil
      )
    }
    guard IosManagedFileIdentity(fileStat: sourceAfterStat).matches(
      stagedIdentity
    ) else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message:
          "The private staged directory changed while it was being validated",
        details: nil
      )
    }

    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: true
    )
    if root.fd < 0 {
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads without following links",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    let downloadsFD = root.fd
    defer { _ = close(downloadsFD) }
    let rootInspection = statDescriptor(downloadsFD)
    guard let rootStat = rootInspection.value, isDirectory(rootStat) else {
      throw iosFilesIOFailure(
        operation: "Inspecting RustDeskDownloads",
        errorNumber: rootInspection.error,
        codeOverride: "invalid_root"
      )
    }
    let rootAtPath = statEntry(
      dirFD: documentsFD,
      name: downloadsDirectoryName,
      followLinks: false
    )
    guard let rootPathStat = rootAtPath.value,
      rootAtPath.error == 0,
      isDirectory(rootPathStat),
      rootPathStat.st_dev == rootStat.st_dev,
      rootPathStat.st_ino == rootStat.st_ino
    else {
      throw IosFilesBridgeFailure(
        code: "download_root_changed",
        message:
          "RustDeskDownloads changed while it was being opened; directory publication was aborted",
        details: [
          "state": "not_published",
          "errno": NSNumber(value: Int(rootAtPath.error)),
        ]
      )
    }
    let preRename = statEntry(
      dirFD: sourceParentFD,
      name: stagedDirectoryName,
      followLinks: false
    )
    guard let preRenameStat = preRename.value,
      preRename.error == 0,
      isDirectory(preRenameStat),
      preRenameStat.st_dev == sourceInfo.st_dev,
      preRenameStat.st_ino == sourceInfo.st_ino
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message:
          "The private staged directory was replaced before publication",
        details: nil
      )
    }

    var publishedName: String? = nil
    for index in 0..<maxDirectoryPublishAttempts {
      let name =
        index == 0 ? candidateName : "\(candidateName) (\(index))"
      let moveError = moveEntryExclusive(
        sourceDirectory: sourceParentFD,
        sourceName: stagedDirectoryName,
        destinationDirectory: downloadsFD,
        destinationName: name
      )
      if moveError == 0 {
        publishedName = name
        break
      }
      if moveError == EEXIST {
        continue
      }
      throw iosFilesIOFailure(
        operation: "Publishing the completed directory atomically",
        errorNumber: moveError
      )
    }
    guard let publishedName = publishedName else {
      throw IosFilesBridgeFailure(
        code: "too_many_conflicts",
        message: "Too many directories with the same name in RustDeskDownloads",
        details: [
          "maxAttempts": NSNumber(value: maxDirectoryPublishAttempts)
        ]
      )
    }

    let published = statEntry(
      dirFD: downloadsFD,
      name: publishedName,
      followLinks: false
    )
    var publishedIdentity: IosManagedFileIdentity? = nil
    if let publishedStat = published.value,
      published.error == 0,
      isDirectory(publishedStat),
      publishedStat.st_dev == sourceInfo.st_dev,
      publishedStat.st_ino == sourceInfo.st_ino
    {
      publishedIdentity = IosManagedFileIdentity(fileStat: publishedStat)
    }
    let rootAfter = statEntry(
      dirFD: documentsFD,
      name: downloadsDirectoryName,
      followLinks: false
    )
    var rootUnchanged = false
    if let rootAfterStat = rootAfter.value,
      rootAfter.error == 0,
      isDirectory(rootAfterStat),
      rootAfterStat.st_dev == rootStat.st_dev,
      rootAfterStat.st_ino == rootStat.st_ino
    {
      rootUnchanged = true
    }
    guard let publishedIdentity = publishedIdentity, rootUnchanged else {
      let publicPath = try documentsDownloadsURL()
        .appendingPathComponent(publishedName, isDirectory: true).path
      throw IosFilesBridgeFailure(
        code: rootUnchanged
          ? "post_publish_identity_mismatch"
          : "download_root_changed",
        message: rootUnchanged
          ? "The public directory no longer matches the staged directory; it was left in place"
          : "RustDeskDownloads was moved or replaced during publication; the public directory was left in place",
        details: [
          "state": "conflict",
          "recoverable": true,
          "rollbackAttempted": false,
          "published": true,
          "stagingPath": stagedURL.path,
          "candidateName": publishedName,
          "publicPath": publicPath,
          "rootErrno": NSNumber(value: Int(rootAfter.error)),
          "publishedErrno": NSNumber(value: Int(published.error)),
        ]
      )
    }

    var response = publishedIdentity.dictionary
    response["path"] = try documentsDownloadsURL()
      .appendingPathComponent(publishedName, isDirectory: true).path
    response["name"] = publishedName
    response["isDirectory"] = true
    return response
  }

  static func statDownloadedDirectory(
    arguments: [String: Any]
  ) throws -> [String: Any] {
    guard let name = arguments["name"] as? String, validBaseName(name) else {
      throw IosFilesBridgeFailure(
        code: "invalid_name",
        message: "A single downloaded directory basename is required",
        details: nil
      )
    }
    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: false
    )
    if root.fd < 0 {
      if root.error == ENOENT {
        return ["status": "missing"]
      }
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads without following links",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    let rootFD = root.fd
    defer { _ = close(rootFD) }
    let inspected = inspectManagedEntry(
      rootDirectory: rootFD,
      name: name
    )
    if inspected.isDirectory, let identity = inspected.identity {
      var response = identity.dictionary
      response["status"] = "ok"
      response["isDirectory"] = true
      return response
    }
    if inspected.error == ENOENT {
      return ["status": "missing"]
    }
    if inspected.error == 0 || inspected.error == ELOOP ||
      inspected.error == ENXIO || inspected.error == ENOTDIR ||
      inspected.error == EISDIR
    {
      return ["status": "non_directory"]
    }
    throw iosFilesIOFailure(
      operation: "Inspecting the managed downloaded directory",
      errorNumber: inspected.error
    )
  }

  static func publish(arguments: [String: Any]) throws -> [String: Any] {
    guard let stagedPath = arguments["path"] as? String,
      !stagedPath.isEmpty,
      let candidateName = arguments["name"] as? String,
      validBaseName(candidateName),
      let expectedSize = (arguments["expectedSize"] as? NSNumber)?.int64Value,
      expectedSize >= 0
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message: "A private staging path, basename, and size are required",
        details: nil
      )
    }

    let supportURL = try applicationSupportURL().standardizedFileURL
    let stagedURL = URL(fileURLWithPath: stagedPath).standardizedFileURL
    let supportPrefix =
      supportURL.path.hasSuffix("/")
      ? supportURL.path
      : supportURL.path + "/"
    guard stagedURL.path.hasPrefix(supportPrefix) else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message: "Download staging must stay inside the private staging area",
        details: nil
      )
    }
    let relativePath = String(stagedURL.path.dropFirst(supportPrefix.count))
    let components = relativePath.split(separator: "/").map(String.init)
    guard components.count == 4,
      components[0] == "RustDeskTransferStaging",
      components[1] == "downloads",
      validBaseName(components[2]),
      validBaseName(components[3])
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_staging_path",
        message:
          "Download staging must be one file inside a job directory of the controlled staging area",
        details: nil
      )
    }
    let stagedName = components[3]

    let supportFD = try openTrustedDirectory(
      try applicationSupportURL(),
      operation: "Opening the app Application Support directory"
    )
    defer { _ = close(supportFD) }
    let sourceDirectory = openDirectoryChain(
      parentFD: supportFD,
      components: Array(components[0..<3])
    )
    if sourceDirectory.fd < 0 {
      throw iosFilesIOFailure(
        operation:
          "Opening the private download staging directory without following links",
        errorNumber: sourceDirectory.error,
        codeOverride: "invalid_staging_path"
      )
    }
    let sourceDirectoryFD = sourceDirectory.fd
    defer { _ = close(sourceDirectoryFD) }

    let identity = try inspectRegularFile(
      directoryFD: sourceDirectoryFD,
      name: stagedName,
      expectedSize: expectedSize
    )

    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: true
    )
    if root.fd < 0 {
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads without following links",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    let downloadsFD = root.fd
    defer { _ = close(downloadsFD) }

    let rootInspection = statDescriptor(downloadsFD)
    guard let rootStat = rootInspection.value, isDirectory(rootStat) else {
      throw iosFilesIOFailure(
        operation: "Inspecting RustDeskDownloads",
        errorNumber: rootInspection.error,
        codeOverride: "invalid_root"
      )
    }
    let rootAtPath = statEntry(
      dirFD: documentsFD,
      name: downloadsDirectoryName,
      followLinks: false
    )
    guard let rootPathStat = rootAtPath.value,
      rootAtPath.error == 0,
      isDirectory(rootPathStat),
      rootPathStat.st_dev == rootStat.st_dev,
      rootPathStat.st_ino == rootStat.st_ino
    else {
      throw IosFilesBridgeFailure(
        code: "download_root_changed",
        message:
          "RustDeskDownloads changed while it was being opened; publication was aborted",
        details: [
          "state": "not_published",
          "errno": NSNumber(value: Int(rootAtPath.error)),
        ]
      )
    }

    let moveError = moveEntryExclusive(
      sourceDirectory: sourceDirectoryFD,
      sourceName: stagedName,
      destinationDirectory: downloadsFD,
      destinationName: candidateName
    )
    if moveError != 0 {
      throw iosFilesIOFailure(
        operation: "Publishing the completed download atomically",
        errorNumber: moveError
      )
    }

    let published = statEntry(
      dirFD: downloadsFD,
      name: candidateName,
      followLinks: false
    )
    let publishedMatches: Bool
    if let publishedStat = published.value,
      published.error == 0,
      isRegularFile(publishedStat),
      identity.matches(IosManagedFileIdentity(fileStat: publishedStat))
    {
      publishedMatches = true
    } else {
      publishedMatches = false
    }
    let rootAfter = statEntry(
      dirFD: documentsFD,
      name: downloadsDirectoryName,
      followLinks: false
    )
    var rootUnchanged = false
    if let rootAfterStat = rootAfter.value,
      rootAfter.error == 0,
      isDirectory(rootAfterStat),
      rootAfterStat.st_dev == rootStat.st_dev,
      rootAfterStat.st_ino == rootStat.st_ino
    {
      rootUnchanged = true
    }
    if !publishedMatches || !rootUnchanged {
      throw IosFilesBridgeFailure(
        code: rootUnchanged
          ? "post_publish_identity_mismatch"
          : "download_root_changed",
        message: rootUnchanged
          ? "The public entry no longer matches the staged file; it was left in place"
          : "RustDeskDownloads was moved or replaced during publication; the public entry was left in place",
        details: [
          "state": "conflict",
          "recoverable": true,
          "rollbackAttempted": false,
          "published": true,
          "stagingPath": stagedURL.path,
          "candidateName": candidateName,
          "rootErrno": NSNumber(value: Int(rootAfter.error)),
          "publishedErrno": NSNumber(value: Int(published.error)),
        ]
      )
    }

    var response = identity.dictionary
    response["path"] = try documentsDownloadsURL()
      .appendingPathComponent(candidateName, isDirectory: false).path
    return response
  }

  static func statDownloaded(arguments: [String: Any]) throws -> [String: Any] {
    guard let name = arguments["name"] as? String, validBaseName(name) else {
      throw IosFilesBridgeFailure(
        code: "invalid_name",
        message: "A single downloaded file basename is required",
        details: nil
      )
    }
    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: false
    )
    if root.fd < 0 {
      if root.error == ENOENT {
        return ["status": "missing"]
      }
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads without following links",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    let rootFD = root.fd
    defer { _ = close(rootFD) }

    let inspected = inspectDownloadedFile(rootDirectory: rootFD, name: name)
    if !inspected.isRegular {
      if inspected.error == ENOENT {
        return ["status": "missing"]
      }
      if inspected.error == 0 || inspected.error == ELOOP ||
        inspected.error == ENXIO
      {
        return ["status": "non_regular"]
      }
      throw iosFilesIOFailure(
        operation: "Inspecting the managed downloaded file",
        errorNumber: inspected.error
      )
    }
    guard let identity = inspected.identity else {
      return ["status": "missing"]
    }
    var response = identity.dictionary
    response["status"] = "ok"
    return response
  }

  private static func restoreQuarantinedFile(
    quarantineFD: Int32,
    quarantineName: String,
    rootFD: Int32,
    originalName: String
  ) -> Int32 {
    return moveEntryExclusive(
      sourceDirectory: quarantineFD,
      sourceName: quarantineName,
      destinationDirectory: rootFD,
      destinationName: originalName
    )
  }

  private static func recoverableQuarantineFailure(
    operation: String,
    restoreError: Int32?,
    quarantineName: String,
    originalName: String
  ) -> IosFilesBridgeFailure {
    var details: [String: Any] = [
      "state": "quarantined",
      "recoverable": true,
      "quarantineName": quarantineName,
      "originalName": originalName,
    ]
    if let restoreError = restoreError {
      details["restoreErrno"] = Int(restoreError)
    }
    return IosFilesBridgeFailure(
      code: "recoverable_quarantine",
      message:
        "\(operation); the file remains in the app private quarantine and was not deleted",
      details: details
    )
  }

  static func delete(arguments: [String: Any]) throws -> [String: Any] {
    guard let name = arguments["name"] as? String, validBaseName(name),
      let expectedIdentity = IosManagedFileIdentity(arguments: arguments)
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message: "A basename and confirmed file identity are required",
        details: nil
      )
    }

    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: false
    )
    if root.fd < 0 {
      if root.error == ENOENT {
        return ["status": "missing"]
      }
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads without following links",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    let rootFD = root.fd
    defer { _ = close(rootFD) }

    guard
      let quarantineFD = try openSupportSubdirectory(
        quarantineDirectoryName,
        createIfMissing: true
      )
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_quarantine",
        message: "The private quarantine directory is unavailable",
        details: nil
      )
    }
    defer { _ = close(quarantineFD) }

    let precheck = statEntry(
      dirFD: rootFD,
      name: name,
      followLinks: false
    )
    if precheck.error == ENOENT {
      return ["status": "missing"]
    }
    if precheck.error != 0 {
      throw iosFilesIOFailure(
        operation: "Inspecting the downloaded file before quarantine",
        errorNumber: precheck.error
      )
    }
    guard let preStat = precheck.value, isRegularFile(preStat) else {
      throw IosFilesBridgeFailure(
        code: "non_regular",
        message:
          "Only a regular file can be deleted; links and special files are not moved",
        details: nil
      )
    }
    let preIdentity = IosManagedFileIdentity(fileStat: preStat)
    guard preIdentity.matches(expectedIdentity) else {
      throw IosFilesBridgeFailure(
        code: "identity_changed",
        message:
          "The file identity changed after confirmation; it was not deleted",
        details: ["restored": false, "moved": false]
      )
    }

    var quarantineName = ""
    var moved = false
    for _ in 0..<maxQuarantineNameAttempts {
      let candidate = ".rustdesk-quarantine-\(UUID().uuidString)"
      let record = QuarantineRecord(
        quarantineName: candidate,
        originalName: name,
        identity: preIdentity,
        timestamp: Date().timeIntervalSince1970
      )
      try updateQuarantineManifest(
        quarantineFD: quarantineFD
      ) { records in
        records.removeAll { $0.quarantineName == candidate }
        records.append(record)
      }
      let moveError = moveEntryExclusive(
        sourceDirectory: rootFD,
        sourceName: name,
        destinationDirectory: quarantineFD,
        destinationName: candidate
      )
      if moveError == 0 {
        quarantineName = candidate
        moved = true
        break
      }
      removeQuarantineRecord(
        quarantineFD: quarantineFD,
        quarantineName: candidate
      )
      if moveError == ENOENT {
        return ["status": "missing"]
      }
      if moveError == EEXIST {
        continue
      }
      throw iosFilesIOFailure(
        operation: "Moving the downloaded file to private quarantine",
        errorNumber: moveError
      )
    }
    guard moved else {
      throw IosFilesBridgeFailure(
        code: "quarantine_name_conflict",
        message: "Unable to allocate a unique private quarantine name",
        details: nil
      )
    }

    let inspected = inspectEntryNoFollow(
      directoryFD: quarantineFD,
      name: quarantineName
    )
    let identityMatches =
      inspected.isRegular &&
      inspected.identity?.matches(expectedIdentity) == true
    if !identityMatches {
      if let actualIdentity = inspected.identity {
        _ = try? updateQuarantineManifest(
          quarantineFD: quarantineFD
        ) { records in
          guard
            let index = records.firstIndex(where: {
              $0.quarantineName == quarantineName
            })
          else {
            return
          }
          let timestamp = records[index].timestamp
          records[index] = QuarantineRecord(
            quarantineName: quarantineName,
            originalName: name,
            identity: actualIdentity,
            timestamp: timestamp
          )
        }
      }
      let restoreError = restoreQuarantinedFile(
        quarantineFD: quarantineFD,
        quarantineName: quarantineName,
        rootFD: rootFD,
        originalName: name
      )
      if restoreError != 0 {
        throw recoverableQuarantineFailure(
          operation: "The file changed before deletion",
          restoreError: restoreError,
          quarantineName: quarantineName,
          originalName: name
        )
      }
      removeQuarantineRecord(
        quarantineFD: quarantineFD,
        quarantineName: quarantineName
      )
      if !inspected.isRegular {
        throw IosFilesBridgeFailure(
          code: "non_regular",
          message:
            "Only a regular file can be deleted; it was restored without deletion",
          details: ["restored": true]
        )
      }
      throw IosFilesBridgeFailure(
        code: "identity_changed",
        message:
          "The file identity changed after confirmation; it was restored without deletion",
        details: ["restored": true]
      )
    }

    var unlinkError: Int32 = 0
    quarantineName.withCString { entry in
      if unlinkat(quarantineFD, entry, 0) != 0 {
        unlinkError = errno
      }
    }
    if unlinkError == 0 {
      removeQuarantineRecord(
        quarantineFD: quarantineFD,
        quarantineName: quarantineName
      )
      return ["status": "deleted"]
    }
    let restoreError = restoreQuarantinedFile(
      quarantineFD: quarantineFD,
      quarantineName: quarantineName,
      rootFD: rootFD,
      originalName: name
    )
    if restoreError != 0 {
      throw recoverableQuarantineFailure(
        operation: "Deleting the verified quarantined file failed",
        restoreError: restoreError,
        quarantineName: quarantineName,
        originalName: name
      )
    }
    removeQuarantineRecord(
      quarantineFD: quarantineFD,
      quarantineName: quarantineName
    )
    throw iosFilesIOFailure(
      operation: "Deleting the verified quarantined file",
      errorNumber: unlinkError,
      codeOverride: "delete_failed"
    )
  }

  static func statManagedDownloadsRoot(
    arguments: [String: Any]
  ) throws -> [String: Any] {
    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: false
    )
    if root.fd < 0 {
      if root.error == ENOENT {
        return ["status": "missing"]
      }
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads without following links",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    defer { _ = close(root.fd) }
    let inspected = statDescriptor(root.fd)
    guard let info = inspected.value, isDirectory(info) else {
      throw iosFilesIOFailure(
        operation: "Inspecting RustDeskDownloads",
        errorNumber: inspected.error,
        codeOverride: "invalid_root"
      )
    }
    return [
      "status": "ok",
      "dev": NSNumber(value: Int64(info.st_dev)),
      "ino": NSNumber(value: Int64(info.st_ino)),
    ]
  }

  static func listQuarantined(
    arguments: [String: Any]
  ) throws -> [[String: Any]] {
    guard
      let quarantineFD = try openSupportSubdirectory(
        quarantineDirectoryName,
        createIfMissing: false
      )
    else {
      return []
    }
    defer { _ = close(quarantineFD) }
    let stored = readQuarantineManifest(quarantineFD: quarantineFD)

    let documentsFD = try? openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    var rootFD: Int32? = nil
    if let documentsFD = documentsFD {
      let root = openDownloadsRoot(
        documentsFD: documentsFD,
        createIfMissing: false
      )
      if root.fd >= 0 {
        rootFD = root.fd
      }
    }
    defer {
      if let rootFD = rootFD {
        _ = close(rootFD)
      }
      if let documentsFD = documentsFD {
        _ = close(documentsFD)
      }
    }

    var kept: [QuarantineRecord] = []
    var items: [[String: Any]] = []
    var manifestChanged = false
    for record in stored {
      guard validBaseName(record.quarantineName) else {
        kept.append(record)
        continue
      }
      let source = inspectEntryNoFollow(
        directoryFD: quarantineFD,
        name: record.quarantineName
      )
      if source.error == ENOENT {
        manifestChanged = true
        continue
      }
      if source.error != 0 {
        kept.append(record)
        continue
      }
      guard source.isSupportedQuarantineEntry, let actual = source.identity
      else {
        kept.append(record)
        continue
      }
      let updated: QuarantineRecord
      if record.identity.matches(actual) {
        updated = record
      } else {
        updated = QuarantineRecord(
          quarantineName: record.quarantineName,
          originalName: record.originalName,
          identity: actual,
          timestamp: record.timestamp
        )
        manifestChanged = true
      }
      kept.append(updated)
      var item = updated.dictionary
      var originalExists = false
      if let rootFD = rootFD {
        let existing = statEntry(
          dirFD: rootFD,
          name: record.originalName,
          followLinks: false
        )
        originalExists = existing.error != ENOENT
      }
      item["originalExists"] = originalExists
      items.append(item)
    }
    if manifestChanged {
      _ = writeQuarantineManifest(
        quarantineFD: quarantineFD,
        records: kept
      )
    }
    return items
  }

  static func restoreQuarantined(
    arguments: [String: Any]
  ) throws -> [String: Any] {
    guard let quarantineName = arguments["quarantineName"] as? String,
      validBaseName(quarantineName)
    else {
      throw IosFilesBridgeFailure(
        code: "invalid_arguments",
        message: "A quarantined file name is required",
        details: nil
      )
    }
    guard
      let quarantineFD = try openSupportSubdirectory(
        quarantineDirectoryName,
        createIfMissing: false
      )
    else {
      throw IosFilesBridgeFailure(
        code: "not_found",
        message: "No private quarantine records exist",
        details: nil
      )
    }
    defer { _ = close(quarantineFD) }
    let records = readQuarantineManifest(quarantineFD: quarantineFD)
    guard
      let record = records.first(where: {
        $0.quarantineName == quarantineName
      })
    else {
      throw IosFilesBridgeFailure(
        code: "not_found",
        message: "The quarantined file record was not found",
        details: nil
      )
    }
    guard validBaseName(record.originalName) else {
      throw IosFilesBridgeFailure(
        code: "invalid_entry",
        message: "The quarantined record has an invalid original name",
        details: nil
      )
    }
    let source = inspectEntryNoFollow(
      directoryFD: quarantineFD,
      name: quarantineName
    )
    if source.error == ENOENT {
      removeQuarantineRecord(
        quarantineFD: quarantineFD,
        quarantineName: quarantineName
      )
      throw IosFilesBridgeFailure(
        code: "missing",
        message: "The quarantined file is no longer present",
        details: nil
      )
    }
    if source.error != 0 {
      throw iosFilesIOFailure(
        operation: "Inspecting the quarantined file",
        errorNumber: source.error
      )
    }
    guard source.isSupportedQuarantineEntry,
      let quarantinedIdentity = source.identity
    else {
      throw IosFilesBridgeFailure(
        code: "non_regular",
        message:
          "The quarantined entry is not a regular file, directory, or symbolic link and cannot be restored",
        details: [
          "state": "quarantined",
          "recoverable": true,
          "quarantineName": quarantineName,
          "originalName": record.originalName,
        ]
      )
    }
    if !record.identity.matches(quarantinedIdentity) {
      try updateQuarantineManifest(quarantineFD: quarantineFD) { records in
        guard
          let index = records.firstIndex(where: {
            $0.quarantineName == quarantineName
          })
        else {
          return
        }
        let existing = records[index]
        records[index] = QuarantineRecord(
          quarantineName: existing.quarantineName,
          originalName: existing.originalName,
          identity: quarantinedIdentity,
          timestamp: existing.timestamp
        )
      }
    }

    let documentsFD = try openTrustedDirectory(
      try documentsDirectoryURL(),
      operation: "Opening the app Documents directory"
    )
    defer { _ = close(documentsFD) }
    let root = openDownloadsRoot(
      documentsFD: documentsFD,
      createIfMissing: true
    )
    if root.fd < 0 {
      throw iosFilesIOFailure(
        operation: "Opening RustDeskDownloads for restore",
        errorNumber: root.error,
        codeOverride: "invalid_root"
      )
    }
    let rootFD = root.fd
    defer { _ = close(rootFD) }
    let rootInspection = statDescriptor(rootFD)
    guard let rootStat = rootInspection.value, isDirectory(rootStat) else {
      throw iosFilesIOFailure(
        operation: "Inspecting RustDeskDownloads for restore",
        errorNumber: rootInspection.error,
        codeOverride: "invalid_root"
      )
    }

    let restoreError = moveEntryExclusive(
      sourceDirectory: quarantineFD,
      sourceName: quarantineName,
      destinationDirectory: rootFD,
      destinationName: record.originalName
    )
    if restoreError == EEXIST {
      throw IosFilesBridgeFailure(
        code: "restore_conflict",
        message:
          "A file named \(record.originalName) already exists in RustDeskDownloads; the quarantined copy was kept",
        details: [
          "state": "quarantined",
          "recoverable": true,
          "quarantineName": quarantineName,
          "originalName": record.originalName,
          "errno": NSNumber(value: Int(EEXIST)),
        ]
      )
    }
    if restoreError != 0 {
      throw recoverableQuarantineFailure(
        operation: "Restoring the quarantined file failed",
        restoreError: restoreError,
        quarantineName: quarantineName,
        originalName: record.originalName
      )
    }

    let quarantinedIsDirectory = source.isDirectory
    let quarantinedIsSymlink = source.isSymlink
    let placed = inspectEntryNoFollow(
      directoryFD: rootFD,
      name: record.originalName
    )
    let rootAfter = statEntry(
      dirFD: documentsFD,
      name: downloadsDirectoryName,
      followLinks: false
    )
    let placedTypeMatches =
      quarantinedIsDirectory
      ? placed.isDirectory
      : quarantinedIsSymlink ? placed.isSymlink : placed.isRegular
    var restoredIdentity: IosManagedFileIdentity? = nil
    if placedTypeMatches,
      let identity = placed.identity,
      quarantinedIdentity.matches(identity)
    {
      restoredIdentity = identity
    }
    var rootUnchanged = false
    if let rootAfterStat = rootAfter.value, rootAfter.error == 0,
      isDirectory(rootAfterStat),
      rootAfterStat.st_dev == rootStat.st_dev,
      rootAfterStat.st_ino == rootStat.st_ino
    {
      rootUnchanged = true
    }
    guard let restoredIdentity = restoredIdentity, rootUnchanged else {
      let placedMatches =
        placedTypeMatches &&
        placed.identity.map { quarantinedIdentity.matches($0) } == true
      let canRollBack = placedMatches && rootUnchanged
      var rollbackError: Int32 = 0
      if canRollBack {
        rollbackError = moveEntryExclusive(
          sourceDirectory: rootFD,
          sourceName: record.originalName,
          destinationDirectory: quarantineFD,
          destinationName: quarantineName
        )
      }
      let code: String
      if !placedMatches {
        code = "post_restore_identity_mismatch"
      } else if !rootUnchanged {
        code = "download_root_changed"
      } else {
        code = "restore_unverified"
      }
      let rolledBack = canRollBack && rollbackError == 0
      throw IosFilesBridgeFailure(
        code: code,
        message: !placedMatches
          ? "The restored entry no longer matches the quarantined file; the public entry was left in place"
          : !rootUnchanged
            ? "RustDeskDownloads was moved or replaced during restore; the public entry was left in place"
            : "The restored file could not be verified in RustDeskDownloads",
        details: [
          "state": rolledBack ? "quarantined" : "conflict",
          "recoverable": rolledBack,
          "quarantineName": quarantineName,
          "originalName": record.originalName,
          "moved": true,
          "verified": false,
          "rollbackAttempted": canRollBack,
          "rollbackErrno": NSNumber(value: Int(rollbackError)),
          "rootErrno": NSNumber(value: Int(rootAfter.error)),
          "placedErrno": NSNumber(value: Int(placed.error)),
        ]
      )
    }

    removeQuarantineRecord(
      quarantineFD: quarantineFD,
      quarantineName: quarantineName
    )
    var response = restoredIdentity.dictionary
    response["status"] = "restored"
    response["originalName"] = record.originalName
    response["path"] = try documentsDownloadsURL()
      .appendingPathComponent(record.originalName, isDirectory: false).path
    return response
  }
}

@available(iOS 15.0, *)
private final class IosPipDisplayView: UIView {
  override class var layerClass: AnyClass {
    AVSampleBufferDisplayLayer.self
  }

  var displayLayer: AVSampleBufferDisplayLayer {
    layer as! AVSampleBufferDisplayLayer
  }
}

@available(iOS 15.0, *)
private final class IosPipController: NSObject,
  AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate
{
  private let channel: FlutterMethodChannel
  private let displayView: IosPipDisplayView
  private let displayLayer: AVSampleBufferDisplayLayer
  private var pipController: AVPictureInPictureController?
  private var controlTimebase: CMTimebase?
  private var lastPresentationTime = CMTime.zero

  init(viewController: FlutterViewController) {
    let view = IosPipDisplayView(
      frame: CGRect(x: 0, y: 0, width: 1, height: 1)
    )
    view.backgroundColor = .clear
    view.alpha = 0.01
    view.isUserInteractionEnabled = false
    displayView = view
    displayLayer = view.displayLayer
    channel = FlutterMethodChannel(
      name: "rustdesk/ios_pip",
      binaryMessenger: viewController.binaryMessenger
    )
    super.init()

    viewController.view.addSubview(view)
    displayLayer.videoGravity = .resizeAspect
    configureTimebase()
    let source = AVPictureInPictureController.ContentSource(
      sampleBufferDisplayLayer: displayLayer,
      playbackDelegate: self
    )
    let controller = AVPictureInPictureController(contentSource: source)
    controller.delegate = self
    controller.canStartPictureInPictureAutomaticallyFromInline = false
    pipController = controller
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  private func configureTimebase() {
    let clock = CMClockGetHostTimeClock()
    var timebase: CMTimebase?
    guard CMTimebaseCreateWithSourceClock(
      allocator: kCFAllocatorDefault,
      sourceClock: clock,
      timebaseOut: &timebase
    ) == noErr,
      let timebase = timebase
    else {
      return
    }
    CMTimebaseSetTime(timebase, time: CMClockGetTime(clock))
    CMTimebaseSetRate(timebase, rate: 1.0)
    displayLayer.controlTimebase = timebase
    controlTimebase = timebase
  }

  private func handle(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "isSupported":
      result(AVPictureInPictureController.isPictureInPictureSupported())
    case "isActive":
      result(pipController?.isPictureInPictureActive ?? false)
    case "start":
      let arguments = call.arguments as? [String: Any]
      let width = (arguments?["width"] as? NSNumber)?.intValue ?? 0
      let height = (arguments?["height"] as? NSNumber)?.intValue ?? 0
      result(start(width: max(width, 1), height: max(height, 1)))
    case "stop":
      result(stop())
    case "pushFrame":
      guard let arguments = call.arguments as? [String: Any],
        let rgba = arguments["rgba"] as? FlutterStandardTypedData,
        let width = (arguments["width"] as? NSNumber)?.intValue,
        let height = (arguments["height"] as? NSNumber)?.intValue,
        width > 0,
        height > 0
      else {
        result(false)
        return
      }
      result(pushFrame(rgba: rgba.data, width: width, height: height))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func start(width: Int, height: Int) -> Bool {
    guard AVPictureInPictureController.isPictureInPictureSupported() else {
      notifyState(false)
      return false
    }
    if pipController?.isPictureInPictureActive == true {
      notifyState(true)
      return true
    }

    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playback,
        mode: .default,
        options: [.mixWithOthers]
      )
      try session.setActive(true)
    } catch {
      notifyState(false)
      return false
    }

    guard let controller = pipController else {
      notifyState(false)
      return false
    }

    displayLayer.flush()
    guard let sampleBuffer = makeSampleBuffer(
      rgba: nil,
      width: width,
      height: height
    ) else {
      notifyState(false)
      return false
    }
    guard enqueue(sampleBuffer) else {
      notifyState(false)
      return false
    }

    guard controller.isPictureInPicturePossible else {
      notifyState(false)
      return false
    }

    controller.startPictureInPicture()
    return true
  }

  private func stop() -> Bool {
    guard let controller = pipController else {
      return false
    }
    controller.stopPictureInPicture()
    return true
  }

  private func pushFrame(rgba: Data, width: Int, height: Int) -> Bool {
    guard let sampleBuffer = makeSampleBuffer(
      rgba: rgba,
      width: width,
      height: height
    ) else {
      return false
    }
    return enqueue(sampleBuffer)
  }

  private func makeSampleBuffer(
    rgba: Data?,
    width: Int,
    height: Int
  ) -> CMSampleBuffer? {
    guard width > 0, height > 0, width <= 8192, height <= 8192 else {
      return nil
    }
    let expectedSize = width * height * 4
    if let rgba = rgba, rgba.count < expectedSize {
      return nil
    }

    let attributes = [
      kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
    ] as CFDictionary
    var pixelBuffer: CVPixelBuffer?
    guard CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attributes,
      &pixelBuffer
    ) == kCVReturnSuccess,
      let pixelBuffer = pixelBuffer
    else {
      return nil
    }

    guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
      return nil
    }
    defer {
      CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    }
    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
      return nil
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)

    if let rgba = rgba {
      rgba.withUnsafeBytes { rawBuffer in
        guard let source = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
          return
        }
        for row in 0..<height {
          let sourceRow = source.advanced(by: row * width * 4)
          let destinationRow = baseAddress
            .advanced(by: row * bytesPerRow)
            .assumingMemoryBound(to: UInt8.self)
          for column in 0..<width {
            let sourceOffset = column * 4
            let destinationOffset = column * 4
            destinationRow[destinationOffset] = sourceRow[sourceOffset + 2]
            destinationRow[destinationOffset + 1] = sourceRow[sourceOffset + 1]
            destinationRow[destinationOffset + 2] = sourceRow[sourceOffset]
            destinationRow[destinationOffset + 3] = sourceRow[sourceOffset + 3]
          }
        }
      }
    } else {
      for row in 0..<height {
        let destinationRow = baseAddress
          .advanced(by: row * bytesPerRow)
          .assumingMemoryBound(to: UInt8.self)
        for column in 0..<width {
          let offset = column * 4
          destinationRow[offset] = 0
          destinationRow[offset + 1] = 0
          destinationRow[offset + 2] = 0
          destinationRow[offset + 3] = 255
        }
      }
    }

    var formatDescription: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer,
      formatDescriptionOut: &formatDescription
    ) == noErr,
      let formatDescription = formatDescription
    else {
      return nil
    }

    let now = CMClockGetTime(CMClockGetHostTimeClock())
    let presentationTime: CMTime
    if CMTimeCompare(now, lastPresentationTime) > 0 {
      presentationTime = now
    } else {
      presentationTime = CMTimeAdd(
        lastPresentationTime,
        CMTime(value: 1, timescale: 600)
      )
    }
    lastPresentationTime = presentationTime
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 600),
      presentationTimeStamp: presentationTime,
      decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer,
      formatDescription: formatDescription,
      sampleTiming: &timing,
      sampleBufferOut: &sampleBuffer
    ) == noErr,
      let sampleBuffer = sampleBuffer
    else {
      return nil
    }
    return sampleBuffer
  }

  private func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool {
    if !displayLayer.isReadyForMoreMediaData {
      displayLayer.flush()
    }
    displayLayer.enqueue(sampleBuffer)
    if displayLayer.status == .failed {
      displayLayer.flush()
      return false
    }
    return true
  }

  private func notifyState(_ active: Bool) {
    let notify: () -> Void = { [weak self] in
      guard let self = self else {
        return
      }
      self.channel.invokeMethod(
        "onPipStateChanged",
        arguments: ["active": active]
      )
    }
    if Thread.isMainThread {
      notify()
    } else {
      DispatchQueue.main.async(execute: notify)
    }
  }

  func pictureInPictureControllerWillStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    notifyState(true)
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    notifyState(true)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    displayLayer.flush()
    notifyState(false)
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    displayLayer.flush()
    notifyState(false)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    notifyState(false)
    completionHandler(true)
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> CMTimeRange {
    CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> Bool {
    false
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {}

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }
}

private enum PresentationOutcome {
  case success(Any?)
  case failure(code: String, message: String, details: Any?)
}

private func deliverPresentationOutcome(
  _ outcome: PresentationOutcome,
  to result: FlutterResult?
) {
  switch outcome {
  case .success(let value):
    result?(value)
  case .failure(let code, let message, let details):
    result?(FlutterError(code: code, message: message, details: details))
  }
}

@available(iOS 14.0, *)
private final class DismissTrackingDocumentPicker:
  UIDocumentPickerViewController
{
  var onViewDidDisappear: (() -> Void)?

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if !isBeingPresented && !isMovingToParent {
      if let coordinator = transitionCoordinator {
        coordinator.animate(alongsideTransition: nil) { [weak self] context in
          if !context.isCancelled {
            self?.notifyDisappearedIfSettled()
          }
        }
      } else {
        notifyDisappearedIfSettled()
      }
    }
  }

  override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
    super.dismiss(animated: flag) { [weak self] in
      completion?()
      self?.notifyDisappearedIfSettled()
    }
  }

  deinit {
    onViewDidDisappear?()
  }

  private func notifyDisappearedIfSettled() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.viewIfLoaded?.window == nil &&
        self.presentingViewController == nil
      {
        self.onViewDidDisappear?()
      }
    }
  }
}

private final class DismissTrackingPreviewController: QLPreviewController {
  var onViewDidDisappear: (() -> Void)?
  private var notified = false

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    notifyDisappearedIfSettled()
  }

  override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
    super.dismiss(animated: flag) { [weak self] in
      completion?()
      self?.notifyDisappearedIfSettled()
    }
  }

  deinit {
    onViewDidDisappear?()
  }

  private func notifyDisappearedIfSettled() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.notified else { return }
      if self.presentingViewController == nil &&
        !self.isBeingPresented &&
        !self.isBeingDismissed &&
        self.presentedViewController == nil
      {
        self.notified = true
        self.onViewDidDisappear?()
      }
    }
  }
}

private final class DismissTrackingActivityViewController:
  UIActivityViewController
{
  var onViewDidDisappear: (() -> Void)?
  private var notified = false

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    notifyDisappearedIfSettled()
  }

  override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
    super.dismiss(animated: flag) { [weak self] in
      completion?()
      self?.notifyDisappearedIfSettled()
    }
  }

  deinit {
    onViewDidDisappear?()
  }

  private func notifyDisappearedIfSettled() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.notified else { return }
      if self.presentingViewController == nil &&
        !self.isBeingPresented &&
        !self.isBeingDismissed &&
        self.presentedViewController == nil
      {
        self.notified = true
        self.onViewDidDisappear?()
      }
    }
  }
}

private final class IosDocumentPickerBridge: NSObject,
  UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private final class PreviewSession: NSObject,
    QLPreviewControllerDataSource,
    QLPreviewControllerDelegate
  {
    let url: URL
    let snapshot: IosExportSnapshot?
    weak var controller: QLPreviewController?
    var result: FlutterResult?
    var onFinish: (() -> Void)?
    private var completed = false
    private var closed = false
    private var outcome: PresentationOutcome?
    private var graceScheduled = false
    private var closeWatchTimer: Timer?

    init(
      url: URL,
      snapshot: IosExportSnapshot?,
      result: @escaping FlutterResult
    ) {
      self.url = url
      self.snapshot = snapshot
      self.result = result
    }

    deinit {
      closeWatchTimer?.invalidate()
      snapshot?.discard()
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
      1
    }

    func previewController(
      _ controller: QLPreviewController,
      previewItemAt index: Int
    ) -> QLPreviewItem {
      url as NSURL
    }

    func previewControllerWillDismiss(_ controller: QLPreviewController) {
      recordOutcome(.success(true))
    }

    func previewControllerDidDismiss(_ controller: QLPreviewController) {
      recordOutcome(.success(true))
      recordClosed()
    }

    func recordOutcome(_ value: PresentationOutcome) {
      guard !completed else { return }
      if outcome == nil {
        outcome = value
      }
      finalizeIfReady()
    }

    func recordClosed() {
      guard !completed else { return }
      closed = true
      stopCloseWatch()
      finalizeIfReady()
    }

    func forceFinish(_ value: PresentationOutcome) {
      guard !completed else { return }
      completed = true
      stopCloseWatch()
      snapshot?.discard()
      if outcome == nil {
        outcome = value
      }
      let callback = result
      result = nil
      deliverPresentationOutcome(outcome ?? value, to: callback)
      onFinish?()
      onFinish = nil
    }

    private func finalizeIfReady() {
      guard !completed, closed else { return }
      guard outcome != nil else {
        scheduleGrace()
        return
      }
      let callback = result
      result = nil
      completed = true
      stopCloseWatch()
      snapshot?.discard()
      deliverPresentationOutcome(outcome ?? .success(false), to: callback)
      onFinish?()
      onFinish = nil
    }

    private func scheduleGrace() {
      guard !graceScheduled else { return }
      graceScheduled = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        guard let self = self, !self.completed, self.closed else { return }
        self.outcome = self.outcome ?? .success(false)
        self.finalizeIfReady()
      }
    }

    func startCloseWatch() {
      closeWatchTimer?.invalidate()
      closeWatchTimer = Timer.scheduledTimer(
        withTimeInterval: 0.25,
        repeats: true
      ) { [weak self] timer in
        guard let self = self else {
          timer.invalidate()
          return
        }
        if self.completed {
          timer.invalidate()
          return
        }
        guard let controller = self.controller else {
          self.recordClosed()
          return
        }
        if controller.presentingViewController == nil &&
          !controller.isBeingPresented &&
          !controller.isBeingDismissed &&
          controller.presentedViewController == nil
        {
          self.recordClosed()
        }
      }
    }

    private func stopCloseWatch() {
      closeWatchTimer?.invalidate()
      closeWatchTimer = nil
    }
  }

  private final class ShareSession {
    let snapshot: IosExportSnapshot?
    weak var controller: UIActivityViewController?
    var result: FlutterResult?
    var onFinish: (() -> Void)?
    private var completed = false
    private var closed = false
    private var outcome: PresentationOutcome?
    private var graceScheduled = false
    private var closeWatchTimer: Timer?

    init(
      controller: UIActivityViewController,
      snapshot: IosExportSnapshot?,
      result: @escaping FlutterResult
    ) {
      self.controller = controller
      self.snapshot = snapshot
      self.result = result
    }

    deinit {
      closeWatchTimer?.invalidate()
      snapshot?.discard()
    }

    func recordOutcome(_ value: PresentationOutcome) {
      guard !completed else { return }
      if outcome == nil {
        outcome = value
      }
      finalizeIfReady()
    }

    func recordClosed() {
      guard !completed else { return }
      closed = true
      stopCloseWatch()
      finalizeIfReady()
    }

    func completeAfterClose(_ value: PresentationOutcome) {
      guard !completed else { return }
      if outcome == nil {
        outcome = value
      }
      closed = true
      stopCloseWatch()
      finalizeIfReady()
    }

    func forceFinish(_ value: PresentationOutcome) {
      guard !self.completed else { return }
      self.completed = true
      stopCloseWatch()
      snapshot?.discard()
      if outcome == nil {
        outcome = value
      }
      let callback = result
      result = nil
      deliverPresentationOutcome(outcome ?? value, to: callback)
      onFinish?()
      onFinish = nil
    }

    private func finalizeIfReady() {
      guard !completed, closed else { return }
      guard outcome != nil else {
        scheduleGrace()
        return
      }
      let callback = result
      result = nil
      completed = true
      stopCloseWatch()
      snapshot?.discard()
      deliverPresentationOutcome(outcome ?? .success(false), to: callback)
      onFinish?()
      onFinish = nil
    }

    private func scheduleGrace() {
      guard !graceScheduled else { return }
      graceScheduled = true
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
        guard let self = self, !self.completed, self.closed else { return }
        self.outcome = self.outcome ?? .success(false)
        self.finalizeIfReady()
      }
    }

    func startCloseWatch() {
      closeWatchTimer?.invalidate()
      closeWatchTimer = Timer.scheduledTimer(
        withTimeInterval: 0.25,
        repeats: true
      ) { [weak self] timer in
        guard let self = self else {
          timer.invalidate()
          return
        }
        if self.completed {
          timer.invalidate()
          return
        }
        guard let controller = self.controller else {
          self.recordClosed()
          return
        }
        if controller.presentingViewController == nil &&
          !controller.isBeingPresented &&
          !controller.isBeingDismissed &&
          controller.presentedViewController == nil
        {
          self.recordClosed()
        }
      }
    }

    private func stopCloseWatch() {
      closeWatchTimer?.invalidate()
      closeWatchTimer = nil
    }
  }

  private final class PendingPicker {
    weak var picker: UIDocumentPickerViewController?
    weak var presenter: UIViewController?
    let isExporting: Bool
    let snapshot: IosExportSnapshot?
    var result: FlutterResult?
    var completed = false
    var closed = false
    var outcome: PresentationOutcome?
    var closedCallbacks: [() -> Void] = []

    init(
      picker: UIDocumentPickerViewController,
      isExporting: Bool,
      result: @escaping FlutterResult,
      snapshot: IosExportSnapshot? = nil
    ) {
      self.picker = picker
      self.isExporting = isExporting
      self.snapshot = snapshot
      self.result = result
    }
  }

  private let channel: FlutterMethodChannel
  private let storageQueue = DispatchQueue(
    label: "rustdesk.ios_files.storage",
    qos: .userInitiated
  )
  private weak var fallbackPresenter: UIViewController?
  private var pending: PendingPicker?
  private var previewSession: PreviewSession?
  private var shareSession: ShareSession?
  private var isPreparingPresentation = false
  private var preparingToken: UUID?
  private var preparingResult: FlutterResult?
  private var preparingCancelled = false

  init(viewController: FlutterViewController) {
    channel = FlutterMethodChannel(
      name: "rustdesk/ios_files",
      binaryMessenger: viewController.binaryMessenger
    )
    fallbackPresenter = viewController
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    settleStalePendingIfNeeded()
    switch call.method {
    case "isFilesAvailable":
      result(filesCapabilities()["filesImportAvailable"] as? Bool ?? false)
    case "filesImportAvailable", "filesExportAvailable", "previewAvailable",
      "shareAvailable":
      result(filesCapabilities()[call.method])
    case "fileCapabilities":
      result(filesCapabilities())
    case "publishDownloadedFile":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.publish(arguments: $0)
      }
    case "publishDownloadedDirectory":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.publishDirectory(arguments: $0)
      }
    case "prepareStagedDownloadDirectory":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.prepareStagedDownloadDirectory(arguments: $0)
      }
    case "discardStagedDownloadDirectory":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.discardStagedDownloadDirectory(arguments: $0)
      }
    case "statDownloadedFile":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.statDownloaded(arguments: $0)
      }
    case "statDownloadedDirectory":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.statDownloadedDirectory(arguments: $0)
      }
    case "deleteDownloadedFile":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.delete(arguments: $0)
      }
    case "statManagedDownloadsRoot":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.statManagedDownloadsRoot(arguments: $0)
      }
    case "listQuarantinedDownloads":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.listQuarantined(arguments: $0)
      }
    case "restoreQuarantinedDownload":
      runStorageCall(call, result: result) {
        try IosManagedFileStorage.restoreQuarantined(arguments: $0)
      }
    case "cancelPicker":
      cancelPending { result(true) }
    case "pickFilesToSend":
      if #available(iOS 14.0, *) {
        pickFilesToSend(result: result)
      } else {
        rejectUnavailable(result)
      }
    case "exportFileToFiles":
      guard let arguments = call.arguments as? [String: Any],
        let path = arguments["path"] as? String,
        !path.isEmpty
      else {
        rejectInvalidPath(result)
        return
      }
      if #available(iOS 14.0, *) {
        exportFileToFiles(path: path, arguments: arguments, result: result)
      } else {
        rejectUnavailable(result)
      }
    case "previewFile":
      guard let arguments = call.arguments as? [String: Any],
        let path = filePath(from: call.arguments)
      else {
        rejectInvalidPath(result)
        return
      }
      previewFile(path: path, arguments: arguments, result: result)
    case "shareFile":
      guard let arguments = call.arguments as? [String: Any],
        let path = filePath(from: call.arguments)
      else {
        rejectInvalidPath(result)
        return
      }
      shareFile(
        path: path,
        arguments: arguments,
        anchor: anchorRect(from: call.arguments),
        result: result
      )
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func filesCapabilities() -> [String: Any] {
    if #available(iOS 14.0, *) {
      return [
        "filesImportAvailable": true,
        "filesExportAvailable": true,
        "previewAvailable": true,
        "shareAvailable": true,
      ]
    }
    return [
      "filesImportAvailable": false,
      "filesExportAvailable": false,
      "previewAvailable": true,
      "shareAvailable": true,
    ]
  }

  private func runStorageCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult,
    operation: @escaping ([String: Any]) throws -> Any
  ) {
    let arguments: [String: Any]
    if call.arguments == nil {
      arguments = [:]
    } else if let dictionary = call.arguments as? [String: Any] {
      arguments = dictionary
    } else {
      result(
        FlutterError(
          code: "invalid_arguments",
          message: "A keyed argument map is required",
          details: nil
        )
      )
      return
    }
    storageQueue.async {
      do {
        let response = try operation(arguments)
        DispatchQueue.main.async {
          result(response)
        }
      } catch let error as IosFilesBridgeFailure {
        DispatchQueue.main.async {
          result(error.flutterError)
        }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "storage_failed",
              message: error.localizedDescription,
              details: nil
            )
          )
        }
      }
    }
  }

  private func filePath(from arguments: Any?) -> String? {
    guard let arguments = arguments as? [String: Any],
      let path = arguments["path"] as? String,
      !path.isEmpty
    else {
      return nil
    }
    return path
  }

  private func resolvedPresentationFile(
    path: String,
    arguments: [String: Any],
    completion: @escaping (
      Result<IosPresentationFile, IosFilesBridgeFailure>
    ) -> Void
  ) {
    storageQueue.async {
      let outcome: Result<IosPresentationFile, IosFilesBridgeFailure>
      do {
        outcome = .success(
          try IosManagedFileStorage.presentationFile(
            path: path,
            arguments: arguments
          )
        )
      } catch let failure as IosFilesBridgeFailure {
        outcome = .failure(failure)
      } catch {
        outcome = .failure(
          IosFilesBridgeFailure(
            code: "io_error",
            message: error.localizedDescription,
            details: nil
          )
        )
      }
      DispatchQueue.main.async {
        completion(outcome)
      }
    }
  }

  private func preparePresentationFile(
    path: String,
    arguments: [String: Any],
    result: @escaping FlutterResult,
    onReady: @escaping (IosPresentationFile, UIViewController) -> Void
  ) {
    if hasActivePresentation {
      rejectBusy(result)
      return
    }
    let token = UUID()
    isPreparingPresentation = true
    preparingToken = token
    preparingResult = result
    preparingCancelled = false
    resolvedPresentationFile(path: path, arguments: arguments) {
      [weak self] outcome in
      guard let self = self else {
        if case .success(let presentation) = outcome {
          presentation.snapshot?.discard()
        }
        return
      }
      guard self.preparingToken == token else {
        if case .success(let presentation) = outcome {
          presentation.snapshot?.discard()
        }
        return
      }
      let wasCancelled = self.preparingCancelled
      self.isPreparingPresentation = false
      self.preparingToken = nil
      self.preparingResult = nil
      self.preparingCancelled = false
      if wasCancelled {
        if case .success(let presentation) = outcome {
          presentation.snapshot?.discard()
        }
        return
      }
      switch outcome {
      case .failure(let failure):
        result(failure.flutterError)
      case .success(let presentation):
        guard let presenter = self.presentableViewController() else {
          presentation.snapshot?.discard()
          self.rejectNoPresenter(result)
          return
        }
        onReady(presentation, presenter)
      }
    }
  }

  private func anchorRect(from arguments: Any?) -> CGRect? {
    guard let arguments = arguments as? [String: Any],
      let x = (arguments["anchorX"] as? NSNumber)?.doubleValue,
      let y = (arguments["anchorY"] as? NSNumber)?.doubleValue,
      let width = (arguments["anchorWidth"] as? NSNumber)?.doubleValue,
      let height = (arguments["anchorHeight"] as? NSNumber)?.doubleValue
    else {
      return nil
    }
    return CGRect(x: x, y: y, width: width, height: height)
  }

  private func rejectInvalidPath(_ result: @escaping FlutterResult) {
    result(
      FlutterError(
        code: "invalid_arguments",
        message: "Missing file path",
        details: nil
      )
    )
  }

  private func rejectUnavailable(_ result: @escaping FlutterResult) {
    result(
      FlutterError(
        code: "unavailable",
        message: "This feature requires iOS 14 or later",
        details: nil
      )
    )
  }

  deinit {
    if let prepResult = preparingResult {
      preparingResult = nil
      isPreparingPresentation = false
      preparingToken = nil
      preparingCancelled = false
      deliverPresentationOutcome(
        .failure(
          code: "unavailable_presenter",
          message: "The file presentation host was released",
          details: nil
        ),
        to: prepResult
      )
    }
    if let target = pending, !target.completed {
      target.closed = true
      target.completed = true
      pending = nil
      target.snapshot?.discard()
      let result = target.result
      target.result = nil
      deliverPresentationOutcome(
        .failure(
          code: "unavailable_presenter",
          message: "The file picker host was released",
          details: nil
        ),
        to: result
      )
      let callbacks = target.closedCallbacks
      target.closedCallbacks.removeAll()
      for callback in callbacks {
        callback()
      }
    }
    previewSession?.forceFinish(
      .failure(
        code: "unavailable_presenter",
        message: "The Quick Look host was released",
        details: nil
      )
    )
    shareSession?.forceFinish(
      .failure(
        code: "unavailable_presenter",
        message: "The share sheet host was released",
        details: nil
      )
    )
  }

  /// Settle any presentation whose host or view has gone away so later
  /// requests never get stuck on `busy`.
  private func settleStalePendingIfNeeded() {
    if let session = previewSession {
      if let controller = session.controller {
        if controller.presentingViewController == nil &&
          !controller.isBeingPresented &&
          !controller.isBeingDismissed &&
          controller.presentedViewController == nil
        {
          session.recordClosed()
        }
      } else {
        session.recordClosed()
      }
    }
    if let session = shareSession {
      if let controller = session.controller {
        if controller.presentingViewController == nil &&
          !controller.isBeingPresented &&
          !controller.isBeingDismissed &&
          controller.presentedViewController == nil
        {
          session.recordClosed()
        }
      } else {
        session.recordClosed()
      }
    }
    guard let target = pending, !target.completed else { return }
    guard let picker = target.picker else {
      fail(
        target,
        code: "present_failed",
        message: "Document picker was dismissed before completing"
      )
      return
    }
    if pickerIsDetached(picker) {
      recordPickerClosed(target)
    }
  }

  private func pickerIsDetached(
    _ picker: UIDocumentPickerViewController?
  ) -> Bool {
    guard let picker = picker else { return true }
    return picker.presentingViewController == nil
      && !picker.isBeingPresented
      && !picker.isBeingDismissed
      && picker.presentedViewController == nil
  }

  /// Returns a controller that is attached to a visible window and is not in
  /// the middle of a presentation/dismissal transition.
  private func presentableViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap {
      $0 as? UIWindowScene
    }
    let window = scenes
      .first { $0.activationState == .foregroundActive }?
      .windows.first { $0.isKeyWindow }
      ?? scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
      ?? scenes.first?.windows.first
    guard let window = window,
      window.windowScene != nil,
      !window.isHidden,
      window.rootViewController != nil
    else {
      return nil
    }
    var controller = window.rootViewController ?? fallbackPresenter
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    guard let presenter = controller,
      presenter.isViewLoaded,
      presenter.view.window != nil,
      presenter.presentedViewController == nil,
      !presenter.isBeingPresented,
      !presenter.isBeingDismissed,
      presenter.transitionCoordinator == nil
    else {
      return nil
    }
    return presenter
  }

  private func recordPickerOutcome(
    _ target: PendingPicker,
    _ outcome: PresentationOutcome
  ) {
    guard pending === target, !target.completed else { return }
    if target.outcome == nil {
      target.outcome = outcome
    }
    finalizePickerIfReady(target)
  }

  private func recordPickerClosed(_ target: PendingPicker) {
    target.closed = true
    if pending === target {
      finalizePickerIfReady(target)
    }
    let callbacks = target.closedCallbacks
    target.closedCallbacks.removeAll()
    for callback in callbacks {
      callback()
    }
  }

  private func finalizePickerIfReady(_ target: PendingPicker) {
    guard pending === target, !target.completed, target.closed else { return }
    target.completed = true
    pending = nil
    target.snapshot?.discard()
    let result = target.result
    target.result = nil
    let outcome =
      target.outcome
      ?? .success(target.isExporting ? false : [[String: Any]]())
    deliverPresentationOutcome(outcome, to: result)
  }

  private func finishPicker(
    _ target: PendingPicker,
    outcome: PresentationOutcome,
    animated: Bool = true
  ) {
    guard pending === target, !target.closed else { return }
    if target.outcome == nil && !target.completed {
      target.outcome = outcome
    }
    guard let picker = target.picker else {
      recordPickerClosed(target)
      return
    }
    if pickerIsDetached(picker) {
      recordPickerClosed(target)
      return
    }
    let dismissalHost = picker.presentingViewController ?? picker
    dismissalHost.dismiss(animated: animated) {
      [weak self, weak target, weak picker] in
      guard let self = self, let target = target else { return }
      guard self.pending === target, !target.closed else { return }
      guard picker == nil || self.pickerIsDetached(picker) else { return }
      self.recordPickerClosed(target)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      [weak self, weak target] in
      guard let self = self, let target = target else { return }
      guard self.pending === target, !target.closed else { return }
      if self.pickerIsDetached(target.picker) {
        self.recordPickerClosed(target)
      }
    }
  }

  private func complete(_ target: PendingPicker, with value: Any?) {
    finishPicker(target, outcome: .success(value))
  }

  private func fail(_ target: PendingPicker, code: String, message: String) {
    finishPicker(
      target,
      outcome: .failure(code: code, message: message, details: nil),
      animated: false
    )
  }

  private func rejectBusy(_ result: @escaping FlutterResult) {
    result(
      FlutterError(
        code: "busy",
        message: "A file panel is already active",
        details: nil
      )
    )
  }

  private func rejectNoPresenter(_ result: @escaping FlutterResult) {
    result(
      FlutterError(
        code: "present_failed",
        message: "No presentable view controller",
        details: nil
      )
    )
  }

  /// Explicitly fail any in-flight request and dismiss its picker. Called from
  /// Dart when the owning sheet/page is torn down, and also when the presenter
  /// is no longer usable.
  private func cancelPending(completion: @escaping () -> Void) {
    if isPreparingPresentation && preparingToken != nil {
      preparingCancelled = true
      let result = preparingResult
      preparingResult = nil
      deliverPresentationOutcome(
        .failure(
          code: "cancelled",
          message: "File presentation was cancelled",
          details: nil
        ),
        to: result
      )
      completion()
      return
    }
    guard let target = pending, !target.closed else {
      completion()
      return
    }
    target.closedCallbacks.append(completion)
    finishPicker(
      target,
      outcome: .failure(
        code: "cancelled",
        message: "Document picker was cancelled",
        details: nil
      ),
      animated: false
    )
  }

  private func present(
    _ picker: UIDocumentPickerViewController,
    on presenter: UIViewController,
    target: PendingPicker
  ) {
    target.presenter = presenter
    presenter.present(picker, animated: true) { [weak self, weak picker] in
      guard let self = self, let picker = picker else { return }
      picker.presentationController?.delegate = self
    }
    picker.presentationController?.delegate = self
    if presenter.presentedViewController !== picker {
      fail(
        target,
        code: "present_failed",
        message: "Document picker could not be presented"
      )
    }
  }

  private func settleDisappearedPicker(
    _ picker: UIDocumentPickerViewController?
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      guard let target = self.pending, !target.completed else {
        return
      }
      if let picker = picker {
        guard target.picker === picker else { return }
        guard picker.viewIfLoaded?.window == nil ||
          picker.presentingViewController == nil
        else {
          return
        }
      } else {
        guard target.picker == nil else { return }
      }
      if target.outcome == nil {
        target.outcome = .success(
          target.isExporting ? false : [[String: Any]]()
        )
      }
      self.recordPickerClosed(target)
    }
  }

  private var hasActivePresentation: Bool {
    isPreparingPresentation || pending != nil || previewSession != nil
      || shareSession != nil
  }

  @available(iOS 14.0, *)
  private func pickFilesToSend(result: @escaping FlutterResult) {
    if hasActivePresentation {
      rejectBusy(result)
      return
    }
    guard let presenter = presentableViewController() else {
      rejectNoPresenter(result)
      return
    }
    let picker = DismissTrackingDocumentPicker(
      forOpeningContentTypes: [.item],
      asCopy: true
    )
    picker.onViewDidDisappear = { [weak self, weak picker] in
      guard let self = self else { return }
      self.settleDisappearedPicker(picker)
    }
    picker.delegate = self
    picker.allowsMultipleSelection = true
    picker.modalPresentationStyle = .pageSheet
    let target = PendingPicker(
      picker: picker,
      isExporting: false,
      result: result
    )
    pending = target
    present(picker, on: presenter, target: target)
  }

  @available(iOS 14.0, *)
  private func exportFileToFiles(
    path: String,
    arguments: [String: Any],
    result: @escaping FlutterResult
  ) {
    preparePresentationFile(
      path: path,
      arguments: arguments,
      result: result
    ) { [weak self] presentation, presenter in
      guard let self = self else {
        presentation.snapshot?.discard()
        deliverPresentationOutcome(
          .failure(
            code: "unavailable_presenter",
            message: "The file presentation host was released",
            details: nil
          ),
          to: result
        )
        return
      }
      let picker = DismissTrackingDocumentPicker(
        forExporting: [presentation.url],
        asCopy: true
      )
      picker.onViewDidDisappear = { [weak self, weak picker] in
        guard let self = self else { return }
        self.settleDisappearedPicker(picker)
      }
      picker.delegate = self
      picker.modalPresentationStyle = .pageSheet
      let target = PendingPicker(
        picker: picker,
        isExporting: true,
        result: result,
        snapshot: presentation.snapshot
      )
      self.pending = target
      self.present(picker, on: presenter, target: target)
    }
  }

  private func previewFile(
    path: String,
    arguments: [String: Any],
    result: @escaping FlutterResult
  ) {
    preparePresentationFile(
      path: path,
      arguments: arguments,
      result: result
    ) { [weak self] presentation, presenter in
      guard let self = self else {
        presentation.snapshot?.discard()
        deliverPresentationOutcome(
          .failure(
            code: "unavailable_presenter",
            message: "The file presentation host was released",
            details: nil
          ),
          to: result
        )
        return
      }
      let controller = DismissTrackingPreviewController()
      let session = PreviewSession(
        url: presentation.url,
        snapshot: presentation.snapshot,
        result: result
      )
      controller.onViewDidDisappear = { [weak session] in
        session?.recordClosed()
      }
      controller.dataSource = session
      controller.delegate = session
      session.controller = controller
      controller.modalPresentationStyle =
        UIDevice.current.userInterfaceIdiom == .pad ? .formSheet : .fullScreen
      self.previewSession = session
      session.onFinish = { [weak self, weak session] in
        guard let self = self, let session = session else { return }
        if self.previewSession === session {
          self.previewSession = nil
        }
      }
      presenter.present(controller, animated: true) { [weak session] in
        session?.startCloseWatch()
      }
      if presenter.presentedViewController !== controller {
        session.forceFinish(
          .failure(
            code: "present_failed",
            message: "Quick Look could not be presented",
            details: nil
          )
        )
      }
    }
  }

  private func shareFile(
    path: String,
    arguments: [String: Any],
    anchor: CGRect?,
    result: @escaping FlutterResult
  ) {
    preparePresentationFile(
      path: path,
      arguments: arguments,
      result: result
    ) { [weak self] presentation, presenter in
      guard let self = self else {
        presentation.snapshot?.discard()
        deliverPresentationOutcome(
          .failure(
            code: "unavailable_presenter",
            message: "The file presentation host was released",
            details: nil
          ),
          to: result
        )
        return
      }
      let controller = DismissTrackingActivityViewController(
        activityItems: [presentation.url],
        applicationActivities: nil
      )
      let session = ShareSession(
        controller: controller,
        snapshot: presentation.snapshot,
        result: result
      )
      controller.onViewDidDisappear = { [weak session] in
        session?.recordClosed()
      }
      self.shareSession = session
      session.onFinish = { [weak self, weak session] in
        guard let self = self, let session = session else { return }
        if self.shareSession === session {
          self.shareSession = nil
        }
      }
      controller.completionWithItemsHandler = {
        [weak session] _, completed, _, error in
        let value: PresentationOutcome
        if let error = error {
          value = .failure(
            code: "share_failed",
            message: error.localizedDescription,
            details: nil
          )
        } else {
          value = .success(completed)
        }
        DispatchQueue.main.async {
          guard let session = session else { return }
          session.completeAfterClose(value)
        }
      }
      if let popover = controller.popoverPresentationController {
        let bounds = presenter.view.bounds
        let sourceRect: CGRect
        if let anchor = anchor, !anchor.isNull, !anchor.isEmpty {
          let x = min(max(anchor.midX, bounds.minX), bounds.maxX)
          let y = min(max(anchor.midY, bounds.minY), bounds.maxY)
          sourceRect = CGRect(x: x, y: y, width: 1, height: 1)
        } else {
          sourceRect = CGRect(
            x: bounds.midX,
            y: bounds.midY,
            width: 1,
            height: 1
          )
        }
        popover.sourceView = presenter.view
        popover.sourceRect = sourceRect
        popover.permittedArrowDirections = []
      }
      presenter.present(controller, animated: true) { [weak session] in
        session?.startCloseWatch()
      }
      if presenter.presentedViewController !== controller {
        session.forceFinish(
          .failure(
            code: "share_failed",
            message: "Activity sheet could not be presented",
            details: nil
          )
        )
      }
    }
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    guard let target = pending, !target.completed, target.outcome == nil else {
      return
    }
    guard let picker = target.picker else {
      fail(
        target,
        code: "present_failed",
        message: "Document picker was released before completing"
      )
      return
    }
    guard picker === controller else { return }
    if target.isExporting {
      complete(target, with: true)
      return
    }
    let fileManager = FileManager.default
    var files: [[String: Any]] = []
    var copyError: Error?
    for url in urls {
      let accessed = url.startAccessingSecurityScopedResource()
      defer {
        if accessed {
          url.stopAccessingSecurityScopedResource()
        }
      }
      guard fileManager.fileExists(atPath: url.path) else { continue }
      if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ==
        true
      {
        continue
      }
      do {
        let directory = try makeUploadStagingDirectory()
        let stagedURL = directory.appendingPathComponent(
          url.lastPathComponent,
          isDirectory: false
        )
        do {
          try fileManager.copyItem(at: url, to: stagedURL)
        } catch {
          try? fileManager.removeItem(at: directory)
          throw error
        }
        let attributes = try? fileManager.attributesOfItem(
          atPath: stagedURL.path
        )
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        files.append([
          "path": stagedURL.path,
          "name": url.lastPathComponent,
          "size": size,
        ])
      } catch {
        copyError = error
      }
    }
    if files.isEmpty && !urls.isEmpty {
      fail(
        target,
        code: "copy_failed",
        message: copyError?.localizedDescription ??
          "Selected files could not be copied to app storage"
      )
      return
    }
    complete(target, with: files)
  }

  private func makeUploadStagingDirectory() throws -> URL {
    let fileManager = FileManager.default
    let support = try fileManager.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )
    let directory = support
      .appendingPathComponent("RustDeskTransferStaging", isDirectory: true)
      .appendingPathComponent("uploads", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fileManager.createDirectory(
      at: directory,
      withIntermediateDirectories: true
    )
    return directory
  }

  func documentPickerWasCancelled(
    _ controller: UIDocumentPickerViewController
  ) {
    guard let target = pending, !target.completed else { return }
    guard let picker = target.picker else {
      fail(
        target,
        code: "present_failed",
        message: "Document picker was released before completing"
      )
      return
    }
    guard picker === controller else { return }
    complete(target, with: target.isExporting ? false : [[String: Any]]())
  }

  func presentationControllerDidDismiss(
    _ presentationController: UIPresentationController
  ) {
    let presented = presentationController.presentedViewController
    if let session = previewSession,
      let controller = session.controller,
      presented === controller
    {
      session.recordOutcome(.success(true))
      session.recordClosed()
      return
    }
    if let session = shareSession,
      let controller = session.controller,
      presented === controller
    {
      session.recordClosed()
      return
    }
    guard let target = pending, !target.completed else { return }
    guard let picker = target.picker else {
      fail(
        target,
        code: "present_failed",
        message: "Document picker was released before completing"
      )
      return
    }
    guard presented === picker else { return }
    if target.outcome == nil {
      target.outcome = .success(
        target.isExporting ? false : [[String: Any]]()
      )
    }
    recordPickerClosed(target)
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let pathMonitor = NWPathMonitor()
  private var networkChannel: FlutterMethodChannel?
  private var isCellular: Bool = false
  private var networkType: String = ""
  private var supportsIPv6: Bool = false
  private var iosPipControllerStorage: AnyObject?
  private var iosFilesBridgeStorage: AnyObject?

  @available(iOS 15.0, *)
  private var iosPipController: IosPipController? {
    get {
      iosPipControllerStorage as? IosPipController
    }
    set {
      iosPipControllerStorage = newValue
    }
  }

  private var iosFilesBridge: IosDocumentPickerBridge? {
    get {
      iosFilesBridgeStorage as? IosDocumentPickerBridge
    }
    set {
      iosFilesBridgeStorage = newValue
    }
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    cleanupExpiredUploadStaging()
    GeneratedPluginRegistrant.register(with: self)
    dummyMethodToEnforceBundling()
    setupNetworkMonitor()
    setupIosPip()
    setupIosFilesBridge()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    cleanupExpiredUploadStaging()
    super.applicationWillTerminate(application)
  }

  private func cleanupExpiredUploadStaging() {
    let fileManager = FileManager.default
    guard let support = try? fileManager.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: false
    ) else {
      return
    }
    cleanupExpiredExportSnapshots(in: support)
    let uploads = support
      .appendingPathComponent("RustDeskTransferStaging", isDirectory: true)
      .appendingPathComponent("uploads", isDirectory: true)
    guard let entries = try? fileManager.contentsOfDirectory(
      at: uploads,
      includingPropertiesForKeys: [.contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) else {
      return
    }
    let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
    for entry in entries {
      guard
        let values = try? entry.resourceValues(
          forKeys: [.contentModificationDateKey]
        ),
        let modified = values.contentModificationDate,
        modified < cutoff
      else {
        continue
      }
      try? fileManager.removeItem(at: entry)
    }
  }

  private func cleanupExpiredExportSnapshots(in support: URL) {
    let fileManager = FileManager.default
    let snapshots = support.appendingPathComponent(
      "export_snapshots",
      isDirectory: true
    )
    guard
      let entries = try? fileManager.contentsOfDirectory(
        at: snapshots,
        includingPropertiesForKeys: [
          .contentModificationDateKey,
          .isDirectoryKey,
        ],
        options: [.skipsHiddenFiles]
      )
    else {
      return
    }
    let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
    for entry in entries {
      guard
        let values = try? entry.resourceValues(
          forKeys: [.contentModificationDateKey, .isDirectoryKey]
        ),
        values.isDirectory == true,
        let modified = values.contentModificationDate,
        modified < cutoff
      else {
        continue
      }
      try? fileManager.removeItem(at: entry)
    }
  }

  private func setupIosFilesBridge() {
    guard let controller = window?.rootViewController as? FlutterViewController
    else {
      return
    }
    iosFilesBridge = IosDocumentPickerBridge(viewController: controller)
  }

  private func setupIosPip() {
    if #available(iOS 15.0, *),
      let controller = window?.rootViewController as? FlutterViewController
    {
      iosPipController = IosPipController(viewController: controller)
    }
  }

  private func setupNetworkMonitor() {
    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: "rustdesk/ios_network",
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        if call.method == "isCellular" {
          result(self?.isCellular ?? false)
        } else if call.method == "networkType" {
          result(self?.networkType ?? "")
        } else if call.method == "supportsIPv6" {
          result(self?.supportsIPv6 ?? false)
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
      self.networkChannel = channel
    }

    pathMonitor.pathUpdateHandler = { [weak self] path in
      guard let self = self else { return }
      let cellular = path.status == .satisfied &&
        path.usesInterfaceType(.cellular) &&
        !path.usesInterfaceType(.wifi) &&
        !path.usesInterfaceType(.wiredEthernet)
      let supportsIPv6 = path.status == .satisfied && path.supportsIPv6
      let currentType: String
      if path.status != .satisfied {
        currentType = "Offline"
      } else if path.usesInterfaceType(.wifi) {
        currentType = "Wi-Fi"
      } else if path.usesInterfaceType(.wiredEthernet) {
        currentType = "Ethernet"
      } else if path.usesInterfaceType(.cellular) {
        currentType = "Cellular"
      } else {
        currentType = ""
      }
      if self.isCellular != cellular || self.networkType != currentType ||
        self.supportsIPv6 != supportsIPv6 {
        self.isCellular = cellular
        self.networkType = currentType
        self.supportsIPv6 = supportsIPv6
        self.networkChannel?.invokeMethod(
          "onNetworkChanged",
          arguments: [
            "isCellular": cellular,
            "networkType": currentType,
            "supportsIPv6": supportsIPv6,
          ]
        )
      }
    }
    pathMonitor.start(queue: .main)
  }

  public func dummyMethodToEnforceBundling() {
    dummy_method_to_enforce_bundling()
    session_get_rgba(nil, 0)
  }
}
