import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/utils/event_loop.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:flutter_hbb/web/dummy.dart'
    if (dart.library.html) 'package:flutter_hbb/web/web_unique.dart';

import '../consts.dart';
import 'ios_directory_io.dart';
import 'ios_download_jobs.dart';
import 'ios_file_sort.dart';
import 'ios_managed_paths.dart';
import 'model.dart';
import 'platform_model.dart';

enum SortBy {
  name,
  type,
  modified,
  size;

  @override
  String toString() {
    final str = this.name.toString();
    return "${str[0].toUpperCase()}${str.substring(1)}";
  }
}

class JobID {
  int _count = 0;
  int next() {
    try {
      if (!isWeb) {
        String v = bind.mainGetCommonSync(key: 'transfer-job-id');
        return int.parse(v);
      }
    } catch (e) {
      debugPrint("Failed to get transfer job id: $e");
    }
    // Finally increase the count if on the web or if failed to get the id.
    _count++;
    return _count;
  }
}

typedef GetSessionID = SessionID Function();
typedef GetDialogManager = OverlayDialogManager? Function();
typedef ReadRemoteDirectory = Future<void> Function(
    SessionID sessionId, String path, bool includeHidden);

const _kRemoteReadDirTimeout = Duration(seconds: 30);
const _kRemoteSessionChangedError =
    'Remote directory read cancelled because the session changed';

class FileModel {
  final WeakReference<FFI> parent;
  // late final String sessionId;
  late final FileFetcher fileFetcher;
  late JobController jobController;

  late final FileController localController;
  late final FileController remoteController;

  late final GetSessionID getSessionID;
  late final GetDialogManager getDialogManager;
  SessionID get sessionId => getSessionID();
  late final FileDialogEventLoop evtLoop;

  FileModel(this.parent) {
    getSessionID = () => parent.target!.sessionId;
    getDialogManager = () => parent.target?.dialogManager;
    fileFetcher = FileFetcher(getSessionID);
    jobController = _createJobController();
    localController = FileController(
        isLocal: true,
        getSessionID: getSessionID,
        rootState: parent,
        jobController: jobController,
        fileFetcher: fileFetcher,
        getOtherSideDirectoryData: () => remoteController.directoryData());
    remoteController = FileController(
        isLocal: false,
        getSessionID: getSessionID,
        rootState: parent,
        jobController: jobController,
        fileFetcher: fileFetcher,
        getOtherSideDirectoryData: () => localController.directoryData());
    evtLoop = FileDialogEventLoop();
  }

  JobController _createJobController() {
    return JobController(
      getSessionID,
      getDialogManager,
      currentSessionGeneration: () => parent.target?.sessionGeneration ?? 0,
      currentRustRound: () => parent.target?.ffiModel.rustConnectionRound ?? 0,
    );
  }

  void beginNewSession() {
    final controller = _createJobController();
    jobController = controller;
    localController.jobController = controller;
    remoteController.jobController = controller;
  }

  Future<void> onReady() async {
    fileFetcher.beginRemoteSession(preserveConfirmedRound: true);
    await evtLoop.onReady();
    if (!isWeb) await localController.onReady();
    await remoteController.onReady();
  }

  /// Invalidate remote directory requests when a remote-control session
  /// starts or its connection round changes.
  void beginRemoteSession({bool resetRound = false}) {
    fileFetcher.beginRemoteSession(resetRound: resetRound);
    evtLoop.clear();
  }

  /// Invalidate remote directory requests and stop the overwrite-confirm loop
  /// when the owning remote-control session ends.
  Future<void> endRemoteSession() async {
    fileFetcher.beginRemoteSession(resetRound: true);
    evtLoop.clear();
    await evtLoop.close();
  }

  Future<void> close() async {
    await evtLoop.close();
    parent.target?.dialogManager.dismissAll();
    await localController.close();
    await remoteController.close();
  }

  Future<void> refreshAll() async {
    if (!isWeb) await localController.refresh();
    await remoteController.refresh();
  }

  void receiveFileDir(Map<String, dynamic> evt) {
    final round = int.tryParse(evt['round']?.toString() ?? '');
    if (fileFetcher.isStaleResponse(round)) return;
    if (evt['is_local'] == "false") {
      // init remote home, the remote connection will send one dir event when established. TODO opt
      remoteController.initDirAndHome(evt);
    }
    fileFetcher.tryCompleteTask(evt['value'], evt['is_local'],
        connectionRound: round);
  }

  void receiveEmptyDirs(Map<String, dynamic> evt) {
    final round = int.tryParse(evt['round']?.toString() ?? '');
    fileFetcher.tryCompleteEmptyDirsTask(
      evt['value'],
      evt['is_local'],
      connectionRound: round,
    );
  }

  // This method fixes a deadlock that occurred when the previous code directly
  // called jobController.jobError(evt) in the job_error event handler.
  //
  // The problem with directly calling jobController.jobError():
  //   1. fetchDirectoryRecursiveToRemove(jobID) registers readRecursiveTasks[jobID]
  //      and waits for completion
  //   2. If the remote has no permission (or some other errors), it returns a FileTransferError
  //   3. The error triggers job_error event, which called jobController.jobError()
  //   4. jobController.jobError() calls getJob(jobID) to find the job in jobTable
  //   5. But addDeleteDirJob() is called AFTER fetchDirectoryRecursiveToRemove(),
  //      so the job doesn't exist yet in jobTable
  //   6. Result: jobController.jobError() does nothing useful, and
  //      readRecursiveTasks[jobID] never completes, causing a 2s timeout
  //
  // Solution: Before calling jobController.jobError(), we first check if there's
  // a pending readRecursiveTasks with this ID and complete it with the error.
  void handleJobError(Map<String, dynamic> evt) {
    final id = int.tryParse(evt['id']?.toString() ?? '');
    if (id != null) {
      final err = evt['err']?.toString() ?? 'Unknown error';
      if (id == 0) {
        fileFetcher.tryCompleteRemoteTaskWithError(err);
      } else {
        fileFetcher.tryCompleteRecursiveTaskWithError(id, err);
      }
    }
    // Always call jobController.jobError(evt) to ensure all error events are processed,
    // even if the event does not have a valid job ID. This allows for generic error handling
    // or logging of unexpected errors.
    jobController.jobError(evt);
  }

  void handleJobCancelAck(Map<String, dynamic> evt) {
    jobController.handleJobCancelAck(evt);
  }

  Future<void> postOverrideFileConfirm(Map<String, dynamic> evt) async {
    final id = int.tryParse(evt['id']?.toString() ?? '');
    final target = parent.target;
    if (id == null ||
        target == null ||
        !jobController.hasTransferConflictJob(id)) {
      debugPrint("Ignore stale override confirm event: $evt");
      return;
    }
    evtLoop.pushEvent(_FileDialogEvent(
      WeakReference(this),
      FileDialogType.overwrite,
      evt,
      sessionGeneration: target.sessionGeneration,
      epoch: target.ffiModel.iosReconnectEpoch,
    ));
  }

  Future<void> overrideFileConfirm(Map<String, dynamic> evt,
      {bool? overrideConfirm,
      bool skip = false,
      int? sessionGeneration,
      int? epoch}) async {
    final id = int.tryParse(evt['id']?.toString() ?? '') ?? 0;
    final target = parent.target;
    if (id == 0 ||
        target == null ||
        !jobController.hasTransferConflictJob(id)) {
      debugPrint("Ignore override confirm for inactive job: $evt");
      return;
    }
    final expectedGeneration = sessionGeneration ?? target.sessionGeneration;
    final expectedEpoch = epoch ?? target.ffiModel.iosReconnectEpoch;
    bool isCurrent() =>
        !target.closed &&
        target.sessionGeneration == expectedGeneration &&
        target.ffiModel.iosReconnectEpoch == expectedEpoch &&
        target.ffiModel.permissions['file'] == true;
    if (!isCurrent()) {
      jobController.updateJobStatus(id, error: 'session_changed');
      return;
    }
    final fileNum = int.tryParse(evt['file_num']?.toString() ?? '') ?? 0;
    final isUpload = evt['is_upload'] == "true";
    // If `skip == true`, it means to skip this file without showing dialog.
    // Because `resp` may be null after the user operation or the last remembered operation,
    // and we should distinguish them.
    try {
      final resp = overrideConfirm ??
          (!skip
              ? await showFileConfirmDialog(translate("Overwrite"),
                  "${evt['read_path']}", true, evt['is_identical'] == "true")
              : null);
      if (!jobController.hasTransferConflictJob(id)) {
        debugPrint("Ignore override confirm result for inactive job: $evt");
        return;
      }
      if (!isCurrent()) {
        jobController.updateJobStatus(id, error: 'session_changed');
        return;
      }
      if (false == resp) {
        await jobController.cancelTransferConflictBatch(id);
      } else {
        var need_override = false;
        if (resp == null) {
          // skip
          need_override = false;
        } else {
          // overwrite
          need_override = true;
        }
        // Update the loop config.
        if (fileConfirmCheckboxRemember) {
          jobController.rememberTransferConflictBatch(id, resp);
          evtLoop.setSkip(!need_override);
        }
        await bind.sessionSetConfirmOverrideFile(
            sessionId: sessionId,
            actId: id,
            fileNum: fileNum,
            needOverride: need_override,
            remember: fileConfirmCheckboxRemember,
            isUpload: isUpload);
      }
      // Update the loop config.
      if (fileConfirmCheckboxRemember) {
        evtLoop.setOverrideConfirm(resp);
      }
    } catch (error, stack) {
      debugPrint('override confirm failed: $error\n$stack');
      jobController.updateJobStatus(id, error: 'confirm_failed');
      if (!isCurrent()) {
        return;
      }
      try {
        await bind.sessionSetConfirmOverrideFile(
            sessionId: sessionId,
            actId: id,
            fileNum: fileNum,
            needOverride: false,
            remember: false,
            isUpload: isUpload);
      } catch (_) {
        // The session may already be gone.
      }
    }
  }

  bool fileConfirmCheckboxRemember = false;

  Future<bool?> showFileConfirmDialog(
      String title, String content, bool showCheckbox, bool isIdentical) async {
    fileConfirmCheckboxRemember = false;
    return await parent.target?.dialogManager.show<bool?>(
        (setState, Function(bool? v) close, context) {
      cancel() => close(false);
      submit() => close(true);
      return CustomAlertDialog(
        title: Row(
          children: [
            const Icon(Icons.warning_rounded, color: Colors.red),
            Text(title).paddingOnly(
              left: 10,
            ),
          ],
        ),
        contentBoxConstraints:
            BoxConstraints(minHeight: 100, minWidth: 400, maxWidth: 400),
        content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(translate("This file exists, skip or overwrite this file?"),
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 5),
              Text(content),
              Offstage(
                offstage: !isIdentical,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(height: 12),
                    Text(translate("identical_file_tip"),
                        style: const TextStyle(fontWeight: FontWeight.w500))
                  ],
                ),
              ),
              showCheckbox
                  ? CheckboxListTile(
                      contentPadding: const EdgeInsets.all(0),
                      dense: true,
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(
                        translate("Do this for all conflicts"),
                      ),
                      value: fileConfirmCheckboxRemember,
                      onChanged: (v) {
                        if (v == null) return;
                        setState(() => fileConfirmCheckboxRemember = v);
                      },
                    )
                  : const SizedBox.shrink()
            ]),
        actions: [
          dialogButton(
            "Cancel",
            icon: Icon(Icons.close_rounded),
            onPressed: cancel,
            isOutline: true,
          ),
          dialogButton(
            "Skip",
            icon: Icon(Icons.navigate_next_rounded),
            onPressed: () => close(null),
            isOutline: true,
          ),
          dialogButton(
            "OK",
            icon: Icon(Icons.done_rounded),
            onPressed: submit,
          ),
        ],
        onSubmit: submit,
        onCancel: cancel,
      );
    }, useAnimation: false);
  }

  void onSelectedFiles(dynamic obj) {
    localController.selectedItems.clear();

    try {
      int handleIndex = int.parse(obj['handleIndex']);
      final file = jsonDecode(obj['file']);
      var entry = Entry.fromJson(file);
      entry.path = entry.name;
      final otherSideData = remoteController.directoryData();
      final toPath = otherSideData.directory.path;
      final isWindows = otherSideData.options.isWindows;
      final showHidden = otherSideData.options.showHidden;
      final jobID = jobController.addTransferJob(entry, false);
      jobController.registerTransferConflictBatch([jobID],
          batchId: int.tryParse(obj['batchId']?.toString() ?? ''));
      webSendLocalFiles(
        handleIndex: handleIndex,
        actId: jobID,
        path: entry.path,
        to: PathUtil.join(toPath, entry.name, isWindows),
        fileNum: 0,
        includeHidden: showHidden,
        isRemote: false,
      );
    } catch (e) {
      debugPrint("Failed to decode onSelectedFiles: $e");
    }
  }

  void sendEmptyDirs(dynamic obj) {
    late final List<dynamic> emptyDirs;
    try {
      emptyDirs = jsonDecode(obj['dirs'] as String);
    } catch (e) {
      debugPrint("Failed to decode sendEmptyDirs: $e");
    }
    final otherSideData = remoteController.directoryData();
    final toPath = otherSideData.directory.path;
    final isPeerWindows = otherSideData.options.isWindows;

    final isLocalWindows = isWindows || isWebOnWindows;
    for (var dir in emptyDirs) {
      if (isLocalWindows != isPeerWindows) {
        dir = PathUtil.convert(dir, isLocalWindows, isPeerWindows);
      }
      var peerPath = PathUtil.join(toPath, dir, isPeerWindows);
      remoteController.createDirWithRemote(peerPath, true);
    }
  }
}

