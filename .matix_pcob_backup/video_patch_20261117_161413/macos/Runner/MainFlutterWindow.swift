
import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {

    override func awakeFromNib() {

        let flutterViewController = FlutterViewController()

        let windowFrame = self.frame

        self.contentViewController = flutterViewController

        self.setFrame(windowFrame, display: true)

        // Register existing Flutter plugins.
        RegisterGeneratedPlugins(
            registry: flutterViewController
        )

        // Register Matix native video plugin.
        let registrar = flutterViewController.registrar(
            forPlugin: "MatixVideoPlugin"
        )

        MatixVideoPlugin.register(
            with: registrar
        )

        NSLog("MATIX PCOB: Native video system initialized")

        super.awakeFromNib()
    }
}
class MatixVideoPlugin: NSObject, FlutterPlugin {

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "matix_pcob/video",
            binaryMessenger: registrar.messenger
        )

        let instance = MatixVideoPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)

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