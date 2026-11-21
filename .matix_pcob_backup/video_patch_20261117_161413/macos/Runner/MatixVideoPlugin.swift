import Cocoa
import FlutterMacOS

class MatixVideoPlugin: NSObject, FlutterPlugin {

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "matix_pcob/video",
            binaryMessenger: registrar.messenger
        )

        let instance = MatixVideoPlugin()

        registrar.addMethodCallDelegate(
            instance,
            channel: channel
        )

        NSLog("MATIX VIDEO: Plugin registered")
    }

    func handle(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        switch call.method {

        case "initialize":
            result([
                "ready": true,
                "decoder": "VideoToolbox"
            ])

        case "getStatus":
            result([
                "registered": true
            ])

        default:
            result(FlutterMethodNotImplemented)
        }
    }
}