class DirectoryData {
  final DirectoryOptions options;
  final FileDirectory directory;
  DirectoryData(this.directory, this.options);
}

class FileController {
  @visibleForTesting
  static bool debugForceIosManagedDeleteGuard = false;

  final bool isLocal;
  final bool iosSorting;
  final GetSessionID getSessionID;
  SessionID get sessionId => getSessionID();

  final FileFetcher fileFetcher;

  final options = DirectoryOptions().obs;
  final directory = FileDirectory().obs;

  final history = RxList<String>.empty(growable: true);
  final sortBy = SortBy.name.obs;
  final sortVersion = 0.obs;
  var sortAscending = true;
  // Incremented for each navigation; only the latest generation applies results.
  int _directoryRequestGeneration = 0;
  int _pendingDirectoryRequests = 0;
  final List<Completer<void>> _directoryRequestIdleWaiters = [];

  int get directoryRequestGeneration => _directoryRequestGeneration;

  bool get hasPendingDirectoryRequest => _pendingDirectoryRequests > 0;

  Future<void> waitForDirectoryRequestsIdle() {
    if (!hasPendingDirectoryRequest) return Future<void>.value();
    final waiter = Completer<void>();
    _directoryRequestIdleWaiters.add(waiter);
    return waiter.future;
  }

  bool isDirectoryRequestCurrent({
    required int generation,
    required String path,
    required bool mounted,
  }) {
    return mounted &&
        !hasPendingDirectoryRequest &&
        _directoryRequestGeneration == generation &&
        directory.value.path == path;
  }

  JobController jobController;
  final WeakReference<FFI> rootState;

  final DirectoryData Function() getOtherSideDirectoryData;
  late final SelectedItems selectedItems = SelectedItems(isLocal: isLocal);

  FileController(
      {required this.isLocal,
      required this.getSessionID,
      required this.rootState,
      required this.jobController,
      required this.fileFetcher,
      required this.getOtherSideDirectoryData,
      bool? iosSorting})
      : iosSorting = iosSorting ?? isIOS;

  String get homePath => options.value.home;
  void set homePath(String path) => options.value.home = path;
  OverlayDialogManager? get dialogManager => rootState.target?.dialogManager;

  bool _isPathAllowed(String candidate) {
    if (!isAndroid || !isLocal) return true;
    if (homePath.isEmpty || candidate.isEmpty) return false;
    final home = PathUtil.posixContext.normalize(homePath);
    final target = PathUtil.posixContext.normalize(candidate);
    return target == home || PathUtil.posixContext.isWithin(home, target);
  }

  String get shortPath {
    final dirPath = directory.value.path;
    if (dirPath.startsWith(homePath)) {
      var path = dirPath.replaceFirst(homePath, "");
      if (path.isEmpty) return "";
      if (path[0] == "/" || path[0] == "\\") {
        // remove more '/' or '\'
        path = path.replaceFirst(path[0], "");
      }
      return path;
    } else {
      return dirPath.replaceFirst(homePath, "");
    }
  }

  DirectoryData directoryData() {
    return DirectoryData(directory.value, options.value);
  }

  Future<void> onReady() async {
    if (isLocal) {
      options.value.home = await bind.mainGetHomeDir();
    }
    options.value.showHidden = (await bind.sessionGetPeerOption(
            sessionId: sessionId,
            name: isLocal ? "local_show_hidden" : "remote_show_hidden"))
        .isNotEmpty;
    options.value.isWindows = isLocal
        ? isWindows
        : rootState.target?.ffiModel.pi.platform == kPeerPlatformWindows;

    await Future.delayed(Duration(milliseconds: 100));

    var savedDir = (await bind.sessionGetPeerOption(
        sessionId: sessionId, name: isLocal ? "local_dir" : "remote_dir"));
    if (savedDir.isNotEmpty && !_isPathAllowed(savedDir)) {
      savedDir = options.value.home;
      await bind.sessionPeerOption(
          sessionId: sessionId, name: "local_dir", value: savedDir);
    }
    Future<bool> tryOpenReadyDirs() async {
      final dirs = <String>{
        if (directory.value.path.isNotEmpty) directory.value.path,
        if (savedDir.isNotEmpty) savedDir,
        options.value.home,
      };
      for (final dir in dirs) {
        if (await _openDirectoryPath(dir, isBack: true)) {
          return true;
        }
      }
      return false;
    }

    var opened = await tryOpenReadyDirs();

    await Future.delayed(Duration(seconds: 1));

    if (!opened) {
      // The peer may become ready during the reconnect delay, so retry the
      // same candidates instead of only retrying the default home directory.
      await tryOpenReadyDirs();
    }
  }

  Future<void> close() async {
    // save config
    Map<String, String> msgMap = {};
    msgMap[isLocal ? "local_dir" : "remote_dir"] = directory.value.path;
    msgMap[isLocal ? "local_show_hidden" : "remote_show_hidden"] =
        options.value.showHidden ? "Y" : "";
    for (final msg in msgMap.entries) {
      await bind.sessionPeerOption(
          sessionId: sessionId, name: msg.key, value: msg.value);
    }
    directory.value.clear();
    options.value.clear();
  }

  void toggleShowHidden({bool? showHidden}) {
    options.value.showHidden = showHidden ?? !options.value.showHidden;
    refresh();
  }

  void changeSortStyle(SortBy sort, {bool? isLocal, bool ascending = true}) {
    sortBy.value = sort;
    sortAscending = ascending;
    sortVersion.value++;
    directory.update((dir) {
      dir?.changeSortStyle(
        sort,
        ascending: ascending,
        iosGrouping: iosSorting,
      );
    });
  }

  void invalidateDirectoryRequests() {
    _directoryRequestGeneration++;
  }

  Future<bool> refresh() async {
    // "." can be both a refresh command and a real remote directory path.
    // Refresh must bypass openDirectory's command dispatch to avoid recursion.
    return await _openDirectoryPath(directory.value.path, isBack: true);
  }

  Future<bool> openDirectory(String path, {bool isBack = false}) async {
    if (!isBack && path == ".") {
      return await refresh();
    }
    if (!isBack && path == "..") {
      return await _goToParentDirectory(isBack: isBack);
    }
    return await _openDirectoryPath(path, isBack: isBack);
  }

  Future<bool> _openDirectoryPath(String path, {bool isBack = false}) async {
    if (!_isPathAllowed(path)) {
      return false;
    }
    if (!isBack) {
      pushHistory();
    }
    final showHidden = options.value.showHidden;
    final isWindows = options.value.isWindows;
    // process /C:\ -> C:\ on Windows
    if (isWindows && path.length > 1 && path[0] == '/') {
      path = path.substring(1);
      if (path[path.length - 1] != '\\') {
        path = "$path\\";
      }
    }
    final requestGeneration = ++_directoryRequestGeneration;
    _pendingDirectoryRequests++;
    try {
      final fd = await fileFetcher.fetchDirectory(path, isLocal, showHidden);
      if (requestGeneration != _directoryRequestGeneration) {
        return true;
      }
      fd.format(
        isWindows,
        sort: sortBy.value,
        ascending: iosSorting ? sortAscending : true,
        iosGrouping: iosSorting,
      );
      selectedItems.reconcile(fd.entries);
      directory.value = fd;
      return true;
    } catch (e) {
      if (requestGeneration != _directoryRequestGeneration) {
        return true;
      }
      debugPrint("Failed to openDirectory $path: $e");
      return false;
    } finally {
      if (_pendingDirectoryRequests > 0) {
        _pendingDirectoryRequests--;
      }
      if (_pendingDirectoryRequests == 0 &&
          _directoryRequestIdleWaiters.isNotEmpty) {
        final waiters = List<Completer<void>>.of(_directoryRequestIdleWaiters);
        _directoryRequestIdleWaiters.clear();
        for (final waiter in waiters) {
          if (!waiter.isCompleted) waiter.complete();
        }
      }
    }
  }

  void pushHistory() {
    if (history.isNotEmpty && history.last == directory.value.path) {
      return;
    }
    history.add(directory.value.path);
  }

  void goToHomeDirectory() {
    if (isLocal) {
      openDirectory(homePath);
      return;
    }
    homePath = "";
    openDirectory(homePath);
  }

  void goBack() {
    if (history.isEmpty) return;
    final path = history.removeAt(history.length - 1);
    if (path.isEmpty) return;
    if (directory.value.path == path) {
      goBack();
      return;
    }
    unawaited(_openDirectoryPath(path, isBack: true).then<void>((_) {}));
  }

  void goToParentDirectory() {
    unawaited(_goToParentDirectory().then<void>((_) {}));
  }

  Future<bool> _goToParentDirectory({bool isBack = false}) async {
    final isWindows = options.value.isWindows;
    final dirPath = directory.value.path;
    var parent = PathUtil.dirname(dirPath, isWindows);
    if (!_isPathAllowed(parent)) {
      return true;
    }
    // specially for C:\, D:\, goto '/'
    if (parent == dirPath && isWindows) {
      return await _openDirectoryPath('/', isBack: isBack);
    }
    return await _openDirectoryPath(parent, isBack: isBack);
  }

  // TODO deprecated this
  void initDirAndHome(Map<String, dynamic> evt) {
    try {
      final fd = FileDirectory.fromJson(jsonDecode(evt['value']));
      final isHomeResponse = fileFetcher.isLikelyRemoteHomeResponse(fd.path);
      fd.format(
        options.value.isWindows,
        sort: sortBy.value,
        ascending: iosSorting ? sortAscending : true,
        iosGrouping: iosSorting,
      );
      if (fd.id > 0) {
        final jobIndex = jobController.getJob(fd.id);
        if (jobIndex != -1) {
          final job = jobController.jobTable[jobIndex];
          var totalSize = 0;
          var fileCount = fd.entries.length;
          for (var element in fd.entries) {
            totalSize += element.size;
          }
          job.totalSize = totalSize;
          job.fileCount = fileCount;
          job.hasTransferEstimate = true;
          debugPrint("update receive details: ${fd.path}");
          jobController.jobTable.refresh();
        }
      } else if (options.value.home.isEmpty && isHomeResponse) {
        options.value.home = fd.path;
        debugPrint("init remote home: ${fd.path}");
        if (_directoryRequestGeneration == 0) {
          directory.value = fd;
        }
      }
    } catch (e) {
      debugPrint("initDirAndHome err=$e");
    }
  }

