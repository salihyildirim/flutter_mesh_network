import CoreBluetooth
import Flutter
import Foundation

/// BLE peripheral (CoreBluetooth): advertises this node and runs the GATT
/// service that peers write mesh frames to. Every chunk written to the TX
/// characteristic goes to Dart as raw bytes (`onBleData`); framing,
/// decryption and validation happen there, in one tested place.
///
/// iOS cannot put service data in an advertisement, so the node token rides
/// in the local name. While the app is in the background iOS drops the
/// local name and moves the service UUID into an "overflow" area that only
/// other iOS devices can see: a backgrounded iOS node is invisible to
/// Android peers. All state is touched on the main queue.
final class BlePeripheralHandler: NSObject {

    /// Strong: the engine keeps only the handler block, not the channel. A
    /// weak reference here went nil right after registration, and every
    /// received chunk was then dropped while the write was still answered
    /// `.success`. (No cycle: the channel reaches the engine through a relay
    /// that holds it weakly.)
    private var channel: FlutterMethodChannel?
    private var manager: CBPeripheralManager?
    private var service: CBMutableService?
    private var txUUID: CBUUID?
    private var localName = ""
    private var advertising = false
    private var serving = false
    private var logging = false

    func setMethodChannel(_ channel: FlutterMethodChannel) {
        self.channel = channel
    }

    /// Returns `false` only when the arguments are unusable; whether the
    /// peripheral actually came up arrives through `onPeripheralState`.
    func start(arguments: [String: Any]) -> Bool {
        stop()
        guard let serviceId = arguments["serviceUuid"] as? String,
              let txId = arguments["txUuid"] as? String,
              let name = arguments["localName"] as? String,
              Self.isUuid(serviceId), Self.isUuid(txId) else { return false }
        logging = arguments["logging"] as? Bool ?? false
        localName = name
        let tx = CBMutableCharacteristic(
            type: CBUUID(string: txId),
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        let svc = CBMutableService(type: CBUUID(string: serviceId), primary: true)
        svc.characteristics = [tx]
        service = svc
        txUUID = tx.uuid
        manager = CBPeripheralManager(
            delegate: self,
            queue: nil,
            options: [CBPeripheralManagerOptionShowPowerAlertKey: false]
        )
        return true
    }

    func stop() {
        if let manager = manager {
            manager.delegate = nil
            if manager.isAdvertising { manager.stopAdvertising() }
            manager.removeAllServices()
        }
        manager = nil
        service = nil
        txUUID = nil
        advertising = false
        serving = false
        report()
    }

    // MARK: - Helpers

    /// Adds the service once the radio is on, then advertises once the
    /// service is in place (each step continues from its delegate callback).
    private func bringUp() {
        guard let manager = manager, manager.state == .poweredOn, let service = service else { return }
        if !serving {
            // After a radio power cycle the old registration is gone or stale:
            // start from a clean database instead of risking "already added".
            manager.removeAllServices()
            manager.add(service)
        } else if !advertising, !manager.isAdvertising {
            manager.startAdvertising([
                CBAdvertisementDataLocalNameKey: localName,
                CBAdvertisementDataServiceUUIDsKey: [service.uuid],
            ])
        }
    }

    /// [error]: set when something failed, so Dart tries again later
    /// (-1: no AdvertiseCallback-style code on iOS).
    private func report(error: Int? = nil) {
        var state: [String: Any] = ["advertising": advertising, "serving": serving]
        if let error = error { state["error"] = error }
        channel?.invokeMethod("onPeripheralState", arguments: state)
    }

    private func log(_ message: String) {
        if logging { NSLog("[MeshBle] %@", message) }
    }

    /// CBUUID(string:) raises an Objective-C exception on malformed input,
    /// which would take the app down; check first.
    private static func isUuid(_ s: String) -> Bool {
        let hex = s.replacingOccurrences(of: "-", with: "")
        return [4, 8, 32].contains(hex.count) && hex.allSatisfy { $0.isHexDigit }
    }
}

// MARK: - CBPeripheralManagerDelegate

extension BlePeripheralHandler: CBPeripheralManagerDelegate {

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral === manager else { return }
        if peripheral.state == .poweredOn {
            log("Powered on")
            bringUp()
        } else {
            log("Radio unavailable (state \(peripheral.state.rawValue))")
            // Services and advertising die with the radio; bringUp() restores
            // them when it comes back.
            serving = false
            advertising = false
            report()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard peripheral === manager else { return }
        if let error = error {
            log("Service failed: \(error.localizedDescription)")
            serving = false
            report(error: -1)
            return
        }
        serving = true
        bringUp()
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard peripheral === manager else { return }
        advertising = error == nil
        if let error = error {
            log("Advertising failed: \(error.localizedDescription)")
            report(error: -1)
        } else {
            log("Advertising")
            report()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard peripheral === manager, let first = requests.first else { return }
        // A long (prepared) write arrives as several requests with offsets,
        // in order; a normal write as one. Either way exactly one response
        // goes out, to the first request.
        let valid = requests.allSatisfy { $0.characteristic.uuid == txUUID && $0.value != nil }
        guard valid else {
            peripheral.respond(to: first, withResult: .requestNotSupported)
            return
        }
        for request in requests {
            guard let value = request.value, !value.isEmpty else { continue }
            channel?.invokeMethod("onBleData", arguments: [
                "deviceId": request.central.identifier.uuidString,
                "data": FlutterStandardTypedData(bytes: value),
            ])
        }
        peripheral.respond(to: first, withResult: .success)
    }
}
