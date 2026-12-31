import UIKit
import Flutter
import Network
import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import QuickLook
import UniformTypeIdentifiers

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

@available(iOS 14.0, *)
private final class DismissTrackingDocumentPicker:
  UIDocumentPickerViewController
{
  var onViewDidDisappear: (() -> Void)?

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || isMovingFromParent ||
      presentingViewController == nil || view.window == nil
    {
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

  private func notifyDisappearedIfSettled() {
    DispatchQueue.main.async {
      if self.view.window == nil || self.presentingViewController == nil {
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
    var result: FlutterResult?
    var onFinish: (() -> Void)?
    private var completed = false

    init(url: URL, result: @escaping FlutterResult) {
      self.url = url
      self.result = result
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

    func previewControllerDidDismiss(_ controller: QLPreviewController) {
      complete(true)
    }

    func complete(_ value: Any?) {
      guard !completed else { return }
      completed = true
      let callback = result
      result = nil
      callback?(value)
      onFinish?()
      onFinish = nil
    }
  }

  private final class ShareSession {
    let controller: UIActivityViewController
    var result: FlutterResult?
    var onFinish: (() -> Void)?
    private var completed = false

    init(
      controller: UIActivityViewController,
      result: @escaping FlutterResult
    ) {
      self.controller = controller
      self.result = result
    }

    func complete(completed: Bool, error: Error? = nil) {
      guard !self.completed else { return }
      self.completed = true
      let callback = result
      result = nil
      if let error = error {
        callback?(
          FlutterError(
            code: "share_failed",
            message: error.localizedDescription,
            details: nil
          )
        )
      } else {
        callback?(completed)
      }
      onFinish?()
      onFinish = nil
    }
  }

  private final class PendingPicker {
    weak var picker: UIDocumentPickerViewController?
    weak var presenter: UIViewController?
    let isExporting: Bool
    var result: FlutterResult?
    var completed = false

    init(
      picker: UIDocumentPickerViewController,
      isExporting: Bool,
      result: @escaping FlutterResult
    ) {
      self.picker = picker
      self.isExporting = isExporting
      self.result = result
    }
  }

  private let channel: FlutterMethodChannel
  private weak var fallbackPresenter: UIViewController?
  private var pending: PendingPicker?
  private var previewSession: PreviewSession?
  private var shareSession: ShareSession?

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
      result(true)
    case "cancelPicker":
      cancelPending()
      result(true)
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
        exportFileToFiles(path: path, result: result)
      } else {
        rejectUnavailable(result)
      }
    case "previewFile":
      guard let path = filePath(from: call.arguments) else {
        rejectInvalidPath(result)
        return
      }
      previewFile(path: path, result: result)
    case "shareFile":
      guard let path = filePath(from: call.arguments) else {
        rejectInvalidPath(result)
        return
      }
      shareFile(
        path: path,
        anchor: anchorRect(from: call.arguments),
        result: result
      )
    default:
      result(FlutterMethodNotImplemented)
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

  /// Settle a pending request whose picker or host has gone away without a
  /// delegate callback, so later requests never get stuck on `busy`.
  private func settleStalePendingIfNeeded() {
    guard let target = pending, !target.completed else { return }
    guard let picker = target.picker else {
      fail(
        target,
        code: "present_failed",
        message: "Document picker was dismissed before completing"
      )
      return
    }
    if let presenter = target.presenter,
      presenter.viewIfLoaded?.window == nil
        || presenter.isBeingDismissed
        || presenter.isMovingFromParent
    {
      picker.dismiss(animated: false)
      fail(
        target,
        code: "unavailable_presenter",
        message: "The presenting host is no longer available"
      )
      return
    }
    if fallbackPresenter == nil || fallbackPresenter?.viewIfLoaded?.window == nil {
      picker.dismiss(animated: false)
      fail(
        target,
        code: "unavailable_presenter",
        message: "The presenting host is no longer available"
      )
      return
    }
    if picker.presentingViewController == nil && picker.viewIfLoaded?.window == nil {
      fail(
        target,
        code: "present_failed",
        message: "Document picker was dismissed before completing"
      )
    }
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

  private func complete(_ target: PendingPicker, with value: Any?) {
    guard pending === target, !target.completed else { return }
    target.completed = true
    pending = nil
    let result = target.result
    target.result = nil
    result?(value)
  }

  private func fail(_ target: PendingPicker, code: String, message: String) {
    guard pending === target, !target.completed else { return }
    target.completed = true
    pending = nil
    let result = target.result
    target.result = nil
    result?(FlutterError(code: code, message: message, details: nil))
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
  private func cancelPending() {
    guard let target = pending, !target.completed else { return }
    let picker = target.picker
    fail(target, code: "cancelled", message: "Document picker was cancelled")
    picker?.dismiss(animated: false)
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
    _ picker: UIDocumentPickerViewController
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      guard let target = self.pending, !target.completed,
        target.picker === picker
      else {
        return
      }
      guard picker.view.window == nil || picker.presentingViewController == nil
      else {
        return
      }
      self.complete(target, with: target.isExporting ? false : [[String: Any]]())
    }
  }

  private var hasActivePresentation: Bool {
    pending != nil || previewSession != nil || shareSession != nil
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
      guard let self = self, let picker = picker else { return }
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
    result: @escaping FlutterResult
  ) {
    if hasActivePresentation {
      rejectBusy(result)
      return
    }
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
      result(
        FlutterError(
          code: "file_missing",
          message: "File does not exist",
          details: nil
        )
      )
      return
    }
    guard let presenter = presentableViewController() else {
      rejectNoPresenter(result)
      return
    }
    let picker = DismissTrackingDocumentPicker(
      forExporting: [url],
      asCopy: true
    )
    picker.onViewDidDisappear = { [weak self, weak picker] in
      guard let self = self, let picker = picker else { return }
      self.settleDisappearedPicker(picker)
    }
    picker.delegate = self
    picker.modalPresentationStyle = .pageSheet
    let target = PendingPicker(
      picker: picker,
      isExporting: true,
      result: result
    )
    pending = target
    present(picker, on: presenter, target: target)
  }

  private func previewFile(
    path: String,
    result: @escaping FlutterResult
  ) {
    if hasActivePresentation {
      rejectBusy(result)
      return
    }
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
      result(
        FlutterError(
          code: "file_missing",
          message: "File does not exist",
          details: nil
        )
      )
      return
    }
    guard let presenter = presentableViewController() else {
      rejectNoPresenter(result)
      return
    }
    let controller = QLPreviewController()
    let session = PreviewSession(url: url, result: result)
    controller.dataSource = session
    controller.delegate = session
    controller.modalPresentationStyle =
      UIDevice.current.userInterfaceIdiom == .pad ? .formSheet : .fullScreen
    previewSession = session
    session.onFinish = { [weak self, weak session] in
      guard let self = self, let session = session else { return }
      if self.previewSession === session {
        self.previewSession = nil
      }
    }
    presenter.present(controller, animated: true)
    if presenter.presentedViewController !== controller {
      session.complete(
        FlutterError(
          code: "present_failed",
          message: "Quick Look could not be presented",
          details: nil
        )
      )
    }
  }

  private func shareFile(
    path: String,
    anchor: CGRect?,
    result: @escaping FlutterResult
  ) {
    if hasActivePresentation {
      rejectBusy(result)
      return
    }
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
      result(
        FlutterError(
          code: "file_missing",
          message: "File does not exist",
          details: nil
        )
      )
      return
    }
    guard let presenter = presentableViewController() else {
      rejectNoPresenter(result)
      return
    }
    let controller = UIActivityViewController(
      activityItems: [url],
      applicationActivities: nil
    )
    let session = ShareSession(controller: controller, result: result)
    shareSession = session
    session.onFinish = { [weak self, weak session] in
      guard let self = self, let session = session else { return }
      if self.shareSession === session {
        self.shareSession = nil
      }
    }
    controller.completionWithItemsHandler = {
      [weak session] _, completed, _, error in
      DispatchQueue.main.async {
        session?.complete(completed: completed, error: error)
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
    presenter.present(controller, animated: true)
    if presenter.presentedViewController !== controller {
      session.complete(
        completed: false,
        error: NSError(
          domain: "rustdesk.ios_files",
          code: 1,
          userInfo: [
            NSLocalizedDescriptionKey: "Activity sheet could not be presented"
          ]
        )
      )
    }
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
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
        try fileManager.copyItem(at: url, to: stagedURL)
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
    guard let target = pending, !target.completed else { return }
    guard let picker = target.picker,
      presentationController.presentedViewController === picker
    else {
      if target.picker == nil {
        fail(
          target,
          code: "present_failed",
          message: "Document picker was released before completing"
        )
      }
      return
    }
    complete(target, with: target.isExporting ? false : [[String: Any]]())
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