  /// sendFiles from current side (FileController.isLocal) to other side (SelectedItems).
  Future<void> sendFiles(
      SelectedItems items, DirectoryData otherSideData) async {
    /// ignore wrong items side status
    if (items.isLocal != isLocal) {
      return;
    }

    // alias
    final isRemoteToLocal = !isLocal;

    final toPath = otherSideData.directory.path;
    final isWindows = otherSideData.options.isWindows;
    final showHidden = otherSideData.options.showHidden;
    final transferJobs = <(Entry, int)>[];
    final transferJobIds = <int>[];
    for (var from in items.items) {
      final jobID = jobController.addTransferJob(from, isRemoteToLocal);
      transferJobs.add((from, jobID));
      transferJobIds.add(jobID);
    }
    jobController.registerTransferConflictBatch(transferJobIds);
    for (final (from, jobID) in transferJobs) {
      bind.sessionSendFiles(
          sessionId: sessionId,
          actId: jobID,
          path: from.path,
          to: PathUtil.join(toPath, from.name, isWindows),
          fileNum: 0,
          includeHidden: showHidden,
          isRemote: isRemoteToLocal,
          isDir: from.isDirectory);
      debugPrint(
          "path: ${from.path}, toPath: $toPath, to: ${PathUtil.join(toPath, from.name, isWindows)}");
    }

    if (isWeb ||
        (!isLocal &&
            versionCmp(rootState.target!.ffiModel.pi.version, '1.3.3') < 0)) {
      return;
    }

    final List<Entry> entrys = items.items.toList();
    var isRemote = isLocal == true ? true : false;

    await Future.forEach(entrys, (Entry item) async {
      if (!item.isDirectory) {
        return;
      }

      final List<String> paths = [];

      final emptyDirs =
          await fileFetcher.readEmptyDirs(item.path, isLocal, showHidden);

      if (emptyDirs.isEmpty) {
        return;
      } else {
        for (var dir in emptyDirs) {
          paths.add(dir.path);
        }
      }

      final dirs = paths.map((path) {
        return PathUtil.getOtherSidePath(directory.value.path, path,
            options.value.isWindows, toPath, isWindows);
      });

      for (var dir in dirs) {
        createDirWithRemote(dir, isRemote);
      }
    });
  }

  bool _removeCheckboxRemember = false;

  Future<bool> _canDeleteIosLocalPath(String path) async {
    if (!((isIOS || debugForceIosManagedDeleteGuard) && isLocal)) {
      return true;
    }
    final blockReason =
        await IosManagedDownloadsPathGuard.managedDeleteBlockReason([path]);
    if (blockReason != null) {
      debugPrint(blockReason);
      return false;
    }
    return true;
  }

  Future<void> removeAction(
    SelectedItems items, {
    List<Entry>? entriesSnapshot,
  }) async {
    final controller = jobController;
    _removeCheckboxRemember = false;
    if (items.isLocal != isLocal) {
      debugPrint("Failed to removeFile, wrong files");
      return;
    }
    final entriesToRemove =
        entriesSnapshot ?? items.items.toList(growable: false);
    if ((isIOS || debugForceIosManagedDeleteGuard) && isLocal) {
      final blockReason =
          await IosManagedDownloadsPathGuard.managedDeleteBlockReason(
        entriesToRemove.map((entry) => entry.path),
      );
      if (blockReason != null) {
        debugPrint(blockReason);
        return;
      }
    }
    final isWindows = options.value.isWindows;
    await Future.forEach(entriesToRemove, (Entry item) async {
      final jobID = JobController.jobID.next();
      var title = "";
      var content = "";
      late final List<Entry> entries;
      if (item.isFile) {
        title = translate("Are you sure you want to delete this file?");
        content = item.name;
        entries = [item];
      } else if (item.isDirectory) {
        title = translate("Not an empty directory");
        dialogManager?.showLoading(translate("Waiting"));
        final FileDirectory fd;
        try {
          fd = await fileFetcher.fetchDirectoryRecursiveToRemove(
              jobID, item.path, items.isLocal, true);
        } catch (e) {
          dialogManager?.dismissAll();
          final dm = dialogManager;
          if (dm != null) {
            msgBox(sessionId, 'custom-error-nook-nocancel-hasclose',
                translate("Error"), e.toString(), '', dm);
          } else {
            debugPrint("removeAction error msgbox failed: $e");
          }
          return;
        }
        if (fd.path.isEmpty) {
          fd.path = item.path;
        }
        fd.format(isWindows);
        dialogManager?.dismissAll();
        if (fd.entries.isEmpty) {
          var deleteJobId = controller.addDeleteDirJob(item, !isLocal, 0);
          final confirm = await showRemoveDialog(
              translate(
                  "Are you sure you want to delete this empty directory?"),
              item.name,
              false);
          if (confirm == true) {
            if (!await _canDeleteIosLocalPath(item.path)) {
              controller.updateJobStatus(
                deleteJobId,
                error: "cancel",
                file_num: 0,
                state: JobState.done,
              );
              return;
            }
            await sendRemoveEmptyDir(
              item.path,
              0,
              deleteJobId,
            );
          } else {
            controller.updateJobStatus(deleteJobId,
                error: "cancel", state: JobState.done);
          }
          return;
        }
        entries = fd.entries;
      } else {
        entries = [];
      }
      int deleteJobId;
      if (item.isDirectory) {
        deleteJobId =
            controller.addDeleteDirJob(item, !isLocal, entries.length);
      } else {
        deleteJobId = controller.addDeleteFileJob(item, !isLocal);
      }

      for (var i = 0; i < entries.length; i++) {
        final dirShow = item.isDirectory
            ? "${translate("Are you sure you want to delete the file of this directory?")}\n"
            : "";
        final count = entries.length > 1 ? "${i + 1}/${entries.length}" : "";
        content = "$dirShow\n\n${entries[i].path}".trim();
        final confirm = await showRemoveDialog(
          count.isEmpty ? title : "$title ($count)",
          content,
          item.isDirectory,
        );
        try {
          if (confirm == true) {
            if (!await _canDeleteIosLocalPath(entries[i].path) ||
                (item.isDirectory &&
                    !await _canDeleteIosLocalPath(item.path))) {
              controller.updateJobStatus(
                deleteJobId,
                file_num: i,
                error: "cancel",
                state: JobState.done,
              );
              return;
            }
            sendRemoveFile(entries[i].path, i, deleteJobId);
            final res = await controller.jobResultListener.start();
            // handle remove res;
            if (item.isDirectory &&
                res['file_num'] == (entries.length - 1).toString()) {
              if (await _canDeleteIosLocalPath(item.path)) {
                await sendRemoveEmptyDir(item.path, i, deleteJobId);
              }
            }
          } else {
            controller.updateJobStatus(deleteJobId,
                file_num: i, error: "cancel");
          }
          if (_removeCheckboxRemember) {
            if (confirm == true) {
              for (var j = i + 1; j < entries.length; j++) {
                if (!await _canDeleteIosLocalPath(entries[j].path)) {
                  break;
                }
                sendRemoveFile(entries[j].path, j, deleteJobId);
                final res = await controller.jobResultListener.start();
                if (item.isDirectory &&
                    res['file_num'] == (entries.length - 1).toString()) {
                  if (await _canDeleteIosLocalPath(item.path)) {
                    await sendRemoveEmptyDir(item.path, i, deleteJobId);
                  }
                }
              }
            } else {
              controller.updateJobStatus(deleteJobId,
                  error: "cancel",
                  file_num: entries.length,
                  state: JobState.done);
            }
            break;
          }
        } catch (e) {
          print("remove error: $e");
        }
      }
    });
    refresh();
  }

  Future<bool?> showRemoveDialog(
      String title, String content, bool showCheckbox) async {
    return await dialogManager?.show<bool>(
        (setState, Function(bool v) close, context) {
      cancel() => close(false);
      submit() => close(true);
      return CustomAlertDialog(
        title: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.warning_rounded, color: Colors.red),
            Expanded(
              child: Text(title).paddingOnly(
                left: 10,
              ),
            ),
          ],
        ),
        contentBoxConstraints:
            BoxConstraints(minHeight: 100, minWidth: 400, maxWidth: 400),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(content),
            Text(
              translate("This is irreversible!"),
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                color: Colors.red,
              ),
            ).paddingOnly(top: 20),
            showCheckbox
                ? CheckboxListTile(
                    contentPadding: const EdgeInsets.all(0),
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(
                      translate("Do this for all conflicts"),
                    ),
                    value: _removeCheckboxRemember,
                    onChanged: (v) {
                      if (v == null) return;
                      setState(() => _removeCheckboxRemember = v);
                    },
                  )
                : const SizedBox.shrink()
          ],
        ),
        actions: [
          dialogButton(
            "Cancel",
            icon: Icon(Icons.close_rounded),
            onPressed: cancel,
            isOutline: true,
          ),
          dialogButton(
            "OK",
            icon: Icon(Icons.done_rounded),
            onPressed: submit,
          ),
        ],
        onSubmit: submit,
        onCancel: cancel,
      );
    }, useAnimation: false);
  }

  void sendRemoveFile(String path, int fileNum, int actId) {
    bind.sessionRemoveFile(
        sessionId: sessionId,
        actId: actId,
        path: path,
        isRemote: !isLocal,
        fileNum: fileNum);
  }

  Future<void> sendRemoveEmptyDir(String path, int fileNum, int actId) async {
    history.removeWhere((element) => element.contains(path));
    await bind.sessionRemoveAllEmptyDirs(
        sessionId: sessionId, actId: actId, path: path, isRemote: !isLocal);
  }

  Future<void> createDirWithRemote(String path, bool isRemote) async {
    bind.sessionCreateDir(
        sessionId: sessionId,
        actId: JobController.jobID.next(),
        path: path,
        isRemote: isRemote);
  }

  Future<void> createDir(String path) async {
    await createDirWithRemote(path, !isLocal);
  }

  Future<void> renameAction(Entry item, bool isLocal) async {
    final textEditingController = TextEditingController(text: item.name);
    String? errorText;
    dialogManager?.show((setState, close, context) {
      textEditingController.addListener(() {
        if (errorText != null) {
          setState(() {
            errorText = null;
          });
        }
      });
      submit() async {
        final newName = textEditingController.text;
        if (newName.isEmpty || newName == item.name) {
          close();
          return;
        }
        if (directory.value.entries.any((e) => e.name == newName)) {
          setState(() {
            errorText = translate("Already exists");
          });
          return;
        }
        if (!PathUtil.validName(newName, options.value.isWindows)) {
          setState(() {
            if (item.isDirectory) {
              errorText = translate("Invalid folder name");
            } else {
              errorText = translate("Invalid file name");
            }
          });
          return;
        }
        await bind.sessionRenameFile(
            sessionId: sessionId,
            actId: JobController.jobID.next(),
            path: item.path,
            newName: newName,
            isRemote: !isLocal);
        close();
      }

      return CustomAlertDialog(
        content: Column(
          children: [
            DialogTextField(
              title: '${translate('Rename')} ${item.name}',
              controller: textEditingController,
              errorText: errorText,
            ),
          ],
        ),
        actions: [
          dialogButton(
            "Cancel",
            icon: Icon(Icons.close_rounded),
            onPressed: close,
            isOutline: true,
          ),
          dialogButton(
            "OK",
            icon: Icon(Icons.done_rounded),
            onPressed: submit,
          ),
        ],
        onSubmit: submit,
        onCancel: close,
      );
    });
  }
}

const _kOneWayFileTransferError = 'one-way-file-transfer-tip';

/// Lets an iOS transfer queue own dispatch and cancellation ordering for the
/// jobs it tracks.
abstract class IosTransferCancelCoordinator {
  bool handlesTransferCancel(int jobId);

  Future<void> cancelTransferJob(int jobId);

  /// Synchronously locks the tracked triplet for [jobId] against new
  /// dispatches and returns it so cancellation no longer looks it up by raw
  /// job id after awaiting other work.
  IosTransferCancelTarget? lockTransferCancel(int jobId);

  /// Submits cancellation for the exact triplet captured by
  /// [lockTransferCancel].
  Future<void> cancelTransferTarget(IosTransferCancelTarget target);

  /// True while a cancellation for [jobId] has not settled on a terminal
  /// event or session close.
  bool isCancelInFlightForJob(int jobId);

  /// Rust has stopped all readers/writers for [jobId] at [round].
  bool onTransferCancelAck(int jobId, int round);

  /// Whether this coordinator owns the cancel settlement of [jobId].
  bool tracksTransferCancelAck(int jobId);
}

