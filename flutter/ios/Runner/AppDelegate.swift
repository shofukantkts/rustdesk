import UIKit
import Flutter
import Network

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let pathMonitor = NWPathMonitor()
  private let pathMonitorQueue = DispatchQueue(label: "rustdesk.ios.network_monitor")
  private var networkChannel: FlutterMethodChannel?
  private var isCellular: Bool = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    dummyMethodToEnforceBundling()
    setupNetworkMonitor()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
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
      if self.isCellular != cellular {
        self.isCellular = cellular
        DispatchQueue.main.async {
          self.networkChannel?.invokeMethod("onNetworkChanged", arguments: ["isCellular": cellular])
        }
      } else {
        self.isCellular = cellular
      }
    }
    pathMonitor.start(queue: pathMonitorQueue)
  }

  public func dummyMethodToEnforceBundling() {
    dummy_method_to_enforce_bundling()
    session_get_rgba(nil, 0)
  }
}
