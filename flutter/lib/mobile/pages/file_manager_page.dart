import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_breadcrumb/flutter_breadcrumb.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:toggle_switch/toggle_switch.dart';

import '../../common.dart';
import '../../common/widgets/dialog.dart';
import '../../consts.dart';
import '../../models/ios_directory_io.dart';
import '../../models/ios_file_sort.dart';
import '../../models/ios_file_sort_preferences.dart';
import '../../models/ios_managed_paths.dart';
import '../../models/ios_managed_refresh.dart';
import '../widgets/ios_transfer_queue.dart';

typedef _IosTransferSource = ({
  String path,
  String name,
  int size,
  bool isDirectory,
  int entryType,
});

enum IosManagedDeleteHandling { notManaged, handled, deleted }

class FileManagerPage extends StatefulWidget {
  FileManagerPage(
      {Key? key,
      required this.id,
      this.password,
      this.isSharedPassword,
      this.forceRelay,
      this.sessionToken})
      : super(key: key);
  final String id;
  final String? password;
  final bool? isSharedPassword;
  final bool? forceRelay;
  final IosMobileSessionToken? sessionToken;

  @override
  State<StatefulWidget> createState() => _FileManagerPageState();
}

enum SelectMode { local, remote, none }

extension SelectModeEq on SelectMode {
  bool eq(bool? currentIsLocal) {
    if (currentIsLocal == null) {
      return false;
    }
    if (currentIsLocal) {
      return this == SelectMode.local;
    } else {
      return this == SelectMode.remote;
    }
  }
}

extension SelectModeExt on Rx<SelectMode> {
  void toggle(bool currentIsLocal) {
    switch (value) {
      case SelectMode.local:
        value = SelectMode.none;
        break;
      case SelectMode.remote:
        value = SelectMode.none;
        break;
      case SelectMode.none:
        if (currentIsLocal) {
          value = SelectMode.local;
        } else {
          value = SelectMode.remote;
        }
        break;
    }
  }
}