class IosTransferCancelTarget {
  const IosTransferCancelTarget({
    required this.jobId,
    required this.sessionGeneration,
    required this.rustRound,
  });

  final int jobId;
  final int sessionGeneration;
  final int rustRound;
}

class _IosDirectoryCreateOutcome {
  const _IosDirectoryCreateOutcome.confirmed()
      : succeeded = true,
        timedOut = false,
        error = null;

  const _IosDirectoryCreateOutcome.failed(this.error)
      : succeeded = false,
        timedOut = false;

  const _IosDirectoryCreateOutcome.timedOut()
      : succeeded = false,
        timedOut = true,
        error = null;

  final bool succeeded;
  final bool timedOut;
  final String? error;
}

class _IosDirectoryCreateWaiter {
  final Completer<_IosDirectoryCreateOutcome> completer =
      Completer<_IosDirectoryCreateOutcome>();
  Timer? timer;
}

class JobController {
  @visibleForTesting
  static bool debugForceIosRestoreGuard = false;

  static final JobID jobID = JobID();
  final jobTable = List<JobProgress>.empty(growable: true).obs;
  final jobResultListener = JobResultListener<Map<String, dynamic>>();
  int _nextTransferConflictBatchId = 1;
  final Map<int, int> _transferConflictJobToBatch = {};
  int? _transferConflictRememberBatchId;
  bool? _transferConflictRememberOverrideConfirm;
  final GetSessionID getSessionID;
  final GetDialogManager getDialogManager;
  final List<IosTransferCancelCoordinator> _iosTransferCancelCoordinators = [];
  final List<void Function(int jobId)> _iosTransferTerminalListeners = [];
  bool _clearTableWhenIosTransfersSettled = false;
  SessionID get sessionId => getSessionID();
  OverlayDialogManager? get alogManager => getDialogManager();
  int _lastTimeShowMsgbox = DateTime.now().millisecondsSinceEpoch;

  JobController(
    this.getSessionID,
    this.getDialogManager, {
    int Function()? currentSessionGeneration,
    int Function()? currentRustRound,
  })  : _currentSessionGeneration = currentSessionGeneration,
        _currentRustRound = currentRustRound;

  final int Function()? _currentSessionGeneration;
  final int Function()? _currentRustRound;

  int? get currentSessionGeneration => _currentSessionGeneration?.call();

  int? get currentRustRound => _currentRustRound?.call();

  final Map<int, Future<void>> _actIdTails = {};
  final Map<String, int> _actIdPendingCancels = {};
  final Set<String> _cancelledActIds = {};
  final Map<int, _IosDirectoryCreateWaiter> _iosDirectoryCreateWaiters = {};

