import Flutter
import UIKit
import GoogleMaps

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let apiKey = Bundle.main.object(forInfoDictionaryKey: "GoogleMapsSdkKey") as? String
    if let apiKey = apiKey, !apiKey.isEmpty, !apiKey.hasPrefix("$(") {
      GMSServices.provideAPIKey(apiKey)
    } else {
      NSLog("sese_hub: GoogleMapsSdkKey not found in Info.plist — awaiting dynamic Firestore injection.")
    }

    let controller = window?.rootViewController as? FlutterViewController
    if let messenger = controller?.binaryMessenger {
      setupMapCredentialsChannel(messenger: messenger)
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func setupMapCredentialsChannel(messenger: FlutterBinaryMessenger) {
    let mapChannel = FlutterMethodChannel(
      name: "com.sesetech.sese_hub/map_credentials",
      binaryMessenger: messenger
    )
    mapChannel.setMethodCallHandler { (call: FlutterMethodCall, result: @escaping FlutterResult) in
      if call.method == "provideGMSServicesApiKey" || call.method == "injectGoogleMapsApiKey" {
        if let args = call.arguments as? [String: Any],
           let key = args["apiKey"] as? String, !key.isEmpty {
          GMSServices.provideAPIKey(key)
          result(true)
          return
        }
        result(false)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    setupMapCredentialsChannel(messenger: engineBridge.engine.binaryMessenger)
  }
}
