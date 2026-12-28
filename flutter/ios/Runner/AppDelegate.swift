import UIKit
import Flutter
import Network

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let pathMonitor = NWPathMonitor()
  private let pathMonitorQueue = DispatchQueue(label: "rustdesk.ios.network_monitor")
  private var networkChannel: FlutterMethodChannel?
  private var isCellular: Bool = false
  private var networkType: String = ""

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
        DispatchQueue.main.async {
          self.networkChannel?.invokeMethod(
            "onNetworkChanged",
            arguments: ["isCellular": cellular, "networkType": currentType]
          )
        }
      }
    }
    pathMonitor.start(queue: pathMonitorQueue)
  }

  public func dummyMethodToEnforceBundling() {
    dummy_method_to_enforce_bundling()
    session_get_rgba(nil, 0)
  }
}
