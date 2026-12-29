import UIKit
import Flutter
import integration_test

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let clipboard = FlutterMethodChannel(
      name: "org.fossasia.badgemagic/image_clipboard",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    clipboard.setMethodCallHandler { call, result in
      guard call.method == "readImage" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let pasteboard = UIPasteboard.general
      guard pasteboard.hasImages, let image = pasteboard.image else {
        result(nil)
        return
      }

      let scale = min(1, 1024 / max(image.size.width, image.size.height))
      let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      let png = UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
        image.draw(in: CGRect(origin: .zero, size: size))
      }
      result(FlutterStandardTypedData(bytes: png))
    }
  }
}
