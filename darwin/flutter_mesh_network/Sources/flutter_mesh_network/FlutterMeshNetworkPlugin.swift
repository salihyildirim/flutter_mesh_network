import CoreBluetooth
import Flutter
import UIKit

/// Plugin entry point. Two channels:
/// - `flutter_mesh_network/ble`    → BlePeripheralHandler (CoreBluetooth)
/// - `flutter_mesh_network/nearby` → MeshConnectivityHandler (MultipeerConnectivity)
///
/// Both answer `setupProblem`: what the app's Info.plist lacks, in words a
/// developer can act on.
public class FlutterMeshNetworkPlugin: NSObject, FlutterPlugin {

    private let ble = BlePeripheralHandler()
    private let mesh = MeshConnectivityHandler()

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = FlutterMeshNetworkPlugin()

        let bleChannel = FlutterMethodChannel(
            name: "flutter_mesh_network/ble",
            binaryMessenger: registrar.messenger()
        )
        instance.ble.setMethodChannel(bleChannel)
        bleChannel.setMethodCallHandler(instance.handleBle)

        let nearbyChannel = FlutterMethodChannel(
            name: "flutter_mesh_network/nearby",
            binaryMessenger: registrar.messenger()
        )
        instance.mesh.setMethodChannel(nearbyChannel)
        nearbyChannel.setMethodCallHandler(instance.handleNearby)

        // Keeps the instance alive for the registrar's lifetime. (The previous
        // addMethodCallDelegate call replaced the nearby channel's handler
        // with a stub, so the nearby transport never answered on iOS.)
        registrar.publish(instance)
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        ble.stop()
        mesh.stop()
    }

    // MARK: - BLE

    private func handleBle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "setupProblem":
            result(Self.bluetoothSetupProblem())
        case "start":
            // Never without the usage description: iOS would end the app.
            if Self.bluetoothSetupProblem() != nil {
                result(false)
            } else {
                result(ble.start(arguments: call.arguments as? [String: Any] ?? [:]))
            }
        case "stop":
            ble.stop()
            result(nil)
        case "requestPermissions":
            // CoreBluetooth asks the user itself on first use; only a refusal
            // is known beforehand.
            result(Self.bluetoothAllowed())
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    /// iOS terminates an app that touches CoreBluetooth without a usage
    /// description, so the key is looked for before anything does.
    private static func bluetoothSetupProblem() -> String? {
        let text = Bundle.main.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") as? String
        if let text = text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        return "Info.plist has no NSBluetoothAlwaysUsageDescription. iOS terminates an app that "
            + "uses Bluetooth without it: add the key to ios/Runner/Info.plist with a sentence "
            + "telling the user why the app uses Bluetooth (see \"iOS setup\" in the "
            + "flutter_mesh_network README)."
    }

    private static func bluetoothAllowed() -> Bool {
        if #available(iOS 13.1, *) {
            let authorization = CBManager.authorization
            return authorization != .denied && authorization != .restricted
        }
        return true
    }

    // MARK: - Nearby (MultipeerConnectivity)

    private func handleNearby(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        let serviceName = args["serviceName"] as? String ?? ""
        switch call.method {
        case "setupProblem":
            result(mesh.setupProblem(serviceName: serviceName))
        case "isAvailable":
            mesh.logging = args["logging"] as? Bool ?? false
            result(true)
        case "publish":
            result(mesh.startPublishing(
                serviceName: serviceName,
                userId: args["userId"] as? String ?? ""
            ))
        case "subscribe":
            result(mesh.startSubscribing(serviceName: serviceName))
        case "sendMessage":
            result(mesh.sendMessage(
                peerId: args["peerId"] as? String ?? "",
                data: args["data"] as? String ?? ""
            ))
        case "getPeers":
            result(mesh.getPeers())
        case "stop":
            mesh.stop()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}