  Future<void> createIosRemoteDirectory(
    String path, {
    bool isRemote = true,
    Duration timeout = const Duration(seconds: 10),
    Future<void> Function(int actId)? send,
  }) async {
    final actId = jobID.next();
    final waiter = _registerIosDirectoryCreateWaiter(actId, timeout);
    Future<void> submission;
    try {
      submission = send != null
          ? send(actId)
          : bind.sessionCreateDir(
              sessionId: sessionId,
              actId: actId,
              path: path,
              isRemote: isRemote,
            );
    } catch (error) {
      _settleIosDirectoryCreateWaiter(
        actId,
        _IosDirectoryCreateOutcome.failed('提交目录创建请求失败：$error'),
      );
      submission = Future<void>.value();
    }
    unawaited(
      submission.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          _settleIosDirectoryCreateWaiter(
            actId,
            _IosDirectoryCreateOutcome.failed('提交目录创建请求失败：$error'),
          );
        },
      ),
    );
    final outcome = await waiter;
    if (outcome.timedOut) {
      throw const IosDirectoryCreateException(
        '等待远端目录创建结果超时，远端是否创建未确认',
        timedOut: true,
      );
    }
    if (!outcome.succeeded) {
      throw IosDirectoryCreateException(
        '远端创建目录失败：${outcome.error ?? '未知错误'}',
      );
    }
  }

  Future<_IosDirectoryCreateOutcome> _registerIosDirectoryCreateWaiter(
    int actId,
    Duration timeout,
  ) {
    final waiter = _IosDirectoryCreateWaiter();
    _iosDirectoryCreateWaiters[actId] = waiter;
    waiter.timer = Timer(timeout, () {
      if (!identical(_iosDirectoryCreateWaiters[actId], waiter)) return;
      _iosDirectoryCreateWaiters.remove(actId);
      if (!waiter.completer.isCompleted) {
        waiter.completer.complete(const _IosDirectoryCreateOutcome.timedOut());
      }
    });
    return waiter.completer.future;
  }

  bool _settleIosDirectoryCreateWaiter(
    int actId,
    _IosDirectoryCreateOutcome outcome,
  ) {
    final waiter = _iosDirectoryCreateWaiters.remove(actId);
    if (waiter == null) return false;
    waiter.timer?.cancel();
    if (!waiter.completer.isCompleted) {
      waiter.completer.complete(outcome);
    }
    return true;
  }

  String _actIdCancelKey(int actId, int? generation, int? round) =>
      '${generation ?? -1}:${round ?? -1}:$actId';

  bool _isLiveSessionRound(int? generation, int? round) {
    final liveGeneration = currentSessionGeneration;
    final liveRound = currentRustRound;
    if (generation != null &&
        liveGeneration != null &&
        generation != liveGeneration) {
      return false;
    }
    if (round != null && liveRound != null && round != liveRound) {
      return false;
    }
    return true;
  }

  bool _isActIdCancelRequested(int actId, int? generation, int? round) {
    final key = _actIdCancelKey(actId, generation, round);
    return _cancelledActIds.contains(key) ||
        (_actIdPendingCancels[key] ?? 0) > 0 ||
        hasIosTransferCancelInFlight(actId);
  }

  bool _isActIdCancelledNow(int actId) => _isActIdCancelRequested(
        actId,
        currentSessionGeneration,
        currentRustRound,
      );

  Future<T> _runActIdSerialized<T>(
    int actId,
    Future<T> Function() action,
  ) async {
    final previous = _actIdTails[actId] ?? Future<void>.value();
    final gate = Completer<void>();
    final tail = gate.future;
    _actIdTails[actId] = tail;
    await previous;
    try {
      return await action();
    } finally {
      gate.complete();
      if (identical(_actIdTails[actId], tail)) {
        _actIdTails.remove(actId);
      }
    }
  }

  Future<void> _submitCancelActId(int actId) => _submitCancelActIdAt(
        actId,
        currentSessionGeneration,
        currentRustRound,
      );

  Future<void> _submitCancelActIdAt(
    int actId,
    int? generation,
    int? round,
  ) async {
    final key = _actIdCancelKey(actId, generation, round);
    _cancelledActIds.add(key);
    _actIdPendingCancels[key] = (_actIdPendingCancels[key] ?? 0) + 1;
    try {
      await _runActIdSerialized(actId, () async {
        if (!_isLiveSessionRound(generation, round)) return;
        await sendSessionCancelJob(actId: actId);
      });
    } finally {
      final remaining = (_actIdPendingCancels[key] ?? 1) - 1;
      if (remaining <= 0) {
        _actIdPendingCancels.remove(key);
      } else {
        _actIdPendingCancels[key] = remaining;
      }
    }
  }

  bool hasIosTransferCancelInFlight(int jobId) {
    for (final coordinator in _iosTransferCancelCoordinators) {
      if (coordinator.isCancelInFlightForJob(jobId)) return true;
    }
    return false;
  }

  void registerIosTransferCancelCoordinator(
    IosTransferCancelCoordinator coordinator,
  ) {
    if (!_iosTransferCancelCoordinators.contains(coordinator)) {
      _iosTransferCancelCoordinators.add(coordinator);
    }
  }

  void unregisterIosTransferCancelCoordinator(
    IosTransferCancelCoordinator coordinator,
  ) {
    _iosTransferCancelCoordinators.remove(coordinator);
    _clearJobTableIfIosTransfersSettled();
  }

  void registerIosTransferTerminalListener(void Function(int jobId) listener) {
    if (!_iosTransferTerminalListeners.contains(listener)) {
      _iosTransferTerminalListeners.add(listener);
    }
  }

  void unregisterIosTransferTerminalListener(
      void Function(int jobId) listener) {
    _iosTransferTerminalListeners.remove(listener);
  }

  void _notifyIosTransferTerminal(int jobId) {
    for (final listener
        in List<void Function(int jobId)>.of(_iosTransferTerminalListeners)) {
      listener(jobId);
    }
  }

  /// Keeps [jobTable] available for protected transfers until every
  /// registered coordinator has settled and unregistered, then clears it.
  void clearAfterIosTransferSettlement() {
    _clearTableWhenIosTransfersSettled = true;
    _clearJobTableIfIosTransfersSettled();
  }

  void _clearJobTableIfIosTransfersSettled() {
    if (!_clearTableWhenIosTransfersSettled ||
        _iosTransferCancelCoordinators.isNotEmpty) {
      return;
    }
    _clearTableWhenIosTransfersSettled = false;
    clear();
  }

  IosTransferCancelCoordinator? _iosTransferCancelCoordinatorFor(int jobId) {
    for (final coordinator in _iosTransferCancelCoordinators) {
      if (coordinator.handlesTransferCancel(jobId)) return coordinator;
    }
    return null;
  }

  int getJob(int id) {
    return jobTable.indexWhere((element) => element.id == id);
  }

  void registerTransferConflictBatch(Iterable<int> jobIds, {int? batchId}) {
    final ids = jobIds.toList(growable: false);
    if (ids.isEmpty) {
      return;
    }
    batchId ??= _nextTransferConflictBatchId++;
    if (batchId >= _nextTransferConflictBatchId) {
      _nextTransferConflictBatchId = batchId + 1;
    }
    for (final jobId in ids) {
      _transferConflictJobToBatch[jobId] = batchId;
    }
  }

  int? transferConflictBatchId(int jobId) {
    return _transferConflictJobToBatch[jobId];
  }

  bool hasTransferConflictJob(int jobId) {
    return transferConflictBatchId(jobId) != null;
  }

  bool isTransferConflictRememberBatch(int? batchId) {
    return batchId != null && batchId == _transferConflictRememberBatchId;
  }

  bool? transferConflictRememberOverrideConfirm(int? batchId) {
    if (!isTransferConflictRememberBatch(batchId)) {
      return null;
    }
    return _transferConflictRememberOverrideConfirm;
  }

  void rememberTransferConflictBatch(int jobId, bool? overrideConfirm) {
    _transferConflictRememberBatchId = _transferConflictJobToBatch[jobId];
    _transferConflictRememberOverrideConfirm = overrideConfirm;
  }

  void unregisterTransferConflictJob(int jobId) {
    final batchId = _transferConflictJobToBatch.remove(jobId);
    if (batchId == null) {
      return;
    }
    if (!_transferConflictJobToBatch.containsValue(batchId)) {
      if (_transferConflictRememberBatchId == batchId) {
        _transferConflictRememberBatchId = null;
        _transferConflictRememberOverrideConfirm = null;
      }
    }
  }

  void handleJobCancelAck(Map<String, dynamic> evt) {
    if (evt['name'] != null && evt['name'] != 'job_cancel_ack') return;
    final id = int.tryParse(evt['id']?.toString() ?? '');
    final round = int.tryParse(evt['round']?.toString() ?? '');
    if (id == null || round == null) return;
    var acknowledged = false;
    var rejected = false;
    for (final coordinator in List<IosTransferCancelCoordinator>.of(
        _iosTransferCancelCoordinators)) {
      if (coordinator.onTransferCancelAck(id, round)) {
        acknowledged = true;
      } else if (coordinator.tracksTransferCancelAck(id)) {
        rejected = true;
      }
    }
    if (!acknowledged && rejected) return;
    final liveRound = currentRustRound;
    if (!acknowledged && liveRound != null && liveRound != round) return;
    if (liveRound == null &&
        !acknowledged &&
        _iosTransferCancelCoordinators.isNotEmpty) {
      return;
    }
    final jobIndex = getJob(id);
    if (jobIndex >= 0) {
      final job = jobTable[jobIndex];
      if (job.state != JobState.done && job.state != JobState.error) {
        job.state = JobState.done;
        job.err = 'cancel';
        job.recvJobRes = true;
        jobTable.refresh();
      }
    }
    unregisterTransferConflictJob(id);
  }

  // return jobID
  int addTransferJob(Entry from, bool isRemoteToLocal) {
    final jobID = JobController.jobID.next();
    jobTable.add(JobProgress()
      ..type = JobType.transfer
      ..fileName = path.basename(from.path)
      ..jobName = from.path
      ..totalSize = from.size
      ..state = JobState.inProgress
      ..id = jobID
      ..isRemoteToLocal = isRemoteToLocal);
    return jobID;
  }

  int addDeleteFileJob(Entry file, bool isRemote) {
    final jobID = JobController.jobID.next();
    jobTable.add(JobProgress()
      ..type = JobType.deleteFile
      ..fileName = path.basename(file.path)
      ..jobName = file.path
      ..totalSize = file.size
      ..state = JobState.none
      ..id = jobID
      ..isRemoteToLocal = isRemote);
    return jobID;
  }

  int addDeleteDirJob(Entry file, bool isRemote, int fileCount) {
    final jobID = JobController.jobID.next();
    jobTable.add(JobProgress()
      ..type = JobType.deleteDir
      ..fileName = path.basename(file.path)
      ..jobName = file.path
      ..fileCount = fileCount
      ..totalSize = file.size
      ..state = JobState.none
      ..id = jobID
      ..isRemoteToLocal = isRemote);
    return jobID;
  }

  void tryUpdateJobProgress(Map<String, dynamic> evt) {
    try {
      int id = int.parse(evt['id']);
      // id = index + 1
      final jobIndex = getJob(id);
      if (jobIndex >= 0 && jobTable.length > jobIndex) {
        final job = jobTable[jobIndex];
        job.fileNum = int.parse(evt['file_num']);
        job.speed = double.parse(evt['speed']);
        job.finishedSize = int.parse(evt['finished_size']);
        job.recvJobRes = true;
        jobTable.refresh();
      }
    } catch (e) {
      debugPrint("Failed to tryUpdateJobProgress, evt: ${evt.toString()}");
    }
  }

  Future<bool> jobDone(Map<String, dynamic> evt) async {
    if (jobResultListener.isListening) {
      jobResultListener.complete(evt);
      // return;
    }
    int id = -1;
    int? fileNum = 0;
    double? speed = 0;
    try {
      id = int.parse(evt['id']);
    } catch (_) {}
    if (id >= 0) {
      _settleIosDirectoryCreateWaiter(
        id,
        const _IosDirectoryCreateOutcome.confirmed(),
      );
    }
    final jobIndex = getJob(id);
    if (jobIndex == -1) {
      unregisterTransferConflictJob(id);
      _notifyIosTransferTerminal(id);
      return true;
    }
    final job = jobTable[jobIndex];
    job.recvJobRes = true;
    if (job.type == JobType.deleteFile) {
      job.state = JobState.done;
    } else if (job.type == JobType.deleteDir) {
      try {
        fileNum = int.tryParse(evt['file_num']);
      } catch (_) {}
      if (fileNum != null) {
        if (fileNum < job.fileNum) return true; // file_num can be 0 at last
        job.fileNum = fileNum;
        if (fileNum >= job.fileCount - 1) {
          job.state = JobState.done;
        }
      }
    } else {
      try {
        fileNum = int.tryParse(evt['file_num']);
        speed = double.tryParse(evt['speed']);
      } catch (_) {}
      if (fileNum != null) job.fileNum = fileNum;
      if (speed != null) job.speed = speed;
      job.state = JobState.done;
    }
    jobTable.refresh();
    if (job.state == JobState.done || job.state == JobState.error) {
      unregisterTransferConflictJob(id);
    }
    if (job.type == JobType.transfer && job.state == JobState.done) {
      _notifyIosTransferTerminal(id);
    }
    if (job.type == JobType.deleteDir) {
      return job.state == JobState.done;
    } else {
      return true;
    }
  }

  void jobError(Map<String, dynamic> evt) {
    final err = evt['err'].toString();
    final id = int.tryParse(evt['id']?.toString() ?? '');
    if (id == null) {
      debugPrint("Ignore job error with invalid id: $evt");
      return;
    }
    _settleIosDirectoryCreateWaiter(
      id,
      _IosDirectoryCreateOutcome.failed(err),
    );
    int jobIndex = getJob(id);
    if (jobIndex != -1) {
      final job = jobTable[jobIndex];
      if (job.state == JobState.done && job.err == "cancel") return;
      job.state = JobState.error;
      job.err = err;
      job.recvJobRes = true;
      if (job.type == JobType.transfer) {
        int? fileNum = int.tryParse(evt['file_num']);
        if (fileNum != null) job.fileNum = fileNum;
        if (err == "skipped") {
          job.state = JobState.done;
          job.finishedSize = job.totalSize;
        }
      } else if (job.type == JobType.deleteDir) {
        if (jobResultListener.isListening) {
          jobResultListener.complete(evt);
        }
        int? fileNum = int.tryParse(evt['file_num']);
        if (fileNum != null) job.fileNum = fileNum;
      } else if (job.type == JobType.deleteFile) {
        if (jobResultListener.isListening) {
          jobResultListener.complete(evt);
        }
      }
      jobTable.refresh();
      if (job.state == JobState.done || job.state == JobState.error) {
        unregisterTransferConflictJob(job.id);
      }
      if (job.type == JobType.transfer &&
          (job.state == JobState.done || job.state == JobState.error)) {
        _notifyIosTransferTerminal(job.id);
      }
    } else {
      unregisterTransferConflictJob(id);
      _notifyIosTransferTerminal(id);
    }
    if (err == _kOneWayFileTransferError) {
      if (DateTime.now().millisecondsSinceEpoch - _lastTimeShowMsgbox > 3000) {
        final dm = alogManager;
        if (dm != null) {
          _lastTimeShowMsgbox = DateTime.now().millisecondsSinceEpoch;
          msgBox(sessionId, 'custom-nocancel', 'Error', err, '', dm);
        }
      }
    }
    debugPrint("jobError $evt");
  }

  void updateJobStatus(int id,
      {int? file_num, String? error, JobState? state}) {
    final jobIndex = getJob(id);
    if (jobIndex < 0) return;
    final job = jobTable[jobIndex];
    job.recvJobRes = true;
    if (file_num != null) {
      job.fileNum = file_num;
    }
    if (error != null) {
      job.err = error;
      job.state = JobState.error;
    }
    if (state != null) {
      job.state = state;
    }
    if (job.type == JobType.deleteFile && error == null) {
      job.state = JobState.done;
    }
    jobTable.refresh();
  }

  Future<void> cancelJob(int id) async {
    unregisterTransferConflictJob(id);
    await _submitCancelActId(id);
  }

  /// Submits a cancellation request without synthesizing a terminal state in
  /// [jobTable]. Callers settle on the real job event or session close.
  Future<void> requestCancelJob(int id) async {
    unregisterTransferConflictJob(id);
    await _submitCancelActId(id);
  }

  Future<void> cancelJobById(int id) async {
    final jobIndex = getJob(id);
    unregisterTransferConflictJob(id);
    if (jobIndex >= 0) {
      final job = jobTable[jobIndex];
      if (job.state != JobState.done) {
        job.state = JobState.done;
        job.err = "cancel";
        job.recvJobRes = true;
        jobTable.refresh();
      }
    }
    await _submitCancelActId(id);
  }

  Future<void> cancelTransferConflictBatch(int jobId) async {
    final generation = currentSessionGeneration;
    final round = currentRustRound;
    final batchId = _transferConflictJobToBatch[jobId];
    final batchJobIds = batchId == null ? [jobId] : <int>[];
    if (batchId != null) {
      for (final entry in _transferConflictJobToBatch.entries) {
        if (entry.value == batchId) {
          batchJobIds.add(entry.key);
        }
      }
      for (final id in batchJobIds) {
        unregisterTransferConflictJob(id);
      }
    }

    // Lock every job in the batch before the first await so a queued job
    // cannot enter sessionSendFiles while an earlier job is still waiting.
    final cancels = <Future<void> Function()>[];
    for (final id in batchJobIds) {
      final coordinator = _iosTransferCancelCoordinatorFor(id);
      if (coordinator != null) {
        final target = coordinator.lockTransferCancel(id);
        if (target != null) {
          cancels.add(() => coordinator.cancelTransferTarget(target));
        }
        continue;
      }
      final jobIndex = getJob(id);
      if (jobIndex >= 0) {
        final job = jobTable[jobIndex];
        if (job.state != JobState.done) {
          job.state = JobState.done;
          job.err = "cancel";
          job.recvJobRes = true;
        }
      }
      cancels.add(
        () => _submitCancelActIdAt(id, generation, round),
      );
    }
    jobTable.refresh();
    for (final cancel in cancels) {
      try {
        await cancel();
      } catch (e) {
        debugPrint("Failed to cancel transfer job in conflict batch: $e");
      }
    }
  }

  Future<void> loadLastJob(Map<String, dynamic> evt) async {
    debugPrint("load last job: $evt");
    Map<String, dynamic> jobDetail = json.decode(evt['value']);
    String remote = jobDetail['remote'];
    String to = jobDetail['to'];
    bool showHidden = jobDetail['show_hidden'];
    int fileNum = jobDetail['file_num'];
    bool isRemote = jobDetail['is_remote'];
    bool isAutoStart = jobDetail['auto_start'] == true;
    int currJobId = -1;
    if (isAutoStart) {
      // Ensure jobDetail['id'] exists and is an int
      if (jobDetail.containsKey('id') &&
          jobDetail['id'] != null &&
          jobDetail['id'] is int) {
        currJobId = jobDetail['id'];
      }
    }
    if (currJobId < 0) {
      // If id is missing or invalid, disable auto-start and assign a new job id
      isAutoStart = false;
      currJobId = JobController.jobID.next();
    }

    final guardedIosRestore = isRemote && (isIOS || debugForceIosRestoreGuard);
    String? restoreStagingRoot;
    if (guardedIosRestore) {
      String? blockReason;
      try {
        final support = await getApplicationSupportDirectory();
        restoreStagingRoot =
            path.join(support.path, 'RustDeskTransferStaging', 'downloads');
        if (!IosDownloadJobRegistry.canRestore(
          jobId: currJobId,
          destinationPath: to,
          stagingRootPath: restoreStagingRoot,
          sessionId: sessionId,
          sessionToken: this,
        )) {
          blockReason = '已阻止恢复不安全的下载任务：目标不在受控私有暂存与发布队列中，不会写入公开下载目录。';
        }
      } catch (error) {
        blockReason = '无法确认受控私有暂存位置，已阻止恢复下载任务：$error';
      }
      if (blockReason != null) {
        debugPrint(blockReason);
        final dm = alogManager;
        if (dm != null) {
          msgBox(sessionId, 'custom-error-nook-nocancel-hasclose',
              translate('Error'), blockReason, '', dm);
        }
        return;
      }
    }

    if (_isActIdCancelledNow(currJobId)) {
      debugPrint('Skip restoring job $currJobId: cancel still in flight');
      return;
    }

    if (!isAutoStart) {
      if (!(isDesktop || isWebDesktop)) {
        // Don't add to job table if not auto start on mobile.
        // Because mobile does not support job list view now.
        return;
      }

      // Add to job table if not auto start on desktop.
      String fileName = path.basename(isRemote ? remote : to);
      final jobProgress = JobProgress()
        ..type = JobType.transfer
        ..fileName = fileName
        ..jobName = isRemote ? remote : to
        ..id = currJobId
        ..isRemoteToLocal = isRemote
        ..fileNum = fileNum
        ..remote = remote
        ..to = to
        ..showHidden = showHidden
        ..state = JobState.paused;
      jobTable.add(jobProgress);
    }
    registerTransferConflictBatch([currJobId]);
    if (_isActIdCancelledNow(currJobId)) {
      debugPrint('Skip adding job $currJobId: cancel still in flight');
      unregisterTransferConflictJob(currJobId);
      return;
    }
    await restoreAddJob(
      isRemote: isRemote,
      includeHidden: showHidden,
      actId: currJobId,
      path: isRemote ? remote : to,
      to: isRemote ? to : remote,
      fileNum: fileNum,
    );

    if (isAutoStart) {
      if (guardedIosRestore &&
          (restoreStagingRoot == null ||
              !IosDownloadJobRegistry.canRestore(
                jobId: currJobId,
                destinationPath: to,
                stagingRootPath: restoreStagingRoot,
                sessionId: sessionId,
                sessionToken: this,
              ))) {
        debugPrint('已取消恢复下载任务：队列已销毁或登记已注销');
        unregisterTransferConflictJob(currJobId);
        try {
          await restoreCancelJob(actId: currJobId);
        } catch (e) {
          debugPrint(
              'Failed to cancel unregistered restore job $currJobId: $e');
        }
        return;
      }
      if (_isActIdCancelledNow(currJobId)) {
        debugPrint('Skip resuming job $currJobId: cancel still in flight');
        unregisterTransferConflictJob(currJobId);
        return;
      }
      await restoreResumeJob(actId: currJobId, isRemote: isRemote);
    }
  }

  Future<void> restoreAddJob({
    required bool isRemote,
    required bool includeHidden,
    required int actId,
    required String path,
    required String to,
    required int fileNum,
  }) {
    final generation = currentSessionGeneration;
    final round = currentRustRound;
    return _runActIdSerialized(actId, () async {
      if (!_isLiveSessionRound(generation, round) ||
          _isActIdCancelRequested(actId, generation, round)) {
        return;
      }
      await sendRestoreAddJob(
        isRemote: isRemote,
        includeHidden: includeHidden,
        actId: actId,
        path: path,
        to: to,
        fileNum: fileNum,
      );
    });
  }

  @protected
  Future<void> sendRestoreAddJob({
    required bool isRemote,
    required bool includeHidden,
    required int actId,
    required String path,
    required String to,
    required int fileNum,
  }) {
    return bind.sessionAddJob(
      sessionId: sessionId,
      isRemote: isRemote,
      includeHidden: includeHidden,
      actId: actId,
      path: path,
      to: to,
      fileNum: fileNum,
    );
  }

  Future<void> restoreResumeJob({
    required int actId,
    required bool isRemote,
  }) {
    final generation = currentSessionGeneration;
    final round = currentRustRound;
    return _runActIdSerialized(actId, () async {
      if (!_isLiveSessionRound(generation, round) ||
          _isActIdCancelRequested(actId, generation, round)) {
        return;
      }
      await sendRestoreResumeJob(actId: actId, isRemote: isRemote);
    });
  }

  @protected
  Future<void> sendRestoreResumeJob({
    required int actId,
    required bool isRemote,
  }) {
    return bind.sessionResumeJob(
      sessionId: sessionId,
      actId: actId,
      isRemote: isRemote,
    );
  }

  Future<void> restoreCancelJob({required int actId}) {
    return _submitCancelActId(actId);
  }

  @protected
  Future<void> sendSessionCancelJob({required int actId}) {
    return bind.sessionCancelJob(sessionId: sessionId, actId: actId);
  }

  void resumeJob(int jobId) {
    final jobIndex = getJob(jobId);
    if (jobIndex != -1) {
      final job = jobTable[jobIndex];
      bind.sessionResumeJob(
          sessionId: sessionId, actId: job.id, isRemote: job.isRemoteToLocal);
      job.state = JobState.inProgress;
      jobTable.refresh();
    } else {
      debugPrint("jobId $jobId is not exists");
    }
  }

  void updateFolderFiles(Map<String, dynamic> evt) {
    // ret: "{\"id\":1,\"num_entries\":12,\"total_size\":1264822.0}"
    Map<String, dynamic> info = json.decode(evt['info']);
    int id = info['id'];
    int num_entries = info['num_entries'];
    double total_size = info['total_size'];
    final jobIndex = getJob(id);
    if (jobIndex != -1) {
      final job = jobTable[jobIndex];
      job.fileCount = num_entries;
      job.totalSize = total_size.toInt();
      job.hasTransferEstimate = true;
      jobTable.refresh();
    }
    debugPrint("update folder files: $info");
  }

  void clear() {
    jobTable.clear();
    _transferConflictJobToBatch.clear();
    _transferConflictRememberBatchId = null;
    _transferConflictRememberOverrideConfirm = null;
    _cancelledActIds.clear();
    _actIdPendingCancels.clear();
    for (final actId in _iosDirectoryCreateWaiters.keys.toList()) {
      _settleIosDirectoryCreateWaiter(
        actId,
        const _IosDirectoryCreateOutcome.failed('会话已结束'),
      );
    }
    jobResultListener.clear();
  }
}

