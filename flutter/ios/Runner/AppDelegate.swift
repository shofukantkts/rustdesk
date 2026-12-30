import UIKit
import Flutter
import Network
import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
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
private final class IosDocumentPickerBridge: NSObject,
  UIDocumentPickerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private let channel: FlutterMethodChannel
  private weak var fallbackPresenter: UIViewController?
  private var pendingResult: FlutterResult?
  private var isExporting = false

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
    switch call.method {
    case "pickFilesToSend":
      pickFilesToSend(result: result)
    case "exportFileToFiles":
      guard let arguments = call.arguments as? [String: Any],
        let path = arguments["path"] as? String,
        !path.isEmpty
      else {
        result(false)
        return
      }
      exportFileToFiles(path: path, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func topMostViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap {
      $0 as? UIWindowScene
    }
    let window = scenes
      .first { $0.activationState == .foregroundActive }?
      .windows.first { $0.isKeyWindow }
      ?? scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
      ?? scenes.first?.windows.first
    var controller = window?.rootViewController ?? fallbackPresenter
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }

  private func complete(_ value: Any?) {
    guard let result = pendingResult else { return }
    pendingResult = nil
    isExporting = false
    result(value)
  }

  private func pickFilesToSend(result: @escaping FlutterResult) {
    if pendingResult != nil {
      result([Any]())
      return
    }
    guard let presenter = topMostViewController(),
      presenter.presentedViewController == nil
    else {
      result([Any]())
      return
    }
    let picker = UIDocumentPickerViewController(
      forOpeningContentTypes: [.item],
      asCopy: true
    )
    picker.delegate = self
    picker.allowsMultipleSelection = true
    picker.modalPresentationStyle = .pageSheet
    pendingResult = result
    isExporting = false
    presenter.present(picker, animated: true) { [weak self, weak picker] in
      picker?.presentationController?.delegate = self
    }
  }

  private func exportFileToFiles(
    path: String,
    result: @escaping FlutterResult
  ) {
    if pendingResult != nil {
      result(false)
      return
    }
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
      result(false)
      return
    }
    guard let presenter = topMostViewController(),
      presenter.presentedViewController == nil
    else {
      result(false)
      return
    }
    let picker = UIDocumentPickerViewController(
      forExporting: [url],
      asCopy: true
    )
    picker.delegate = self
    picker.modalPresentationStyle = .pageSheet
    pendingResult = result
    isExporting = true
    presenter.present(picker, animated: true) { [weak self, weak picker] in
      picker?.presentationController?.delegate = self
    }
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    if isExporting {
      complete(true)
      return
    }
    let fileManager = FileManager.default
    var files: [[String: Any]] = []
    for url in urls {
      let accessed = url.startAccessingSecurityScopedResource()
      defer {
        if accessed {
          url.stopAccessingSecurityScopedResource()
        }
      }
      let path = url.path
      guard fileManager.fileExists(atPath: path) else { continue }
      let attributes = try? fileManager.attributesOfItem(atPath: path)
      let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
      files.append([
        "path": path,
        "name": url.lastPathComponent,
        "size": size,
      ])
    }
    complete(files)
  }

  func documentPickerWasCancelled(
    _ controller: UIDocumentPickerViewController
  ) {
    if isExporting {
      complete(false)
    } else {
      complete([[String: Any]]())
    }
  }

  func presentationControllerDidDismiss(
    _ presentationController: UIPresentationController
  ) {
    if isExporting {
      complete(false)
    } else {
      complete([[String: Any]]())
    }
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let pathMonitor = NWPathMonitor()
  private var networkChannel: FlutterMethodChannel?
  private var isCellular: Bool = false
  private var networkType: String = ""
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

  @available(iOS 14.0, *)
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
    GeneratedPluginRegistrant.register(with: self)
    dummyMethodToEnforceBundling()
    setupNetworkMonitor()
    setupIosPip()
    setupIosFilesBridge()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func setupIosFilesBridge() {
    if #available(iOS 14.0, *),
      let controller = window?.rootViewController as? FlutterViewController
    {
      iosFilesBridge = IosDocumentPickerBridge(viewController: controller)
    }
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
      if self.isCellular != cellular || self.networkType != currentType {
        self.isCellular = cellular
        self.networkType = currentType
        self.networkChannel?.invokeMethod(
          "onNetworkChanged",
          arguments: ["isCellular": cellular, "networkType": currentType]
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