class _FileManagerPageState extends State<FileManagerPage>
    with WidgetsBindingObserver {
  static const MethodChannel _iosFilesChannel =
      MethodChannel('rustdesk/ios_files');

  final model = gFFI.fileModel;
  final selectMode = SelectMode.none.obs;
  IosTransferQueue? _iosTransferQueue;
  late final JobController _jobController;

  var showLocal = true;
  bool _sessionRegistered = false;
  int _sessionGeneration = 0;
  Future<void>? _sessionTeardownFuture;
  Route<dynamic>? _ownerRoute;
  IosFileCapabilities _iosFileCapabilities = IosFileCapabilities.unavailable;
  StreamSubscription<IosManagedFileChange>? _managedFileChanges;
  StreamSubscription<FileDirectory>? _localDirectoryChanges;
  final _iosSortPreferenceRevisions = IosPageSortPreferenceRevisions();
  bool _iosReconcileInFlight = false;
  bool _iosReconcileDirty = false;
  int _iosReconcileToken = 0;
  late final IosManagedDirectoryRefreshGate _iosManagedRefreshGate =
      IosManagedDirectoryRefreshGate(
    hasPendingRequest: () => model.localController.hasPendingDirectoryRequest,
    waitForIdle: () => model.localController.waitForDirectoryRequestsIdle(),
    isManagedDirectory: () =>
        mounted &&
        _isManagedDownloadsPath(model.localController.directory.value.path),
    refresh: () {
      final controller = model.localController;
      controller.invalidateDirectoryRequests();
      return _refreshIosManagedDirectoryView();
    },
  );

  FileController get currentFileController =>
      showLocal ? model.localController : model.remoteController;
  FileDirectory get currentDir => currentFileController.directory.value;
  DirectoryOptions get currentOptions => currentFileController.options.value;
  final _uniqueKey = UniqueKey();

  IosTransferQueue get iosTransferQueue =>
      _iosTransferQueue ??= IosTransferQueue(jobController: _jobController);

  Future<T> _runAndroidDocumentPicker<T>(Future<T> Function() action) async {
    gFFI.ffiModel.beginAndroidDocumentPicker();
    try {
      return await action();
    } finally {
      gFFI.ffiModel.endAndroidDocumentPicker();
    }
  }

  Future<void> _importFiles() async {
    var imported = 0;
    var failed = false;
    final importController = currentFileController;
    final importDirectory = currentDir.path;
    final importIsWindows = currentOptions.isWindows;
    try {
      final selectedFiles = await _runAndroidDocumentPicker(() =>
          gFFI.invokeMethodWithResult<List<dynamic>>(
              AndroidChannel.kPickImportFiles));
      if (selectedFiles == null || selectedFiles.isEmpty) return;

      for (final selected in selectedFiles) {
        final uri = (selected as Map<dynamic, dynamic>)['uri'] as String?;
        final selectedName = selected['name'] as String?;
        final name = selectedName?.replaceAll('\\', '/').split('/').last;
        if (uri == null ||
            name == null ||
            !PathUtil.validName(name, importIsWindows)) {
          failed = true;
          continue;
        }
        final destination =
            PathUtil.join(importDirectory, name, importIsWindows);
        var overwrite = false;
        if (await File(destination).exists()) {
          final overwriteResult = await model.showFileConfirmDialog(
              translate('Overwrite'), destination, false, false);
          if (overwriteResult == false) break;
          if (overwriteResult != true) continue;
          overwrite = true;
        }
        try {
          final success = await gFFI.invokeMethod(AndroidChannel.kImportFile,
              {'uri': uri, 'path': destination, 'overwrite': overwrite});
          if (success == true) {
            imported++;
          } else {
            failed = true;
          }
        } catch (e) {
          failed = true;
          debugPrint('Failed to import $name: $e');
        }
      }
    } catch (e) {
      failed = true;
      debugPrint('Failed to select files for import: $e');
    }
    await importController.refresh();
    if (failed) {
      showToast(translate('Failed'));
    } else if (imported > 0) {
      showToast(translate('Successful'));
    }
  }

  Future<void> _exportFile(Entry entry) async {
    try {
      final exported = await _runAndroidDocumentPicker(() =>
          gFFI.invokeMethod(AndroidChannel.kExportFile, {'path': entry.path}));
      if (exported == true) {
        showToast(translate('Successful'));
      }
    } catch (e) {
      debugPrint('Failed to export ${entry.name}: $e');
      showToast(translate('Failed'));
    }
  }

  Future<void> _importFolder() async {
    final importController = currentFileController;
    final importDirectory = currentDir.path;
    final importIsWindows = currentOptions.isWindows;
    try {
      final picked = await _runAndroidDocumentPicker(() =>
          gFFI.invokeMethodWithResult<Map<dynamic, dynamic>>(
              AndroidChannel.kPickImportDirectory));
      if (picked == null || picked.isEmpty) return;
      final uri = picked['uri'] as String?;
      final name =
          (picked['name'] as String?)?.replaceAll('\\', '/').split('/').last;
      if (uri == null ||
          name == null ||
          name == '.' ||
          name == '..' ||
          !PathUtil.validName(name, importIsWindows)) {
        showToast(translate('Failed'));
        return;
      }
      final destination = PathUtil.join(importDirectory, name, importIsWindows);
      final destinationType = await FileSystemEntity.type(destination);
      var overwrite = false;
      if (destinationType == FileSystemEntityType.directory) {
        final overwriteResult = await model.showFileConfirmDialog(
            translate('Overwrite'), destination, false, false);
        if (overwriteResult != true) return;
        overwrite = true;
      } else if (destinationType != FileSystemEntityType.notFound) {
        showToast(translate('Failed'));
        return;
      }
      final success = await gFFI.invokeMethod(AndroidChannel.kImportDirectory,
          {'uri': uri, 'path': destination, 'overwrite': overwrite});
      if (success == true) {
        showToast(translate('Successful'));
      } else {
        showToast(translate('Failed'));
      }
    } catch (e) {
      debugPrint('Failed to import folder: $e');
      showToast(translate('Failed'));
    }
    await importController.refresh();
  }

  Future<void> _exportItems(SelectedItems items) async {
    await _exportPaths(items.items.map((e) => e.path));
  }

  Future<void> _exportLogs() async {
    final home = currentFileController.homePath;
    if (home.isEmpty) {
      showToast(translate('Failed'));
      return;
    }
    final appDir = PathUtil.join(home, appName, false);
    final paths = [
      PathUtil.join(appDir, 'Logs', false),
      PathUtil.join(appDir, 'ScreenRecord', false),
    ].where((p) => File(p).existsSync() || Directory(p).existsSync()).toList();
    if (paths.isEmpty) {
      showToast(translate('Failed'));
      return;
    }
    await _exportPaths(paths);
  }

  Future<void> _exportPaths(Iterable<String> paths) async {
    try {
      final result = await _runAndroidDocumentPicker(() => gFFI
          .invokeMethodWithResult<Map<dynamic, dynamic>>(
              AndroidChannel.kExportFiles, {'paths': paths.toList()}));
      if (result == null) return;
      final exported = result['exported'] as int? ?? 0;
      final failed = result['failed'] as int? ?? 0;
      if (failed > 0) {
        showToast(translate('Failed'));
      } else if (exported > 0) {
        showToast(translate('Successful'));
      }
    } catch (e) {
      debugPrint('Failed to export paths: $e');
      showToast(translate('Failed'));
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (isIOS) {
      unawaited(_loadIosSortPreferences());
      unawaited(_loadIosFileCapabilities());
    }
    widget.sessionToken?.attachPage();
    _sessionRegistered = gFFI.start(widget.id,
        isFileTransfer: true,
        password: widget.password,
        isSharedPassword: widget.isSharedPassword,
        forceRelay: widget.forceRelay);
    _sessionGeneration = gFFI.sessionGeneration;
    _jobController = model.jobController;
    if (!_sessionRegistered) {
      widget.sessionToken?.settleFromPage();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showToast(translate('Failed'));
        closeOwnerConnection(
          isOwnerValid: _ownsCurrentSession,
          owner: gFFI,
          id: widget.id,
        );
      });
      return;
    }
    if (isIOS) {
      _managedFileChanges =
          IosManagedFileCoordinator.shared.changes.listen((_) {
        if (!mounted) return;
        unawaited(_reconcileIosManagedDownloads());
        final controller = model.localController;
        final currentPath = controller.directory.value.path;
        if (_isManagedDownloadsPath(currentPath)) {
          _iosManagedRefreshGate.schedule();
        }
      });
      _localDirectoryChanges = model.localController.directory.listen((_) {
        unawaited(_reconcileIosManagedDownloads());
      });
      unawaited(_reconcileIosManagedDownloads());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      gFFI.dialogManager.showLoading(translate('Connecting...'),
          onCancel: () => closeOwnerConnection(
                isOwnerValid: _ownsCurrentSession,
                owner: gFFI,
                id: widget.id,
              ));
    });
    gFFI.ffiModel.updateEventListener(gFFI.sessionId, widget.id);
    WakelockManager.enable(_uniqueKey);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ownerRoute = IosSessionRouteOwner.register(context, gFFI);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _iosTransferQueue?.dispose();
    unawaited(_managedFileChanges?.cancel());
    unawaited(_localDirectoryChanges?.cancel());
    IosSessionRouteOwner.unregister(gFFI, route: _ownerRoute);
    try {
      super.dispose();
    } finally {
      _startSessionTeardown();
    }
  }

  bool _ownsCurrentSession() => gFFI.sessionGeneration == _sessionGeneration;

  bool _isManagedDownloadsPath(String path) {
    if (path.isEmpty) return false;
    return p.split(p.normalize(path)).contains('RustDeskDownloads');
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && isIOS) {
      unawaited(IosTransferQueue.cleanupExpiredUploadStaging());
      unawaited(_reconcileIosManagedDownloads());
      final controller = model.localController;
      if (_isManagedDownloadsPath(controller.directory.value.path)) {
        _iosManagedRefreshGate.schedule();
      }
    }
  }

  void _startSessionTeardown() {
    if (_sessionTeardownFuture != null) return;
    _iosTransferQueue?.onSessionClosed();
    final closingSessionId = gFFI.sessionId;
    final closingGeneration = _sessionGeneration;
    final closingJobController = _jobController;
    final registered = _sessionRegistered;
    final uniqueKey = _uniqueKey;
    final sessionToken = widget.sessionToken;
    bool ownsSession() => closingGeneration == gFFI.sessionGeneration;
    _sessionTeardownFuture = () async {
      try {
        if (registered && ownsSession()) {
          try {
            await model.close();
            closingJobController.clearAfterIosTransferSettlement();
          } catch (error, stack) {
            debugPrint('File model close failed: $error\n$stack');
          }
        }
        if (registered && ownsSession()) {
          try {
            await bind.sessionClose(sessionId: closingSessionId);
          } catch (error, stack) {
            debugPrint('File session close failed: $error\n$stack');
          }
        }
        if (registered && ownsSession()) {
          try {
            await gFFI.close(
              closeSession: false,
              generation: closingGeneration,
            );
            gFFI.dialogManager.dismissAll();
          } catch (error, stack) {
            debugPrint('File manager session close failed: $error\n$stack');
          }
        }
      } finally {
        sessionToken?.settleFromPage();
        WakelockManager.disable(uniqueKey);
      }
    }();
  }

  List<_IosTransferSource> _iosSources(Iterable<Entry> entries) {
    return entries
        .where(
          (entry) =>
              (entry.isFile || entry.isDirectory) && entry.path.isNotEmpty,
        )
        .map(
          (entry) => (
            path: entry.path,
            name: entry.name,
            size: entry.size,
            isDirectory: entry.isDirectory,
            entryType: entry.entryType,
          ),
        )
        .toList(growable: false);
  }

  SortBy _sortByForField(IosFileSortField field) {
    switch (field) {
      case IosFileSortField.name:
        return SortBy.name;
      case IosFileSortField.type:
        return SortBy.type;
      case IosFileSortField.modified:
        return SortBy.modified;
      case IosFileSortField.size:
        return SortBy.size;
    }
  }

  IosFileSortField _fieldForSortBy(SortBy sort) {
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

  Future<void> _loadIosSortPreferences() async {
    final snapshot = _iosSortPreferenceRevisions.capture();
    final preferences = await Future.wait([
      IosFileSortPreferences.shared.load(IosFileSortView.pageLocal),
      IosFileSortPreferences.shared.load(IosFileSortView.pageRemote),
    ]);
    if (!mounted) return;
    if (snapshot.isLocalCurrent(_iosSortPreferenceRevisions)) {
      model.localController.changeSortStyle(
        _sortByForField(preferences[0].field),
        ascending: preferences[0].ascending,
      );
    }
    if (snapshot.isRemoteCurrent(_iosSortPreferenceRevisions)) {
      model.remoteController.changeSortStyle(
        _sortByForField(preferences[1].field),
        ascending: preferences[1].ascending,
      );
    }
    setState(() {});
  }

  void _onIosPageSortChanged(
    bool isLocal,
    SortBy sort,
    bool ascending,
  ) {
    _iosSortPreferenceRevisions.recordChange(isLocal: isLocal);
    IosFileSortPreferences.shared
        .save(
      isLocal ? IosFileSortView.pageLocal : IosFileSortView.pageRemote,
      IosFileSortPreference(
        field: _fieldForSortBy(sort),
        ascending: ascending,
      ),
    )
        .catchError((Object error) {
      debugPrint('Failed to persist iOS file sort preference: $error');
    });
  }

  Future<void> _loadIosFileCapabilities() async {
    final capabilities = await IosFileBridge(_iosFilesChannel).capabilities();
    if (mounted) {
      setState(() => _iosFileCapabilities = capabilities);
    }
  }

  Future<bool> _refreshIosManagedDirectoryView() async {
    if (!isIOS) return true;
    final controller = model.localController;
    final localPath = controller.directory.value.path;
    if (localPath.isEmpty || !_isManagedDownloadsPath(localPath)) {
      return true;
    }
    if (controller.hasPendingDirectoryRequest) {
      _iosManagedRefreshGate.schedule();
      return false;
    }
    final generation = controller.directoryRequestGeneration;
    try {
      final downloads = await IosTransferStorage.downloadsDirectory();
      if (!controller.isDirectoryRequestCurrent(
            generation: generation,
            path: localPath,
            mounted: mounted,
          ) ||
          !_isManagedDownloadsPath(controller.directory.value.path)) {
        return false;
      }
      final root = p.normalize(downloads.path);
      final current = p.normalize(controller.directory.value.path);
      final affected = p.equals(current, root) || p.isWithin(root, current);
      if (!affected) return true;
      final refreshFuture = controller.refresh();
      final refreshGeneration = controller.directoryRequestGeneration;
      await refreshFuture;
      if (!controller.isDirectoryRequestCurrent(
            generation: refreshGeneration,
            path: localPath,
            mounted: mounted,
          ) ||
          !_isManagedDownloadsPath(controller.directory.value.path)) {
        return false;
      }
      if (mounted) setState(() {});
      return true;
    } catch (error) {
      debugPrint('Failed to refresh managed download directory: $error');
      return true;
    }
  }

  Future<void> _reconcileIosManagedDownloads() async {
    if (!isIOS) return;
    final queue = iosTransferQueue;
    if (_iosReconcileInFlight) {
      _iosReconcileDirty = true;
      return;
    }
    _iosReconcileInFlight = true;
    final token = ++_iosReconcileToken;
    try {
      do {
        _iosReconcileDirty = false;
        final controller = model.localController;
        final generation = controller.directoryRequestGeneration;
        final directoryPath = controller.directory.value.path;
        final enumeration =
            IosManagedFileCoordinator.shared.enumerationGeneration;
        var changed = false;
        try {
          changed = await queue.reconcileCompletedDownloads();
        } catch (error) {
          debugPrint('Failed to reconcile managed downloads: $error');
        }
        if (!mounted || token != _iosReconcileToken) return;
        if (generation != controller.directoryRequestGeneration ||
            directoryPath != controller.directory.value.path ||
            enumeration !=
                IosManagedFileCoordinator.shared.enumerationGeneration) {
          _iosReconcileDirty = true;
          continue;
        }
        if (changed && _isManagedDownloadsPath(directoryPath)) {
          await _refreshIosManagedDirectoryView();
          if (!mounted || token != _iosReconcileToken) return;
        }
      } while (_iosReconcileDirty && mounted);
    } catch (error) {
      debugPrint('Failed to reconcile managed downloads: $error');
    } finally {
      _iosReconcileInFlight = false;
    }
  }

  Future<IosManagedDeleteHandling> _handleIosManagedDelete(
    List<Entry> entries,
    bool isLocal,
  ) async {
    if (!isIOS || !isLocal || entries.isEmpty) {
      return IosManagedDeleteHandling.notManaged;
    }
    Directory downloads;
    try {
      downloads = await IosTransferStorage.downloadsDirectory();
    } catch (error) {
      debugPrint('Failed to resolve managed download directory: $error');
      if (mounted) showToast('无法确认受管下载目录，已阻止删除');
      return IosManagedDeleteHandling.handled;
    }
    final root = IosManagedDownloadsPathGuard.resolveCanonicalPath(
      downloads.path,
    );
    if (root == null) {
      if (mounted) showToast('无法安全确认受管下载目录，已阻止删除');
      return IosManagedDeleteHandling.handled;
    }
    final paths = <String>[];
    for (final entry in entries) {
      final resolved =
          IosManagedDownloadsPathGuard.resolveCanonicalPath(entry.path);
      if (resolved == null) {
        if (mounted) showToast('无法安全确认本地删除路径，已阻止删除');
        return IosManagedDeleteHandling.handled;
      }
      paths.add(resolved);
    }
    final touchesManagedRoot = paths.any(
      (path) => IosManagedDownloadsPathGuard.touchesResolvedRoot(
        rootCanonical: root,
        candidateCanonical: path,
      ),
    );
    if (!touchesManagedRoot) return IosManagedDeleteHandling.notManaged;
    IosManagedDirectoryIdentity? rootIdentity;
    try {
      rootIdentity = await IosTransferStorage.statManagedDownloadsRoot();
    } catch (error) {
      debugPrint('Failed to inspect managed download directory: $error');
    }
    if (rootIdentity == null) {
      if (mounted) showToast('无法确认受管下载目录身份，已阻止删除');
      return IosManagedDeleteHandling.handled;
    }
    if (entries.length != 1) {
      if (mounted) showToast('受管下载目录每次只能安全删除一个普通文件');
      return IosManagedDeleteHandling.handled;
    }
    final entry = entries.single;
    final target = paths.single;
    if (p.equals(target, root) || p.isWithin(target, root)) {
      if (mounted) {
        showToast('不能在此删除 App 下载目录本身或其上级目录');
      }
      return IosManagedDeleteHandling.handled;
    }
    if (!entry.isFile ||
        entry.isDirectory ||
        !p.equals(p.dirname(target), root) ||
        p.basename(target) != entry.name ||
        !IosManagedDownloadsPathGuard.isDirectManagedRegularEntry(
          rootCanonical: root,
          entryPath: entry.path,
        )) {
      if (mounted) {
        showToast('受管下载目录仅支持逐个安全删除其中的普通文件；目录请在「文件」App 中管理');
      }
      return IosManagedDeleteHandling.handled;
    }
    IosFileIdentity? identity;
    try {
      identity = await IosTransferStorage.statDownloadedFile(entry.name);
    } catch (error) {
      debugPrint('Failed to inspect managed download ${entry.name}: $error');
      if (mounted) showToast('无法安全确认该文件，已取消删除');
      return IosManagedDeleteHandling.handled;
    }
    if (identity == null) {
      IosManagedFileCoordinator.shared.reportRemoved(
        target,
        kind: IosManagedFileChangeKind.missing,
      );
      if (mounted) showToast('文件已在外部删除');
      return IosManagedDeleteHandling.deleted;
    }
    IosManagedDirectoryIdentity? rootIdentityAfterStat;
    try {
      rootIdentityAfterStat =
          await IosTransferStorage.statManagedDownloadsRoot();
    } catch (error) {
      debugPrint('Failed to re-inspect managed download directory: $error');
    }
    if (rootIdentityAfterStat == null ||
        !rootIdentity.matches(rootIdentityAfterStat)) {
      if (mounted) showToast('受管下载目录身份已变化，已取消删除');
      return IosManagedDeleteHandling.handled;
    }
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('删除已下载文件'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                const Text('仅删除 App 下载目录中的本地副本，不会影响电脑上的原文件'),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(dialogContext).colorScheme.error,
                  foregroundColor: Theme.of(dialogContext).colorScheme.onError,
                ),
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('删除'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) return IosManagedDeleteHandling.handled;
    IosManagedDirectoryIdentity? rootIdentityAfterConfirm;
    try {
      rootIdentityAfterConfirm =
          await IosTransferStorage.statManagedDownloadsRoot();
    } catch (error) {
      debugPrint('Failed to re-inspect managed download directory: $error');
    }
    if (rootIdentityAfterConfirm == null ||
        !rootIdentity.matches(rootIdentityAfterConfirm)) {
      if (mounted) showToast('受管下载目录身份已变化，已取消删除');
      return IosManagedDeleteHandling.handled;
    }
    try {
      final outcome = await IosManagedFileDeleteService.delete(
        name: entry.name,
        identity: identity,
      );
      if (mounted) {
        showToast(outcome.missing ? '文件已在外部删除' : '已删除本地副本');
      }
      return IosManagedDeleteHandling.deleted;
    } on IosFileOperationBusyException catch (error) {
      if (mounted) showToast(error.message);
      return IosManagedDeleteHandling.handled;
    } on IosFileDeleteException catch (error) {
      debugPrint('Failed to delete managed download: $error');
      if (mounted) {
        showToast(
          error.code == 'recoverable_quarantine'
              ? '文件已移入隔离区且未删除，可在「已下载」页恢复隔离文件'
              : '删除失败：$error',
        );
      }
      return IosManagedDeleteHandling.handled;
    } catch (error) {
      debugPrint('Failed to delete managed download: $error');
      if (mounted) showToast('删除失败，请稍后重试');
      return IosManagedDeleteHandling.handled;
    }
  }

  Future<bool> _confirmIosDestination({
    required bool sending,
    required int fileCount,
    required int directoryCount,
    required String sourceDirectory,
    required String destinationDirectory,
  }) async {
    final itemSummary = switch ((fileCount, directoryCount)) {
      (final files, 0) => '共 $files 个文件',
      (0, final directories) => '共 $directories 个目录',
      (final files, final directories) => '共 $files 个文件、$directories 个目录',
    };
    return await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(sending ? '确认发送到电脑' : '确认下载到 iPhone'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(itemSummary),
                const SizedBox(height: 12),
                const Text('来源目录',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                SelectableText(sourceDirectory),
                const SizedBox(height: 12),
                const Text('目的地',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                SelectableText(destinationDirectory),
                const SizedBox(height: 12),
                Text(
                  sending
                      ? '所选项目将发送到电脑当前打开目录，两端目录都会保留。'
                      : '文件与目录将保存到 App 的独立下载目录。',
                  style: Theme.of(dialogContext)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: Theme.of(dialogContext).hintColor),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(sending ? '发送' : '下载'),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _confirmIosSendToComputer() async {
    if (gFFI.closed || gFFI.ffiModel.permissions['file'] == false) {
      showToast('当前会话没有文件传输权限');
      return;
    }
    final selected = _iosSources(model.localController.selectedItems.items);
    if (selected.isEmpty) {
      showToast('请先在本地目录选择文件');
      return;
    }
    final destination = model.remoteController.directory.value.path;
    if (destination.isEmpty) {
      showToast('电脑目录尚未就绪');
      return;
    }
    final confirmed = await _confirmIosDestination(
      sending: true,
      fileCount: selected.where((item) => !item.isDirectory).length,
      directoryCount: selected.where((item) => item.isDirectory).length,
      sourceDirectory: model.localController.directory.value.path,
      destinationDirectory: destination,
    );
    if (!confirmed || !mounted) return;
    model.localController.selectedItems.clear();
    selectMode.value = SelectMode.none;
    setState(() {});
    await _startIosUploads(
      selected,
      destination: destination,
      batchId: iosTransferQueue.allocateBatchId(),
    );
  }

  Future<void> _confirmIosDownloadToIphone() async {
    if (gFFI.closed || gFFI.ffiModel.permissions['file'] == false) {
      showToast('当前会话没有文件传输权限');
      return;
    }
    final selected = _iosSources(model.remoteController.selectedItems.items);
    if (selected.isEmpty) {
      showToast('请先在电脑目录选择文件');
      return;
    }
    if (selected.any(
      (source) => isIosFileDirectoryLinkEntryType(source.entryType),
    )) {
      showToast('不支持下载符号链接目录');
      return;
    }
    late final Directory downloads;
    try {
      downloads = await IosTransferStorage.downloadsDirectory();
    } catch (error) {
      debugPrint('Failed to prepare iOS downloads directory: $error');
      if (mounted) showToast('无法创建 App 下载目录');
      return;
    }
    if (!mounted) return;
    final confirmed = await _confirmIosDestination(
      sending: false,
      fileCount: selected.where((item) => !item.isDirectory).length,
      directoryCount: selected.where((item) => item.isDirectory).length,
      sourceDirectory: model.remoteController.directory.value.path,
      destinationDirectory: downloads.path,
    );
    if (!confirmed || !mounted) return;
    model.remoteController.selectedItems.clear();
    selectMode.value = SelectMode.none;
    setState(() {});
    await _startIosDownloads(
      selected,
      batchId: iosTransferQueue.allocateBatchId(),
    );
  }

  Future<void> _startIosUploads(
    List<_IosTransferSource> sources, {
    required String destination,
    required int batchId,
    int? replaceJobId,
  }) async {
    final validSources = sources.where((source) {
      if (source.path.isEmpty) return false;
      return source.isDirectory
          ? Directory(source.path).existsSync()
          : File(source.path).existsSync();
    }).toList(growable: false);
    if (validSources.isEmpty) {
      if (mounted) showToast('待发送文件不存在');
      return;
    }
    final isWindows = model.remoteController.options.value.isWindows;
    final showHidden = model.remoteController.options.value.showHidden;
    final sessionGen = gFFI.sessionGeneration;
    final epoch = gFFI.ffiModel.iosReconnectEpoch;
    final startRustRound = gFFI.ffiModel.rustConnectionRound;
    final queue = iosTransferQueue;
    bool canContinue() =>
        !gFFI.closed &&
        gFFI.sessionGeneration == sessionGen &&
        gFFI.ffiModel.iosReconnectEpoch == epoch &&
        gFFI.ffiModel.rustConnectionRound == startRustRound &&
        gFFI.ffiModel.permissions['file'] != false;
    final jobs = <({_IosTransferSource source, int jobId, String target})>[];
    String? firstWarning;
    for (var index = 0; index < validSources.length; index++) {
      final source = validSources[index];
      final entry = Entry()
        ..name = source.name
        ..path = source.path
        ..size = source.size
        ..entryType = source.entryType;
      final target = PathUtil.join(destination, source.name, isWindows);
      final jobId = _jobController.addTransferJob(entry, false);
      String? warning;
      var blocked = false;
      if (source.isDirectory) {
        final preparation = await prepareIosUploadEmptyDirectories(
          localRootPath: source.path,
          destinationDirectoryPath: destination,
          directoryName: source.name,
          remoteIsWindows: isWindows,
          includeHidden: showHidden,
          createDirectory: (remotePath) =>
              _jobController.createIosRemoteDirectory(remotePath),
          canContinue: canContinue,
        );
        warning = preparation.errorSummary;
        blocked = !preparation.canProceed;
        if (warning != null) firstWarning ??= warning;
      }
      if (replaceJobId != null && index == 0) {
        queue.removeRecord(replaceJobId);
      }
      queue.registerJob(
        jobId: jobId,
        direction: IosTransferDirection.upload,
        fileName: source.name,
        source: source.path,
        target: target,
        batchId: batchId,
        destination: destination,
        isDirectory: source.isDirectory,
        entryType: entry.entryType,
        totalBytes: source.size,
        warning: warning,
        sessionGeneration: sessionGen,
        rustRound: startRustRound,
      );
      if (blocked) {
        _jobController.updateJobStatus(
          jobId,
          error: warning ?? '准备上传目录失败',
        );
        continue;
      }
      jobs.add((source: source, jobId: jobId, target: target));
    }
    _jobController
        .registerTransferConflictBatch(jobs.map((item) => item.jobId));
    var started = 0;
    for (final job in jobs) {
      try {
        if (gFFI.closed ||
            gFFI.sessionGeneration != sessionGen ||
            gFFI.ffiModel.iosReconnectEpoch != epoch ||
            gFFI.ffiModel.rustConnectionRound != startRustRound ||
            gFFI.ffiModel.permissions['file'] == false) {
          throw StateError('会话或连接已变更');
        }
        final dispatched = await queue.dispatchJobAccepted(
          sessionGeneration: sessionGen,
          rustRound: startRustRound,
          jobId: job.jobId,
          send: () => bind.sessionSendFilesForRound(
            sessionId: gFFI.sessionId,
            actId: job.jobId,
            path: job.source.path,
            to: job.target,
            fileNum: 0,
            includeHidden: showHidden,
            isRemote: false,
            expectedRound: startRustRound,
            maxBytes: -1,
          ),
        );
        if (dispatched) started++;
      } on IosTransferDispatchUnknownException catch (error) {
        debugPrint(
          'Upload dispatch outcome unknown for ${job.jobId}; keeping staging: $error',
        );
      } catch (error) {
        debugPrint('Failed to send ${job.source.name}: $error');
        _jobController.unregisterTransferConflictJob(job.jobId);
        _jobController.updateJobStatus(
          job.jobId,
          error: '发送失败：$error',
        );
      }
    }
    if (mounted) {
      if (started > 0) {
        showToast(
          firstWarning == null
              ? '已开始发送 $started 个项目'
              : '已开始发送 $started 个项目；$firstWarning',
        );
      } else {
        showToast(firstWarning ?? '发送失败');
      }
    }
  }

  Future<void> _startIosDownloads(
    List<_IosTransferSource> sources, {
    required int batchId,
    int? replaceJobId,
  }) async {
    final sessionGen = gFFI.sessionGeneration;
    final epoch = gFFI.ffiModel.iosReconnectEpoch;
    final startRustRound = gFFI.ffiModel.rustConnectionRound;
    final isRemoteWindows = model.remoteController.options.value.isWindows;
    final showHidden = model.remoteController.options.value.showHidden;
    final queue = iosTransferQueue;
    final jobs = <({
      _IosTransferSource source,
      int jobId,
      String targetPath,
      String temporaryPath,
    })>[];
    var prepareFailed = 0;
    String? firstWarning;
    for (var index = 0; index < sources.length; index++) {
      final source = sources[index];
      if (source.path.isEmpty) continue;
      final entry = Entry()
        ..name = source.name
        ..path = source.path
        ..size = source.size
        ..entryType = source.entryType;
      if (isIosFileDirectoryLinkEntryType(source.entryType)) {
        prepareFailed++;
        firstWarning ??= '不支持下载符号链接目录';
        continue;
      }
      final jobId = _jobController.addTransferJob(entry, true);
      IosDownloadDestination? prepared;
      try {
        prepared = await IosTransferStorage.prepareDownload(
          jobId,
          source.name,
          isDirectory: source.isDirectory,
        );
        final destination = prepared;
        String? warning;
        if (source.isDirectory) {
          final preparation = await readAndPrepareIosDownloadDirectories(
            sourceRoot: source.path,
            sourceIsWindows: isRemoteWindows,
            stagingRoot: destination.temporaryPath,
            readEmptyDirs: () async {
              final dirs = await model.remoteController.fileFetcher
                  .readEmptyDirs(source.path, false, showHidden);
              return dirs.map((dir) => dir.path).toList(growable: false);
            },
            createDirectory:
                IosTransferStorage.prepareDownloadStagingSubdirectory,
          );
          warning = preparation.warning;
          if (warning != null) firstWarning ??= warning;
        }
        final fileName = destination.fileName;
        final targetPath = destination.targetPath;
        final temporaryPath = destination.temporaryPath;
        if (replaceJobId != null && index == 0) {
          queue.removeRecord(replaceJobId);
        }
        final registered = queue.registerJob(
          jobId: jobId,
          direction: IosTransferDirection.download,
          fileName: fileName,
          source: source.path,
          target: targetPath,
          batchId: batchId,
          totalBytes: source.size,
          temporaryPath: temporaryPath,
          isDirectory: source.isDirectory,
          entryType: entry.entryType,
          warning: warning,
          sessionGeneration: sessionGen,
          rustRound: startRustRound,
        );
        if (!registered) {
          await IosTransferStorage.discardDownloadStaging(temporaryPath);
          _jobController.updateJobStatus(
            jobId,
            error: '下载队列已关闭；已取消本次下载',
          );
          if (queue.isClosing) {
            for (final pending in jobs) {
              await IosTransferStorage.discardDownloadStaging(
                pending.temporaryPath,
              );
              _jobController.updateJobStatus(
                pending.jobId,
                error: '下载队列已关闭；已取消本次下载',
              );
            }
            jobs.clear();
          }
          break;
        }
        jobs.add(
          (
            source: source,
            jobId: jobId,
            targetPath: targetPath,
            temporaryPath: temporaryPath,
          ),
        );
      } catch (error) {
        if (prepared != null) {
          await IosTransferStorage.discardDownloadStaging(
            prepared.temporaryPath,
          );
        }
        prepareFailed++;
        debugPrint('Failed to prepare download ${source.name}: $error');
        _jobController.updateJobStatus(
          jobId,
          error: source.isDirectory
              ? '准备下载目录失败：$error'
              : '准备下载文件失败：$error',
        );
      }
    }
    _jobController
        .registerTransferConflictBatch(jobs.map((item) => item.jobId));
    final started = await dispatchIosDownloadBatch(
      queue,
      jobController: _jobController,
      jobs: jobs,
      jobIdOf: (job) => job.jobId,
      temporaryPathOf: (job) => job.temporaryPath,
      sessionGenerationOf: (_) => sessionGen,
      rustRoundOf: (_) => startRustRound,
      sendAccepted: (job, markSubmitted) async {
        if (gFFI.closed ||
            gFFI.sessionGeneration != sessionGen ||
            gFFI.ffiModel.iosReconnectEpoch != epoch ||
            gFFI.ffiModel.rustConnectionRound != startRustRound) {
          throw StateError('会话或连接已变更');
        }
        markSubmitted();
        return await bind.sessionSendFilesForRound(
          sessionId: gFFI.sessionId,
          actId: job.jobId,
          path: job.source.path,
          to: job.temporaryPath,
          fileNum: 0,
          includeHidden: showHidden,
          isRemote: true,
          expectedRound: startRustRound,
          maxBytes: -1,
        );
      },
      onError: (job, error) {
        debugPrint('Failed to download ${job.source.name}: $error');
        _jobController.updateJobStatus(
          job.jobId,
          error: '下载失败：$error',
        );
      },
    );
    if (mounted) {
      if (prepareFailed > 0 && started == 0) {
        showToast(firstWarning ?? '下载失败');
      } else if (started > 0) {
        showToast(
          firstWarning == null
              ? '已开始下载 $started 个项目到 RustDeskDownloads'
              : '已开始下载 $started 个项目；$firstWarning',
        );
      }
    }
  }

  Future<void> _retryIosRecord(IosTransferRecord record) async {
    if (record.status != IosTransferStatus.failed) return;
    final source = (
      path: record.source,
      name: record.fileName,
      size: record.totalBytes,
      isDirectory: record.isDirectory,
      entryType: record.entryType,
    );
    if (record.direction == IosTransferDirection.upload) {
      final destination = record.destination;
      if (destination == null || destination.isEmpty) {
        showToast('原目标目录不可用');
        return;
      }
      await _startIosUploads(
        [source],
        destination: destination,
        batchId: record.batchId,
        replaceJobId: record.jobId,
      );
    } else {
      await _startIosDownloads(
        [source],
        batchId: record.batchId,
        replaceJobId: record.jobId,
      );
    }
  }

  Future<void> _runIosFileAction({
    required String path,
    required IosManagedFileOperationKind kind,
    required String actionName,
    String? successMessage,
    IosFileIdentity? expectedIdentity,
    Rect? anchor,
  }) async {
    final lease =
        IosManagedFileOperations.shared.beginFileOperation(path, kind);
    if (lease == null) {
      if (mounted) showToast('文件正在删除或发布，请稍后再试');
      return;
    }
    gFFI.ffiModel.beginIosDocumentPicker();
    try {
      final completed = await openIosManagedDownloadFile(
        bridge: IosFileBridge(_iosFilesChannel),
        path: path,
        kind: kind,
        actionName: actionName,
        expectedIdentity: expectedIdentity,
        anchor: anchor,
        queue: iosTransferQueue,
        onError: (message) {
          if (mounted) showToast(message);
        },
      );
      if (completed && successMessage != null && mounted) {
        showToast(successMessage);
      }
    } catch (error) {
      debugPrint('$actionName failed: $error');
      if (mounted) showToast('$actionName失败');
    } finally {
      gFFI.ffiModel.endIosDocumentPicker();
      lease.release();
    }
  }

  Future<void> _saveIosRecord(
    IosTransferRecord record,
    Rect? anchor,
  ) async {
    final path = record.readyPath;
    if (path == null) return;
    await _runIosFileAction(
      path: path,
      kind: IosManagedFileOperationKind.export,
      actionName: '保存到「文件」',
      successMessage: '已保存到「文件」：${record.fileName}',
      expectedIdentity: record.fileIdentity,
    );
  }

  Future<void> _previewIosRecord(
    IosTransferRecord record,
    Rect? anchor,
  ) async {
    final path = record.readyPath;
    if (path == null) return;
    await _runIosFileAction(
      path: path,
      kind: IosManagedFileOperationKind.preview,
      actionName: '预览',
      expectedIdentity: record.fileIdentity,
    );
  }

  Future<void> _shareIosRecord(
    IosTransferRecord record,
    Rect? anchor,
  ) async {
    final path = record.readyPath;
    if (path == null) return;
    await _runIosFileAction(
      path: path,
      kind: IosManagedFileOperationKind.share,
      actionName: '分享',
      expectedIdentity: record.fileIdentity,
      anchor: anchor,
    );
  }

  Widget _buildIosQueuePanel() {
    final queue = iosTransferQueue;
    return AnimatedBuilder(
      animation: queue,
      builder: (context, _) {
        if (queue.isEmpty) return const SizedBox.shrink();
        return Material(
          color: const Color(0xFF1A1A1F),
          borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
          clipBehavior: Clip.antiAlias,
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(14, 10, 14, 4),
                  child: Row(
                    children: [
                      Icon(Icons.swap_vert_rounded,
                          color: Colors.white70, size: 18),
                      SizedBox(width: 8),
                      Text(
                        '传输队列',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                IosTransferQueueView(
                  queue: queue,
                  maxHeight: 230,
                  onRetry: _retryIosRecord,
                  onSave: _saveIosRecord,
                  onPreview: _previewIosRecord,
                  onShare: _shareIosRecord,
                  saveEnabled: _iosFileCapabilities.filesExportAvailable,
                  previewEnabled: _iosFileCapabilities.previewAvailable,
                  shareEnabled: _iosFileCapabilities.shareAvailable,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildIosActionBar() {
    return Obx(() {
      final localCount = model.localController.selectedItems.items
          .where((e) => e.isFile || e.isDirectory)
          .length;
      final remoteCount = model.remoteController.selectedItems.items
          .where((e) => e.isFile || e.isDirectory)
          .length;
      return Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          border: const Border(
            bottom: BorderSide(color: Color(0x1F000000)),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                key: const ValueKey('ios-send-to-computer'),
                onPressed: _confirmIosSendToComputer,
                icon: const Icon(Icons.upload_rounded, size: 18),
                label: Text('发送到电脑${localCount > 0 ? ' ($localCount)' : ''}'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton.icon(
                key: const ValueKey('ios-download-to-iphone'),
                onPressed: _confirmIosDownloadToIphone,
                icon: const Icon(Icons.download_rounded, size: 18),
                label: Text(
                    '下载到 iPhone${remoteCount > 0 ? ' ($remoteCount)' : ''}'),
              ),
            ),
          ],
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) => WillPopScope(
      onWillPop: () async {
        if (selectMode.value != SelectMode.none) {
          selectMode.value = SelectMode.none;
          setState(() {});
        } else {
          currentFileController.goBack();
        }
        return false;
      },
      child: Scaffold(
        // backgroundColor: MyTheme.grayBg,
        appBar: AppBar(
          leading: Row(children: [
            IconButton(
                icon: Icon(Icons.close),
                onPressed: () => clientClose(gFFI.sessionId, gFFI)),
          ]),
          centerTitle: true,
          title: ToggleSwitch(
            initialLabelIndex: showLocal ? 0 : 1,
            activeBgColor: [MyTheme.idColor],
            inactiveBgColor: Theme.of(context).brightness == Brightness.light
                ? MyTheme.grayBg
                : null,
            inactiveFgColor: Theme.of(context).brightness == Brightness.light
                ? Colors.black54
                : null,
            totalSwitches: 2,
            minWidth: 100,
            fontSize: 15,
            iconSize: 18,
            labels: [translate("Local"), translate("Remote")],
            icons: [Icons.phone_android_sharp, Icons.screen_share],
            onToggle: (index) {
              final current = showLocal ? 0 : 1;
              if (index != current) {
                setState(() => showLocal = !showLocal);
              }
            },
          ),
          actions: [
            PopupMenuButton<String>(
                tooltip: "",
                icon: Icon(Icons.more_vert),
                itemBuilder: (context) {
                  return [
                    PopupMenuItem(
                      child: Row(
                        children: [
                          Icon(Icons.refresh,
                              color: Theme.of(context).iconTheme.color),
                          SizedBox(width: 5),
                          Text(translate("Refresh File"))
                        ],
                      ),
                      value: "refresh",
                    ),
                    if (isAndroid)
                      PopupMenuItem(
                        enabled: showLocal && currentDir.path.isNotEmpty,
                        value: "import",
                        child: Row(
                          children: [
                            Icon(Icons.add_to_drive,
                                color: Theme.of(context).iconTheme.color),
                            SizedBox(width: 5),
                            Text(translate("Add"))
                          ],
                        ),
                      ),
                    if (isAndroid)
                      PopupMenuItem(
                        enabled: showLocal && currentDir.path.isNotEmpty,
                        value: "import_folder",
                        child: Row(
                          children: [
                            Icon(Icons.create_new_folder_outlined,
                                color: Theme.of(context).iconTheme.color),
                            SizedBox(width: 5),
                            Text(translate("Import Folder"))
                          ],
                        ),
                      ),
                    if (isAndroid)
                      PopupMenuItem(
                        enabled: showLocal && currentDir.path.isNotEmpty,
                        value: "export_logs",
                        child: Row(
                          children: [
                            Icon(Icons.article_outlined,
                                color: Theme.of(context).iconTheme.color),
                            SizedBox(width: 5),
                            Text(translate("Export Logs"))
                          ],
                        ),
                      ),
                    PopupMenuItem(
                      enabled: currentDir.path != "/",
                      child: Row(
                        children: [
                          Icon(Icons.check,
                              color: Theme.of(context).iconTheme.color),
                          SizedBox(width: 5),
                          Text(translate("Multi Select"))
                        ],
                      ),
                      value: "select",
                    ),
                    PopupMenuItem(
                      enabled: currentDir.path != "/",
                      child: Row(
                        children: [
                          Icon(Icons.folder_outlined,
                              color: Theme.of(context).iconTheme.color),
                          SizedBox(width: 5),
                          Text(translate("Create Folder"))
                        ],
                      ),
                      value: "folder",
                    ),
                    PopupMenuItem(
                      enabled: currentDir.path != "/",
                      child: Row(
                        children: [
                          Icon(
                              currentOptions.showHidden
                                  ? Icons.check_box_outlined
                                  : Icons.check_box_outline_blank,
                              color: Theme.of(context).iconTheme.color),
                          SizedBox(width: 5),
                          Text(translate("Show Hidden Files"))
                        ],
                      ),
                      value: "hidden",
                    )
                  ];
                },
                onSelected: (v) {
                  if (v == "refresh") {
                    currentFileController.refresh();
                  } else if (v == "import") {
                    _importFiles();
                  } else if (v == "import_folder") {
                    _importFolder();
                  } else if (v == "export_logs") {
                    _exportLogs();
                  } else if (v == "select") {
                    model.localController.selectedItems.clear();
                    model.remoteController.selectedItems.clear();
                    selectMode.toggle(showLocal);
                    setState(() {});
                  } else if (v == "folder") {
                    final name = TextEditingController();
                    String? errorText;
                    gFFI.dialogManager.show((setState, close, context) {
                      name.addListener(() {
                        if (errorText != null) {
                          setState(() {
                            errorText = null;
                          });
                        }
                      });
                      return CustomAlertDialog(
                          title: Text(translate("Create Folder")),
                          content: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              TextFormField(
                                decoration: InputDecoration(
                                  labelText:
                                      translate("Please enter the folder name"),
                                  errorText: errorText,
                                ),
                                controller: name,
                              ).workaroundFreezeLinuxMint(),
                            ],
                          ),
                          actions: [
                            dialogButton("Cancel",
                                onPressed: () => close(false), isOutline: true),
                            dialogButton("OK", onPressed: () {
                              if (name.value.text.isNotEmpty) {
                                if (!PathUtil.validName(
                                    name.value.text,
                                    currentFileController
                                        .options.value.isWindows)) {
                                  setState(() {
                                    errorText =
                                        translate("Invalid folder name");
                                  });
                                  return;
                                }
                                currentFileController.createDir(PathUtil.join(
                                    currentDir.path,
                                    name.value.text,
                                    currentOptions.isWindows));
                                close();
                              }
                            })
                          ]);
                    });
                  } else if (v == "hidden") {
                    currentFileController.toggleShowHidden();
                  }
                }),
          ],
        ),
        body: Column(
          children: [
            if (isIOS) _buildIosActionBar(),
            Expanded(
              child: showLocal
                  ? FileManagerView(
                      controller: model.localController,
                      selectMode: selectMode,
                      onDeleteEntries: isIOS ? _handleIosManagedDelete : null,
                      onSortChanged: isIOS
                          ? (sort, ascending) =>
                              _onIosPageSortChanged(true, sort, ascending)
                          : null,
                    )
                  : FileManagerView(
                      controller: model.remoteController,
                      selectMode: selectMode,
                      onSortChanged: isIOS
                          ? (sort, ascending) =>
                              _onIosPageSortChanged(false, sort, ascending)
                          : null,
                    ),
            ),
          ],
        ),
        bottomSheet: bottomSheet(),
      ));

  Widget? bottomSheet() {
    return Obx(() {
      final selectedItems = getActiveSelectedItems();
      final jobTable = _jobController.jobTable;

      final localLabel = selectedItems?.isLocal == null
          ? ""
          : " [${selectedItems!.isLocal ? translate("Local") : translate("Remote")}]";
      if (!(selectMode.value == SelectMode.none)) {
        final selectedItemsLen =
            "${selectedItems?.items.length ?? 0} ${translate("items")}";
        if (selectedItems == null ||
            selectedItems.items.isEmpty ||
            selectMode.value.eq(showLocal)) {
          return BottomSheetBody(
              leading: Icon(Icons.check),
              title: translate("Selected"),
              text: selectedItemsLen + localLabel,
              onCanceled: () {
                selectedItems?.items.clear();
                selectMode.value = SelectMode.none;
                setState(() {});
              },
              actions: [
                if (isAndroid &&
                    selectedItems != null &&
                    selectedItems.isLocal &&
                    selectedItems.items.isNotEmpty) ...[
                  if (selectedItems.items.length == 1 &&
                      selectedItems.items.single.isFile)
                    IconButton(
                      tooltip: translate("Save as"),
                      icon: Icon(Icons.save_alt),
                      onPressed: () => _exportFile(selectedItems.items.single),
                    )
                  else
                    IconButton(
                      tooltip: translate("Export"),
                      icon: Icon(Icons.drive_folder_upload),
                      onPressed: () => _exportItems(selectedItems),
                    ),
                ],
                IconButton(
                  icon: Icon(Icons.compare_arrows),
                  onPressed: () => setState(() => showLocal = !showLocal),
                ),
                IconButton(
                  icon: Icon(Icons.delete_forever),
                  onPressed: selectedItems != null
                      ? () async {
                          if (selectedItems.items.isNotEmpty) {
                            final snapshot =
                                selectedItems.items.toList(growable: false);
                            final isLocalSnapshot = selectedItems.isLocal;
                            var removeNormally = true;
                            if (isIOS && isLocalSnapshot) {
                              final handling = await _handleIosManagedDelete(
                                snapshot,
                                true,
                              );
                              removeNormally = handling ==
                                  IosManagedDeleteHandling.notManaged;
                              if (handling ==
                                  IosManagedDeleteHandling.handled) {
                                return;
                              }
                            }
                            if (removeNormally) {
                              await currentFileController.removeAction(
                                selectedItems,
                                entriesSnapshot: snapshot,
                              );
                            }
                            selectedItems.items.clear();
                            selectMode.value = SelectMode.none;
                          }
                        }
                      : null,
                )
              ]);
        } else {
          return BottomSheetBody(
              leading: Icon(Icons.input),
              title: translate("Paste here?"),
              text: selectedItemsLen + localLabel,
              onCanceled: () {
                selectedItems.items.clear();
                selectMode.value = SelectMode.none;
                setState(() {});
              },
              actions: [
                IconButton(
                  icon: Icon(Icons.compare_arrows),
                  onPressed: () => setState(() => showLocal = !showLocal),
                ),
                IconButton(
                  icon: Icon(Icons.paste),
                  onPressed: () {
                    if (isIOS) {
                      if (selectedItems.isLocal) {
                        unawaited(_confirmIosSendToComputer());
                      } else {
                        unawaited(_confirmIosDownloadToIphone());
                      }
                      return;
                    }
                    selectMode.value = SelectMode.none;
                    final otherSide = showLocal
                        ? model.remoteController
                        : model.localController;
                    final thisSideData =
                        DirectoryData(currentDir, currentOptions);
                    otherSide.sendFiles(selectedItems, thisSideData);
                    selectedItems.items.clear();
                    selectMode.value = SelectMode.none;
                  },
                )
              ]);
        }
      }

      if (isIOS) {
        final _ = jobTable.length;
        return _buildIosQueuePanel();
      }

      if (jobTable.isEmpty) {
        return Offstage();
      }

      // Find the first job that is in progress (the one actually transferring data)
      // Rust backend processes jobs sequentially, so the first inProgress job is the active one
      final activeJob = jobTable
              .firstWhereOrNull((job) => job.state == JobState.inProgress) ??
          jobTable.last;

      switch (activeJob.state) {
        case JobState.inProgress:
          return BottomSheetBody(
            leading: CircularProgressIndicator(),
            title: translate("Waiting"),
            text: "${readableFileSize(activeJob.speed)}/s",
            onCanceled: () {
              _jobController.cancelJob(activeJob.id);
              jobTable.clear();
            },
          );
        case JobState.done:
          return BottomSheetBody(
            leading: Icon(Icons.check),
            title: "${translate("Successful")}!",
            text: activeJob.display(),
            onCanceled: () => jobTable.clear(),
          );
        case JobState.error:
          return BottomSheetBody(
            leading: Icon(Icons.error),
            title: "${translate("Error")}!",
            text: "",
            onCanceled: () => jobTable.clear(),
          );
        case JobState.none:
          break;
        case JobState.paused:
          // TODO: Handle this case.
          break;
      }
      return Offstage();
    });
  }

  SelectedItems? getActiveSelectedItems() {
    final localSelectedItems = model.localController.selectedItems;
    final remoteSelectedItems = model.remoteController.selectedItems;

    if (localSelectedItems.items.isNotEmpty &&
        remoteSelectedItems.items.isNotEmpty) {
      // assert unreachable
      debugPrint("Wrong SelectedItems state, reset");
      localSelectedItems.clear();
      remoteSelectedItems.clear();
    }

    if (localSelectedItems.items.isEmpty && remoteSelectedItems.items.isEmpty) {
      return null;
    }

    if (localSelectedItems.items.length > remoteSelectedItems.items.length) {
      return localSelectedItems;
    } else {
      return remoteSelectedItems;
    }
  }
}

class FileManagerView extends StatefulWidget {
  final FileController controller;
  final Rx<SelectMode> selectMode;
  final Future<IosManagedDeleteHandling> Function(
    List<Entry> entries,
    bool isLocal,
  )? onDeleteEntries;
  final void Function(SortBy sort, bool ascending)? onSortChanged;

  FileManagerView({
    required this.controller,
    required this.selectMode,
    this.onDeleteEntries,
    this.onSortChanged,
  });

  @override
  State<StatefulWidget> createState() => _FileManagerViewState();
}

class _FileManagerViewState extends State<FileManagerView> {
  final _listScrollController = ScrollController();
  final _breadCrumbScroller = ScrollController();

  bool get isLocal => widget.controller.isLocal;
  FileController get controller => widget.controller;
  SelectedItems get _selectedItems => widget.controller.selectedItems;

  @override
  void initState() {
    super.initState();
    controller.directory.listen((e) => breadCrumbScrollToEnd());
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      headTools(),
      Expanded(child: Obx(() {
        final entries = controller.directory.value.entries;
        return ListView.builder(
          controller: _listScrollController,
          itemCount: entries.length + 1,
          itemBuilder: (context, index) {
            if (index >= entries.length) {
              return listTail();
            }
            var selected = false;
            if (widget.selectMode.value != SelectMode.none) {
              selected = _selectedItems.items.contains(entries[index]);
            }

            final sizeStr = entries[index].isFile
                ? readableFileSize(entries[index].size.toDouble())
                : "";

            final showCheckBox = () {
              return widget.selectMode.value != SelectMode.none &&
                  widget.selectMode.value.eq(controller.selectedItems.isLocal);
            }();
            return Card(
              child: ListTile(
                leading: entries[index].isDrive
                    ? Padding(
                        padding: EdgeInsets.symmetric(vertical: 8),
                        child: Image(
                            image: iconHardDrive,
                            fit: BoxFit.scaleDown,
                            color: Theme.of(context)
                                .iconTheme
                                .color
                                ?.withOpacity(0.7)))
                    : Icon(
                        entries[index].isFile
                            ? Icons.feed_outlined
                            : Icons.folder,
                        size: 40),
                title: Text(entries[index].name),
                selected: selected,
                subtitle: entries[index].isDrive
                    ? null
                    : Text(
                        "${entries[index].lastModified().toString().replaceAll(".000", "")}   $sizeStr",
                        style: TextStyle(fontSize: 12, color: MyTheme.darkGray),
                      ),
                trailing: entries[index].isDrive
                    ? null
                    : showCheckBox
                        ? Checkbox(
                            value: selected,
                            onChanged: (v) {
                              if (v == null) return;
                              if (v && !selected) {
                                _selectedItems.add(entries[index]);
                              } else if (!v && selected) {
                                _selectedItems.remove(entries[index]);
                              }
                              setState(() {});
                            })
                        : PopupMenuButton<String>(
                            tooltip: "",
                            icon: Icon(Icons.more_vert),
                            itemBuilder: (context) {
                              return [
                                PopupMenuItem(
                                  child: Text(translate("Delete")),
                                  value: "delete",
                                ),
                                PopupMenuItem(
                                  child: Text(translate("Multi Select")),
                                  value: "multi_select",
                                ),
                                PopupMenuItem(
                                  child: Text(translate("Properties")),
                                  value: "properties",
                                  enabled: false,
                                ),
                                if (!entries[index].isDrive &&
                                    versionCmp(gFFI.ffiModel.pi.version,
                                            "1.3.0") >=
                                        0)
                                  PopupMenuItem(
                                    child: Text(translate("Rename")),
                                    value: "rename",
                                  )
                              ];
                            },
                            onSelected: (v) async {
                              if (v == "delete") {
                                final items = SelectedItems(isLocal: isLocal);
                                items.add(entries[index]);
                                final onDelete = widget.onDeleteEntries;
                                if (onDelete != null) {
                                  final handling =
                                      await onDelete([entries[index]], isLocal);
                                  if (handling !=
                                      IosManagedDeleteHandling.notManaged) {
                                    return;
                                  }
                                }
                                controller.removeAction(
                                  items,
                                  entriesSnapshot: [entries[index]],
                                );
                              } else if (v == "multi_select") {
                                _selectedItems.clear();
                                widget.selectMode.toggle(isLocal);
                                setState(() {});
                              } else if (v == "rename") {
                                controller.renameAction(
                                    entries[index], isLocal);
                              }
                            }),
                onTap: () {
                  if (showCheckBox) {
                    if (selected) {
                      _selectedItems.remove(entries[index]);
                    } else {
                      _selectedItems.add(entries[index]);
                    }
                    setState(() {});
                    return;
                  }
                  if (entries[index].isDirectory || entries[index].isDrive) {
                    controller.openDirectory(entries[index].path);
                  } else {
                    // Perform file-related tasks.
                  }
                },
                onLongPress: entries[index].isDrive
                    ? null
                    : () {
                        _selectedItems.clear();
                        widget.selectMode.toggle(isLocal);
                        if (widget.selectMode.value != SelectMode.none) {
                          _selectedItems.add(entries[index]);
                        }
                        setState(() {});
                      },
              ),
            );
          },
        );
      }))
    ]);
  }

  void breadCrumbScrollToEnd() {
    Future.delayed(Duration(milliseconds: 200), () {
      if (_breadCrumbScroller.hasClients) {
        _breadCrumbScroller.animateTo(
            _breadCrumbScroller.position.maxScrollExtent,
            duration: Duration(milliseconds: 200),
            curve: Curves.fastLinearToSlowEaseIn);
      }
    });
  }

  void _changeSort(SortBy sort, bool ascending) {
    controller.changeSortStyle(sort, ascending: ascending);
    widget.onSortChanged?.call(sort, ascending);
  }

  IconData _sortFieldIcon(SortBy sort) {
    switch (sort) {
      case SortBy.name:
        return Icons.sort_by_alpha;
      case SortBy.type:
        return Icons.category_outlined;
      case SortBy.modified:
        return Icons.schedule;
      case SortBy.size:
        return Icons.straighten;
    }
  }

  Widget _buildIosSortControls() {
    return Obx(() {
      final sort = controller.sortBy.value;
      final ascending = controller.sortAscending;
      controller.sortVersion.value;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          PopupMenuButton<SortBy>(
            key: const ValueKey('ios-sort-field'),
            tooltip:
                '当前排序：${translate(sort.toString())} · ${ascending ? '升序' : '降序'}',
            icon: Icon(_sortFieldIcon(sort)),
            itemBuilder: (context) => SortBy.values
                .map(
                  (candidate) => CheckedPopupMenuItem<SortBy>(
                    value: candidate,
                    checked: candidate == sort,
                    child: Text(
                      candidate == sort
                          ? '${translate(candidate.toString())} · ${ascending ? '升序' : '降序'}'
                          : translate(candidate.toString()),
                    ),
                  ),
                )
                .toList(),
            onSelected: (selected) {
              final nextAscending = selected == sort ? !ascending : true;
              _changeSort(selected, nextAscending);
            },
          ),
          IconButton(
            key: const ValueKey('ios-sort-direction'),
            tooltip: ascending ? '当前升序，点击切换为降序' : '当前降序，点击切换为升序',
            icon: Icon(
              ascending ? Icons.arrow_upward : Icons.arrow_downward,
            ),
            onPressed: () => _changeSort(sort, !ascending),
          ),
        ],
      );
    });
  }

  Widget headTools() => Container(
          child: Row(
        children: [
          Expanded(child: Obx(() {
            final home = controller.options.value.home;
            final isWindows = controller.options.value.isWindows;
            return BreadCrumb(
              items: getPathBreadCrumbItems(controller.shortPath, isWindows,
                  () => controller.goToHomeDirectory(), (list) {
                var path = "";
                if (home.startsWith(list[0])) {
                  // absolute path
                  for (var item in list) {
                    path = PathUtil.join(path, item, isWindows);
                  }
                } else {
                  path += home;
                  for (var item in list) {
                    path = PathUtil.join(path, item, isWindows);
                  }
                }
                controller.openDirectory(path);
              }),
              divider: Icon(Icons.chevron_right),
              overflow: ScrollableOverflow(controller: _breadCrumbScroller),
            );
          })),
          Row(
            children: [
              IconButton(
                icon: Icon(Icons.arrow_back),
                onPressed: controller.goBack,
              ),
              IconButton(
                icon: Icon(Icons.arrow_upward),
                onPressed: controller.goToParentDirectory,
              ),
              if (isIOS)
                _buildIosSortControls()
              else
                PopupMenuButton<SortBy>(
                    tooltip: "",
                    icon: Icon(Icons.sort),
                    itemBuilder: (context) {
                      return SortBy.values
                          .map((e) => PopupMenuItem(
                                child: Text(translate(e.toString())),
                                value: e,
                              ))
                          .toList();
                    },
                    onSelected: (sortBy) {
                      // If selecting the same sort option, flip the order
                      // If selecting a different sort option, use ascending order
                      final ascending = controller.sortBy.value == sortBy
                          ? !controller.sortAscending
                          : true;
                      _changeSort(sortBy, ascending);
                    }),
            ],
          )
        ],
      ));

  Widget listTail() => Obx(() => Container(
        height: 100,
        child: Column(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(30, 5, 30, 0),
              child: Text(
                controller.directory.value.path,
                style: TextStyle(color: MyTheme.darkGray),
              ),
            ),
            Padding(
              padding: EdgeInsets.all(2),
              child: Text(
                "${translate("Total")}: ${controller.directory.value.entries.length} ${translate("items")}",
                style: TextStyle(color: MyTheme.darkGray),
              ),
            )
          ],
        ),
      ));

  List<BreadCrumbItem> getPathBreadCrumbItems(String shortPath, bool isWindows,
      void Function() onHome, void Function(List<String>) onPressed) {
    final list = PathUtil.split(shortPath, isWindows);
    final breadCrumbList = [
      BreadCrumbItem(
          content: IconButton(
        icon: Icon(Icons.home_filled),
        onPressed: onHome,
      ))
    ];
    breadCrumbList.addAll(list.asMap().entries.map((e) => BreadCrumbItem(
        content: TextButton(
            child: Text(e.value),
            style:
                ButtonStyle(minimumSize: MaterialStateProperty.all(Size(0, 0))),
            onPressed: () => onPressed(list.sublist(0, e.key + 1))))));
    return breadCrumbList;
  }
}

class BottomSheetBody extends StatelessWidget {
  BottomSheetBody(
      {required this.leading,
      required this.title,
      required this.text,
      this.onCanceled,
      this.actions});

  final Widget leading;
  final String title;
  final String text;
  final VoidCallback? onCanceled;
  final List<IconButton>? actions;

  @override
  BottomSheet build(BuildContext context) {
    // ignore: no_leading_underscores_for_local_identifiers
    final _actions = actions ?? [];
    return BottomSheet(
      builder: (BuildContext context) {
        return Container(
            height: 65,
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
                color: MyTheme.accent50,
                borderRadius: BorderRadius.vertical(top: Radius.circular(10))),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 15),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      leading,
                      SizedBox(width: 16),
                      Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: TextStyle(fontSize: 18)),
                          Text(text,
                              style: TextStyle(fontSize: 14)) // TODO color
                        ],
                      )
                    ],
                  ),
                  Row(children: () {
                    _actions.add(IconButton(
                      icon: Icon(Icons.cancel_outlined),
                      onPressed: onCanceled,
                    ));
                    return _actions;
                  }())
                ],
              ),
            ));
      },
      onClosing: () {},
      // backgroundColor: MyTheme.grayBg,
      enableDrag: false,
    );
  }
}