class JobResultListener<T> {
  Completer<T>? _completer;
  Timer? _timer;
  final int _timeoutSecond = 5;

  bool get isListening => _completer != null;

  clear() {
    if (_completer != null) {
      _timer?.cancel();
      _timer = null;
      _completer!.completeError("Cancel manually");
      _completer = null;
      return;
    }
  }

  Future<T> start() {
    if (_completer != null) return Future.error("Already start listen");
    _completer = Completer();
    _timer = Timer(Duration(seconds: _timeoutSecond), () {
      if (!_completer!.isCompleted) {
        _completer!.completeError("Time out");
      }
      _completer = null;
    });
    return _completer!.future;
  }

  complete(T res) {
    if (_completer != null) {
      _timer?.cancel();
      _timer = null;
      _completer!.complete(res);
      _completer = null;
      return;
    }
  }
}

class _RemoteReadTask {
  final bool includeHidden;
  final int round;
  final int connectionRound;
  final Completer<FileDirectory> completer = Completer<FileDirectory>();
  final Completer<void> released = Completer<void>();
  late final Timer timer;

  _RemoteReadTask(this.includeHidden, this.round, this.connectionRound);
}

class _RemoteEmptyDirsTask {
  final bool includeHidden;
  final int round;
  final int connectionRound;
  final bool awaitingConnectionRound;
  final Completer<List<FileDirectory>> completer =
      Completer<List<FileDirectory>>();
  final Completer<void> released = Completer<void>();
  Timer? timer;
  bool awaitingLateResponse = false;

  _RemoteEmptyDirsTask(
    this.includeHidden,
    this.round,
    this.connectionRound,
    this.awaitingConnectionRound,
  );
}

class RemoteHomeRead {
  const RemoteHomeRead({
    required this.home,
    required this.current,
    this.downloadsPath = '',
  });

  final FileDirectory home;
  final FileDirectory current;
  final String downloadsPath;
}

class FileFetcher {
  // Map<String,Completer<FileDirectory>> localTasks = {}; // now we only use read local dir sync
  final Map<String, _RemoteReadTask> _remoteReadTasks = {};
  final Map<String, _RemoteEmptyDirsTask> _remoteEmptyDirsTasks = {};
  Map<int, Completer<FileDirectory>> readRecursiveTasks = {};
  int _remoteSessionGeneration = 0;
  int _connectionRound = 0;
  bool _connectionRoundConfirmed = false;

  final GetSessionID getSessionID;
  final ReadRemoteDirectory _readRemoteDirectory;
  late final Future<void> Function(String path, bool includeHidden)
      _sendRemoteReadEmptyDirs;
  final Duration _remoteEmptyDirsTimeout;
  SessionID get sessionId => getSessionID();

  FileFetcher(
    this.getSessionID, {
    ReadRemoteDirectory? readRemoteDirectory,
    Future<void> Function(String path, bool includeHidden)?
        sendRemoteReadEmptyDirs,
    Duration remoteEmptyDirsTimeout = const Duration(seconds: 2),
  })  : _readRemoteDirectory = readRemoteDirectory ??
            ((sessionId, path, includeHidden) => bind.sessionReadRemoteDir(
                sessionId: sessionId,
                path: path,
                includeHidden: includeHidden)),
        _remoteEmptyDirsTimeout = remoteEmptyDirsTimeout {
    _sendRemoteReadEmptyDirs = sendRemoteReadEmptyDirs ??
        ((path, includeHidden) => bind.sessionReadRemoteEmptyDirsRecursiveSync(
              sessionId: sessionId,
              path: path,
              includeHidden: includeHidden,
            ));
  }

  bool hasPendingRemoteRead(String path) => _remoteReadTasks.containsKey(path);

  bool isLikelyRemoteHomeResponse(String path) =>
      _remoteReadTasks.isEmpty ||
      (_remoteReadTasks.length == 1 &&
          hasPendingRemoteRead("") &&
          !hasPendingRemoteRead(path));

  void beginRemoteSession({
    bool resetRound = false,
    bool preserveConfirmedRound = false,
  }) {
    _remoteSessionGeneration++;
    if (resetRound) {
      _connectionRound = 0;
      _connectionRoundConfirmed = false;
    } else if (!preserveConfirmedRound) {
      _connectionRoundConfirmed = false;
    }
    final pendingTasks = _remoteReadTasks.entries.toList(growable: false);
    for (final entry in pendingTasks) {
      final task = entry.value;
      if (!_removeRemoteReadTask(entry.key, task)) continue;
      task.completer.completeError(StateError(_kRemoteSessionChangedError));
    }
    final pendingEmptyDirs =
        _remoteEmptyDirsTasks.entries.toList(growable: false);
    for (final entry in pendingEmptyDirs) {
      final task = entry.value;
      if (!_removeRemoteEmptyDirsTask(entry.key, task)) continue;
      if (!task.completer.isCompleted) {
        task.completer.completeError(StateError(_kRemoteSessionChangedError));
      }
    }
  }

  void setConnectionRound(int round) {
    if (round <= 0) return;
    _connectionRound = round;
    _connectionRoundConfirmed = true;
    final lateTasks = _remoteEmptyDirsTasks.entries
        .where((entry) =>
            entry.value.awaitingLateResponse &&
            entry.value.connectionRound != round)
        .toList(growable: false);
    for (final entry in lateTasks) {
      _removeRemoteEmptyDirsTask(entry.key, entry.value);
    }
  }

  bool isStaleResponse(int? round) =>
      round != null && _connectionRound > 0 && round != _connectionRound;

  _RemoteReadTask _registerRemoteReadTask(String path, bool includeHidden) {
    if (hasPendingRemoteRead(path)) {
      throw "Failed to registerReadTask, already have same read job";
    }
    final task = _RemoteReadTask(
        includeHidden, _remoteSessionGeneration, _connectionRound);
    _remoteReadTasks[path] = task;
    task.timer = Timer(_kRemoteReadDirTimeout, () {
      if (!_removeRemoteReadTask(path, task)) return;
      task.completer.completeError("Failed to read dir, timeout");
    });
    return task;
  }

  bool _removeRemoteReadTask(String path, _RemoteReadTask task) {
    if (!identical(_remoteReadTasks[path], task)) return false;
    _remoteReadTasks.remove(path);
    task.timer.cancel();
    task.released.complete();
    return true;
  }

  bool _completeRemoteReadTask(
      String path, FileDirectory directory, int? connectionRound) {
    final task = _remoteReadTasks[path];
    if (task == null ||
        task.round != _remoteSessionGeneration ||
        (connectionRound != null &&
            task.connectionRound > 0 &&
            task.connectionRound != connectionRound) ||
        !_removeRemoteReadTask(path, task)) {
      return false;
    }
    task.completer.complete(directory);
    return true;
  }

  Future<List<FileDirectory>> registerReadEmptyDirsTask(
    bool isLocal,
    String path, {
    bool includeHidden = false,
  }) {
    return _registerRemoteEmptyDirsTask(path, includeHidden);
  }

  Future<List<FileDirectory>> _registerRemoteEmptyDirsTask(
    String path,
    bool includeHidden,
  ) {
    if (_remoteEmptyDirsTasks.containsKey(path)) {
      throw "Failed to registerReadEmptyDirsTask, already have same read job";
    }
    final task = _RemoteEmptyDirsTask(
      includeHidden,
      _remoteSessionGeneration,
      _connectionRound,
      !_connectionRoundConfirmed,
    );
    _remoteEmptyDirsTasks[path] = task;
    task.timer = Timer(_remoteEmptyDirsTimeout, () {
      if (!identical(_remoteEmptyDirsTasks[path], task)) return;
      task.awaitingLateResponse = true;
      task.timer = null;
      if (!task.completer.isCompleted) {
        task.completer.completeError("Failed to read empty dirs, timeout");
      }
      if (!task.released.isCompleted) {
        task.released.complete();
      }
    });
    final future = task.completer.future;
    unawaited(future.then<void>((_) {}, onError: (Object _) {}));
    return future;
  }

