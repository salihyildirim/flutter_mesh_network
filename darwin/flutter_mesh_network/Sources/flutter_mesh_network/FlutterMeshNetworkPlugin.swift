import Flutter
import UIKit

/// Plugin entry point. Two channels:
/// - `flutter_mesh_network/ble`    → BlePeripheralHandler (CoreBluetooth)
/// - `flutter_mesh_network/nearby` → MeshConnectivityHandler (MultipeerConnectivity)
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
        case "start":
            result(ble.start(arguments: call.arguments as? [String: Any] ?? [:]))
        case "stop":
            ble.stop()
            result(nil)
        case "requestPermissions":
            result(true) // CoreBluetooth asks the user itself on first use
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Nearby (MultipeerConnectivity)

    private func handleNearby(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "isAvailable":
            mesh.logging = args["logging"] as? Bool ?? false
            result(mesh.isAvailable())
        case "publish":
            result(mesh.startPublishing(
                serviceName: args["serviceName"] as? String ?? "mesh-net",
                userId: args["userId"] as? String ?? ""
            ))
        case "subscribe":
            result(mesh.startSubscribing(serviceName: args["serviceName"] as? String ?? "mesh-net"))
        case "sendMessage":
            result(mesh.sendMessage(
                peerId: args["peerId"] as? String ?? "",
                data: args["data"] as? String ?? ""
            ))
        case "broadcastMessage":
            result(mesh.broadcastMessage(data: args["data"] as? String ?? ""))
        case "getPeers":
            result(mesh.getPeers())
        case "measureDistance":
            result(nil) // MultipeerConnectivity exposes no distance or RSSI
        case "updateLocation":
            result(nil) // positions travel inside messages
        case "stopPublish":
            mesh.stopPublish()
            result(nil)
        case "stopSubscribe":
            mesh.stopSubscribe()
            result(nil)
        case "stop":
            mesh.stop()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}