  bool _removeRemoteEmptyDirsTask(
    String path,
    _RemoteEmptyDirsTask task,
  ) {
    if (!identical(_remoteEmptyDirsTasks[path], task)) return false;
    _remoteEmptyDirsTasks.remove(path);
    task.timer?.cancel();
    if (!task.released.isCompleted) {
      task.released.complete();
    }
    return true;
  }

  Future<FileDirectory> registerReadRecursiveTask(int actID) {
    final tasks = readRecursiveTasks;
    if (tasks.containsKey(actID)) {
      throw "Failed to registerRemoveTask, already have same ReadRecursive job";
    }
    final c = Completer<FileDirectory>();
    tasks[actID] = c;

    Timer(Duration(seconds: 2), () {
      tasks.remove(actID);
      if (c.isCompleted) return;
      c.completeError("Failed to read dir, timeout");
    });
    return c.future;
  }

  tryCompleteEmptyDirsTask(
    String? msg,
    String? isLocalStr, {
    int? connectionRound,
  }) {
    if (msg == null || isLocalStr == null) return;
    try {
      final map = jsonDecode(msg);
      final String path = map["path"];
      final task = _remoteEmptyDirsTasks[path];
      if (task == null) return;
      if (task.round != _remoteSessionGeneration) {
        _removeRemoteEmptyDirsTask(path, task);
        return;
      }
      if (connectionRound == null ||
          !_connectionRoundConfirmed ||
          connectionRound != _connectionRound ||
          (task.connectionRound != connectionRound &&
              !task.awaitingConnectionRound)) {
        return;
      }
      if (task.awaitingLateResponse) {
        _removeRemoteEmptyDirsTask(path, task);
        return;
      }
      final List<dynamic> fdJsons = map["empty_dirs"];
      final List<FileDirectory> fds =
          fdJsons.map((fdJson) => FileDirectory.fromJson(fdJson)).toList();
      if (!_removeRemoteEmptyDirsTask(path, task)) return;
      if (!task.completer.isCompleted) {
        task.completer.complete(fds);
      }
    } catch (e) {
      debugPrint("tryCompleteJob err: $e");
    }
  }

  tryCompleteTask(String? msg, String? isLocalStr, {int? connectionRound}) {
    if (msg == null || isLocalStr == null) return;
    try {
      final fd = FileDirectory.fromJson(jsonDecode(msg));
      if (fd.id > 0) {
        // fd.id > 0 is result for read recursive
        final completer = readRecursiveTasks.remove(fd.id);
        completer?.complete(fd);
        return;
      }
      if (isLocalStr == "false" && fd.path.isNotEmpty) {
        if (_completeRemoteReadTask(fd.path, fd, connectionRound)) {
          return;
        }
        // A Home request uses an empty path but returns its resolved path.
        if (isLikelyRemoteHomeResponse(fd.path)) {
          _completeRemoteReadTask("", fd, connectionRound);
        }
      }
    } catch (e) {
      debugPrint("tryCompleteJob err: $e");
    }
  }

  bool tryCompleteRemoteTaskWithError(String error) {
    if (_remoteReadTasks.length != 1) return false;
    final entry = _remoteReadTasks.entries.single;
    final task = entry.value;
    if (!_removeRemoteReadTask(entry.key, task)) return false;
    task.completer.completeError(error);
    return true;
  }

  // Complete a pending recursive read task with an error.
  // See FileModel.handleJobError() for why this is necessary.
  void tryCompleteRecursiveTaskWithError(int id, String error) {
    final completer = readRecursiveTasks.remove(id);
    if (completer != null && !completer.isCompleted) {
      completer.completeError(error);
    }
  }

  Future<List<FileDirectory>> readEmptyDirs(
      String path, bool isLocal, bool showHidden) async {
    try {
      if (isLocal) {
        final res = await bind.sessionReadLocalEmptyDirsRecursiveSync(
            sessionId: sessionId, path: path, includeHidden: showHidden);

        final List<dynamic> fdJsons = jsonDecode(res);

        final List<FileDirectory> fds =
            fdJsons.map((fdJson) => FileDirectory.fromJson(fdJson)).toList();
        return fds;
      } else {
        while (true) {
          final generation = _remoteSessionGeneration;
          final pending = _remoteEmptyDirsTasks[path];
          if (pending != null) {
            if (pending.awaitingLateResponse) {
              throw StateError(
                'Remote empty directory read for $path is waiting for a late '
                'response from a timed out request',
              );
            }
            if (pending.includeHidden == showHidden) {
              return pending.completer.future;
            }
            await pending.released.future;
            if (generation != _remoteSessionGeneration) {
              throw StateError(_kRemoteSessionChangedError);
            }
            continue;
          }
          final taskFuture = _registerRemoteEmptyDirsTask(path, showHidden);
          final task = _remoteEmptyDirsTasks[path];
          if (task == null) {
            throw StateError('Failed to register remote empty dirs task');
          }
          unawaited(
            Future<void>.sync(
              () => _sendRemoteReadEmptyDirs(path, showHidden),
            ).catchError((Object error, StackTrace stackTrace) {
              if (task.awaitingLateResponse) return;
              if (_removeRemoteEmptyDirsTask(path, task) &&
                  !task.completer.isCompleted) {
                task.completer.completeError(error, stackTrace);
              }
            }),
          );
          return taskFuture;
        }
      }
    } catch (e) {
      return Future.error(e);
    }
  }

  Future<FileDirectory> fetchDirectory(
      String path, bool isLocal, bool showHidden) async {
    try {
      if (isLocal) {
        final res = await bind.sessionReadLocalDirSync(
            sessionId: sessionId, path: path, showHidden: showHidden);
        final fd = FileDirectory.fromJson(jsonDecode(res));
        return fd;
      } else {
        final remoteSessionGeneration = _remoteSessionGeneration;
        final pendingTask = _remoteReadTasks[path];
        if (pendingTask != null) {
          if (pendingTask.includeHidden == showHidden) {
            return pendingTask.completer.future;
          }
          await pendingTask.released.future;
          if (remoteSessionGeneration != _remoteSessionGeneration) {
            throw StateError(_kRemoteSessionChangedError);
          }
          return fetchDirectory(path, isLocal, showHidden);
        }
        final task = _registerRemoteReadTask(path, showHidden);
        unawaited(Future<void>.sync(
                () => _readRemoteDirectory(sessionId, path, showHidden))
            .catchError((Object error, StackTrace stackTrace) {
          if (!_removeRemoteReadTask(path, task)) return;
          task.completer.completeError(error, stackTrace);
        }));
        return task.completer.future;
      }
    } catch (e) {
      return Future.error(e);
    }
  }

  /// Read the remote home directory, preferring its Downloads folder when the
  /// home entry lists one and it can be read. The Downloads attempt belongs to
  /// this request, so a caller that still owns the latest request applies the
  /// returned directory directly instead of falling back to a stale Home.
  Future<RemoteHomeRead> fetchRemoteHome({
    bool showHidden = false,
    bool isWindows = false,
  }) async {
    final remoteSessionGeneration = _remoteSessionGeneration;
    final home = await fetchDirectory('', false, showHidden);
    if (remoteSessionGeneration != _remoteSessionGeneration) {
      throw StateError(_kRemoteSessionChangedError);
    }
    final hasDownloads = home.entries
        .any((entry) => entry.isDirectory && entry.name == 'Downloads');
    if (!hasDownloads || home.path.isEmpty) {
      return RemoteHomeRead(home: home, current: home);
    }
    final downloadsPath = PathUtil.join(home.path, 'Downloads', isWindows);
    try {
      final downloads = await fetchDirectory(downloadsPath, false, showHidden);
      if (remoteSessionGeneration != _remoteSessionGeneration) {
        throw StateError(_kRemoteSessionChangedError);
      }
      if (downloads.path.isEmpty) {
        return RemoteHomeRead(
            home: home, current: home, downloadsPath: downloadsPath);
      }
      return RemoteHomeRead(
          home: home, current: downloads, downloadsPath: downloadsPath);
    } catch (_) {
      if (remoteSessionGeneration != _remoteSessionGeneration) {
        throw StateError(_kRemoteSessionChangedError);
      }
      return RemoteHomeRead(
          home: home, current: home, downloadsPath: downloadsPath);
    }
  }

  Future<FileDirectory> fetchDirectoryRecursiveToRemove(
      int actID, String path, bool isLocal, bool showHidden) async {
    // TODO test Recursive is show hidden default?
    try {
      await bind.sessionReadDirToRemoveRecursive(
          sessionId: sessionId,
          actId: actID,
          path: path,
          isRemote: !isLocal,
          showHidden: showHidden);
      return registerReadRecursiveTask(actID);
    } catch (e) {
      return Future.error(e);
    }
  }
}

class FileDirectory {
  List<Entry> entries = [];
  int id = 0;
  String path = "";

  FileDirectory();

  FileDirectory.fromJson(Map<String, dynamic> json) {
    id = json['id'];
    path = json['path'];
    json['entries'].forEach((v) {
      entries.add(Entry.fromJson(v));
    });
  }

  // generate full path for every entry , init sort style if need.
  format(
    bool isWindows, {
    SortBy? sort,
    bool ascending = true,
    bool iosGrouping = false,
  }) {
    for (var entry in entries) {
      entry.path = PathUtil.join(path, entry.name, isWindows);
    }
    if (sort != null) {
      changeSortStyle(
        sort,
        ascending: ascending,
        iosGrouping: iosGrouping,
      );
    }
  }

  changeSortStyle(
    SortBy sort, {
    bool ascending = true,
    bool iosGrouping = false,
  }) {
    entries = iosGrouping
        ? sortIosFileItems(
            entries,
            field: _iosSortField(sort),
            ascending: ascending,
            keyOf: (entry) => IosFileSortKey(
              name: entry.name,
              path: entry.path,
              size: entry.size,
              modifiedTime: entry.modifiedTime > 0 ? entry.modifiedTime : null,
              isDirectory: entry.isDirectory,
              isDrive: entry.isDrive,
            ),
          )
        : _sortList(entries, sort, ascending);
  }

  clear() {
    entries = [];
    id = 0;
    path = "";
  }
}

class Entry {
  int entryType = 4;
  int modifiedTime = 0;
  String name = "";
  String path = "";
  int size = 0;

  Entry();

  Entry.fromJson(Map<String, dynamic> json) {
    entryType = json['entry_type'];
    modifiedTime = json['modified_time'];
    name = json['name'];
    size = json['size'];
  }

  bool get isFile => entryType > 3;

  bool get isDirectory => entryType < 3;

  bool get isDrive => entryType == 3;

  DateTime lastModified() {
    return DateTime.fromMillisecondsSinceEpoch(modifiedTime * 1000);
  }
}

enum JobState { none, inProgress, done, error, paused }

extension JobStateDisplay on JobState {
  String display() {
    switch (this) {
      case JobState.none:
        return translate("Waiting");
      case JobState.inProgress:
        return translate("Transfer file");
      case JobState.done:
        return translate("Finished");
      case JobState.error:
        return translate("Error");
      default:
        return "";
    }
  }
}

enum JobType { none, transfer, deleteFile, deleteDir }

class JobProgress {
  JobType type = JobType.none;
  JobState state = JobState.none;
  var recvJobRes = false;
  var id = 0;
  var fileNum = 0;
  var speed = 0.0;
  var finishedSize = 0;
  var totalSize = 0;
  var fileCount = 0;
  var hasTransferEstimate = false;
  // [isRemote == true] means [remote -> local]
  // var isRemote = false;
  // to-do use enum
  var isRemoteToLocal = false;
  var jobName = "";
  var fileName = "";
  var remote = "";
  var to = "";
  var showHidden = false;
  var err = "";
  int lastTransferredSize = 0;

  double get percent =>
      totalSize > 0 ? (finishedSize.toDouble() / totalSize) : 0.0;
  String get percentText => '${(percent * 100).toStringAsFixed(0)}%';

  clear() {
    type = JobType.none;
    state = JobState.none;
    recvJobRes = false;
    id = 0;
    fileNum = 0;
    speed = 0;
    finishedSize = 0;
    jobName = "";
    fileName = "";
    fileCount = 0;
    hasTransferEstimate = false;
    remote = "";
    to = "";
    err = "";
  }

  String display() {
    if (type == JobType.transfer) {
      if (state == JobState.done && err == "cancel") {
        return translate("Cancel");
      }
      if (state == JobState.done && err == "skipped") {
        return translate("Skipped");
      }
    } else if (type == JobType.deleteFile) {
      if (err == "cancel") {
        return translate("Cancel");
      }
    }

    return state.display();
  }

  String getStatus() {
    int handledFileCount = recvJobRes ? fileNum + 1 : fileNum;
    if (handledFileCount >= fileCount) {
      handledFileCount = fileCount;
    }
    if (state == JobState.done) {
      handledFileCount = fileCount;
      finishedSize = totalSize;
    }
    final filesStr = "$handledFileCount/$fileCount files";
    final sizeStr = totalSize > 0 ? readableFileSize(totalSize.toDouble()) : "";
    final sizePercentStr = totalSize > 0 && finishedSize > 0
        ? "${readableFileSize(finishedSize.toDouble())} / ${readableFileSize(totalSize.toDouble())}"
        : "";
    if (type == JobType.deleteFile) {
      return display();
    } else if (type == JobType.deleteDir) {
      var res = '';
      if (state == JobState.done || state == JobState.error) {
        res = display();
      }
      if (filesStr.isNotEmpty) {
        if (res.isNotEmpty) {
          res += " ";
        }
        res += filesStr;
      }

      if (sizeStr.isNotEmpty) {
        if (res.isNotEmpty) {
          res += ", ";
        }
        res += sizeStr;
      }
      return res;
    } else if (type == JobType.transfer) {
      var res = "";
      if (state != JobState.inProgress && state != JobState.none) {
        res += display();
      }
      if (filesStr.isNotEmpty) {
        if (res.isNotEmpty) {
          res += ", ";
        }
        res += filesStr;
      }
      if (sizeStr.isNotEmpty && state != JobState.inProgress) {
        if (res.isNotEmpty) {
          res += ", ";
        }
        res += sizeStr;
      }
      if (sizePercentStr.isNotEmpty && state == JobState.inProgress) {
        if (res.isNotEmpty) {
          res += ", ";
        }
        res += sizePercentStr;
      }
      return res;
    }
    return '';
  }
}

class _PathStat {
  final String path;
  final DateTime dateTime;

  _PathStat(this.path, this.dateTime);
}

class PathUtil {
  static final windowsContext = path.Context(style: path.Style.windows);
  static final posixContext = path.Context(style: path.Style.posix);

  static String getOtherSidePath(String mainRootPath, String mainPath,
      bool isMainWindows, String otherRootPath, bool isOtherWindows) {
    final mainPathUtil = isMainWindows ? windowsContext : posixContext;
    final relativePath = mainPathUtil.relative(mainPath, from: mainRootPath);

    final names = mainPathUtil.split(relativePath);

    final otherPathUtil = isOtherWindows ? windowsContext : posixContext;

    String path = otherRootPath;

    for (var name in names) {
      path = otherPathUtil.join(path, name);
    }

    return path;
  }

  static String join(String path1, String path2, bool isWindows) {
    final pathUtil = isWindows ? windowsContext : posixContext;
    return pathUtil.join(path1, path2);
  }

  static List<String> split(String path, bool isWindows) {
    final pathUtil = isWindows ? windowsContext : posixContext;
    return pathUtil.split(path);
  }

  static String convert(String path, bool isMainWindows, bool isOtherWindows) {
    final mainPathUtil = isMainWindows ? windowsContext : posixContext;
    final otherPathUtil = isOtherWindows ? windowsContext : posixContext;
    return otherPathUtil.joinAll(mainPathUtil.split(path));
  }

  static String dirname(String path, bool isWindows) {
    final pathUtil = isWindows ? windowsContext : posixContext;
    return pathUtil.dirname(path);
  }

  static bool validName(String name, bool isWindows) {
    final unixFileNamePattern = RegExp(r'^[^/\x00]+$');
    final windowsFileNamePattern = RegExp(r'^[^<>:"/\\|?*]+$');
    final reg = isWindows ? windowsFileNamePattern : unixFileNamePattern;
    return reg.hasMatch(name);
  }
}

class DirectoryOptions {
  String home;
  bool showHidden;
  bool isWindows;

  DirectoryOptions(
      {this.home = "", this.showHidden = false, this.isWindows = false});

  clear() {
    home = "";
    showHidden = false;
    isWindows = false;
  }
}

class SelectedItems {
  final bool isLocal;
  final items = RxList<Entry>.empty(growable: true);

  SelectedItems({required this.isLocal});

  void add(Entry e) {
    if (e.isDrive) return;
    if (!items.contains(e)) {
      items.add(e);
    }
  }

  void remove(Entry e) {
    items.remove(e);
  }

  void clear() {
    items.clear();
  }

  void reconcile(List<Entry> entries) {
    if (items.isEmpty) return;
    final currentByPath = {for (final entry in entries) entry.path: entry};
    final reconciled = <Entry>[];
    for (final item in items) {
      final current = currentByPath[item.path];
      if (current != null && current.entryType == item.entryType) {
        reconciled.add(current);
      }
    }
    items
      ..clear()
      ..addAll(reconciled);
  }

  void selectAll(List<Entry> entries) {
    items.clear();
    items.addAll(entries);
  }

  static bool valid(RxList<Entry> items) {
    if (items.isNotEmpty) {
      // exclude DirDrive type
      return items.any((item) => !item.isDrive);
    }
    return false;
  }
}

IosFileSortField _iosSortField(SortBy sort) {
  switch (sort) {
    case SortBy.name:
      return IosFileSortField.name;
    case SortBy.type:
      return IosFileSortField.type;
    case SortBy.modified:
      return IosFileSortField.modified;
    case SortBy.size:
      return IosFileSortField.size;
  }
}

// edited from [https://github.com/DevsOnFlutter/file_manager/blob/c1bf7f0225b15bcb86eba602c60acd5c4da90dd8/lib/file_manager.dart#L22]
List<Entry> _sortList(List<Entry> list, SortBy sortType, bool ascending) {
  if (sortType == SortBy.name) {
    // making list of only folders.
    final dirs = list
        .where((element) => element.isDirectory || element.isDrive)
        .toList();
    // sorting folder list by name.
    dirs.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    // making list of only flies.
    final files = list.where((element) => element.isFile).toList();
    // sorting files list by name.
    files.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    // first folders will go to list (if available) then files will go to list.
    return ascending
        ? [...dirs, ...files]
        : [...dirs.reversed.toList(), ...files.reversed.toList()];
  } else if (sortType == SortBy.modified) {
    // making the list of Path & DateTime
    List<_PathStat> pathStat = [];
    for (Entry e in list) {
      pathStat.add(_PathStat(e.name, e.lastModified()));
    }

    // sort _pathStat according to date
    pathStat.sort((b, a) => a.dateTime.compareTo(b.dateTime));

    // sorting [list] according to [_pathStat]
    list.sort((a, b) => pathStat
        .indexWhere((element) => element.path == a.name)
        .compareTo(pathStat.indexWhere((element) => element.path == b.name)));
    return ascending ? list : list.reversed.toList();
  } else if (sortType == SortBy.type) {
    // making list of only folders.
    final dirs = list.where((element) => element.isDirectory).toList();

    // sorting folders by name.
    dirs.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    // making the list of files
    final files = list.where((element) => element.isFile).toList();

    // sorting files list by extension.
    files.sort((a, b) => a.name
        .toLowerCase()
        .split('.')
        .last
        .compareTo(b.name.toLowerCase().split('.').last));
    return ascending
        ? [...dirs, ...files]
        : [...dirs.reversed.toList(), ...files.reversed.toList()];
  } else if (sortType == SortBy.size) {
    // create list of path and size
    Map<String, int> sizeMap = {};
    for (Entry e in list) {
      sizeMap[e.name] = e.size;
    }

    // making list of only folders.
    final dirs = list.where((element) => element.isDirectory).toList();
    // sorting folder list by name.
    dirs.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    // making list of only flies.
    final files = list.where((element) => element.isFile).toList();

    // creating sorted list of [_sizeMapList] by size.
    final List<MapEntry<String, int>> sizeMapList = sizeMap.entries.toList();
    sizeMapList.sort((b, a) => a.value.compareTo(b.value));

    // sort [list] according to [_sizeMapList]
    files.sort((a, b) => sizeMapList
        .indexWhere((element) => element.key == a.name)
        .compareTo(sizeMapList.indexWhere((element) => element.key == b.name)));
    return ascending
        ? [...dirs, ...files]
        : [...dirs.reversed.toList(), ...files.reversed.toList()];
  }
  return [];
}

/// Define a general queue which can accepts different dialog type.
///
/// [Visibility]
/// The `_FileDialogType` and `_DialogEvent` are invisible for other models.
enum FileDialogType { overwrite, unknown }

class _FileDialogEvent extends BaseEvent<FileDialogType, Map<String, dynamic>> {
  WeakReference<FileModel> fileModel;
  final int sessionGeneration;
  final int epoch;
  bool? _overrideConfirm;
  bool _skip = false;

  _FileDialogEvent(this.fileModel, super.type, super.data,
      {required this.sessionGeneration, required this.epoch});

  void setOverrideConfirm(bool? confirm) {
    _overrideConfirm = confirm;
  }

  void setSkip(bool skip) {
    _skip = skip;
  }

  @override
  EventCallback<Map<String, dynamic>>? findCallback(FileDialogType type) {
    final model = fileModel.target;
    if (model == null) {
      return null;
    }
    switch (type) {
      case FileDialogType.overwrite:
        return (data) async {
          return await model.overrideFileConfirm(data,
              overrideConfirm: _overrideConfirm,
              skip: _skip,
              sessionGeneration: sessionGeneration,
              epoch: epoch);
        };
      default:
        debugPrint("Unknown event type: $type with $data");
        return null;
    }
  }
}

class FileDialogEventLoop
    extends BaseEventLoop<FileDialogType, Map<String, dynamic>> {
  int? _batchId;
  bool? _overrideConfirm;
  bool _skip = false;

  @override
  Future<void> onPreConsume(
      BaseEvent<FileDialogType, Map<String, dynamic>> evt) async {
    final event = evt as _FileDialogEvent;
    final model = event.fileModel.target;
    final jobId = int.tryParse(evt.data['id']?.toString() ?? '');
    final batchId = model == null || jobId == null
        ? null
        : model.jobController.transferConflictBatchId(jobId);
    final keepRemembered = model != null &&
        model.jobController.isTransferConflictRememberBatch(batchId);
    // The loop only preloads the remembered batch choice. The model updates it
    // after the user answers the current overwrite dialog.
    if (_batchId != batchId && !keepRemembered) {
      _batchId = batchId;
      _overrideConfirm = null;
      _skip = false;
    } else {
      _batchId = batchId;
    }
    if (keepRemembered) {
      _overrideConfirm =
          model.jobController.transferConflictRememberOverrideConfirm(batchId);
      _skip = _overrideConfirm == null;
    }
    event.setOverrideConfirm(_overrideConfirm);
    event.setSkip(_skip);
    debugPrint(
        "FileDialogEventLoop: consuming<jobId: ${evt.data['id']} batchId: $_batchId overrideConfirm: $_overrideConfirm, skip: $_skip>");
  }

  @override
  Future<void> onEventsClear() {
    _batchId = null;
    _overrideConfirm = null;
    _skip = false;
    return super.onEventsClear();
  }

  @override
  Future<void> onEventError(BaseEvent<FileDialogType, Map<String, dynamic>> evt,
      Object error, StackTrace stackTrace) async {
    final event = evt as _FileDialogEvent;
    final model = event.fileModel.target;
    final jobId = int.tryParse(evt.data['id']?.toString() ?? '');
    if (model != null && jobId != null) {
      model.jobController.updateJobStatus(jobId, error: 'confirm_failed');
    }
  }

  void setOverrideConfirm(bool? confirm) {
    _overrideConfirm = confirm;
  }

  void setSkip(bool skip) {
    _skip = skip;
  }
}
