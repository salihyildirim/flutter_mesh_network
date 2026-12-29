package com.fluttermeshnetwork.flutter_mesh_network

import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.os.PowerManager
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/**
 * BLE peripheral: advertises this node and runs the GATT server peers
 * write mesh frames to.
 *
 * Deliberately thin. Every chunk written to the TX characteristic is
 * passed to Dart as raw bytes (`onBleData`); framing, decryption and
 * validation all happen there, in one tested place.
 *
 * The advertisement carries the mesh service UUID; the scan response
 * carries this node's token as service data. The device's Bluetooth name
 * is never touched (renaming it would leak into car kits and pairing
 * lists, and outlive the app if it is killed).
 *
 * Advertising starts only once the GATT service is in place: a phone that
 * advertised the mesh UUID with nothing behind it would make every central
 * connect, fail and back off.
 *
 * Centrals that connect are reported (`onBleConnected`). Dart asks to hold
 * the ones that are not its own outgoing links (`holdInbound`): Android
 * drops a connection no local app holds, and an iPhone keeps such a link
 * open precisely so that this phone can write back to it.
 *
 * A received chunk keeps the CPU awake for a few seconds: with the screen
 * off the device may suspend between the Bluetooth stack handing over the
 * write and Dart decoding, verifying and relaying the frame.
 *
 * Callbacks arrive on Binder threads; all state is touched on the main thread.
 */
class BlePeripheralHandler(private val context: Context) {

    companion object {
        private const val TAG = "MeshBle"
        private const val RX_AWAKE_MS = 15_000L

        /** AdvertiseCallback.ADVERTISE_FAILED_INTERNAL_ERROR, reused for "service not added". */
        private const val ERROR_INTERNAL = 4

        /** AdvertiseCallback.ADVERTISE_FAILED_FEATURE_UNSUPPORTED: no advertiser at all. */
        private const val ERROR_UNSUPPORTED = 5
    }

    private val rxWakeLock: PowerManager.WakeLock? by lazy {
        try {
            (context.getSystemService(Context.POWER_SERVICE) as? PowerManager)
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "flutter_mesh_network:rx")
                ?.apply { setReferenceCounted(false) }
        } catch (_: Exception) {
            null
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null

    private var advertiser: BluetoothLeAdvertiser? = null
    private var server: BluetoothGattServer? = null
    private var txUuid: UUID? = null
    private var advertising = false
    private var serving = false
    private var logging = false

    /** Starts advertising once the service has been added. */
    private var pendingAdvertise: (() -> Unit)? = null

    /** Centrals connected to the server, by address. */
    private val connected = mutableMapOf<String, BluetoothDevice>()

    fun setMethodChannel(channel: MethodChannel) {
        this.channel = channel
    }

    /// The engine is going away: stop the radio without reporting to Dart
    /// (the channel's engine is already detached).
    fun dispose() {
        channel = null
        stop()
    }

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> result.success(start(call))
            "stop" -> {
                stop()
                result.success(null)
            }
            "holdInbound" -> {
                hold(call.argument<String>("deviceId"))
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    // =========================================================================
    // Start / stop
    // =========================================================================

    private fun start(call: MethodCall): Boolean {
        stop()
        logging = call.argument<Boolean>("logging") == true
        val service = parseUuid(call.argument<String>("serviceUuid")) ?: return false
        val tx = parseUuid(call.argument<String>("txUuid")) ?: return false
        val serviceData = call.argument<ByteArray>("serviceData") ?: return false
        txUuid = tx

        val manager = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        val adapter = manager?.adapter
        if (adapter == null || !adapter.isEnabled) {
            log("Bluetooth unavailable or off")
            return false
        }
        return try {
            // From Android 8 (our minimum) every device gets an advertiser and a
            // missing feature arrives as onStartFailure(ERROR_UNSUPPORTED). A
            // null here means the radio is between states: worth a retry.
            val adv = adapter.bluetoothLeAdvertiser ?: run {
                log("Advertiser not ready")
                reportState(ERROR_INTERNAL)
                return false
            }
            advertiser = adv
            pendingAdvertise = { advertise(adv, service, serviceData) }
            // Advertising begins in onServiceAdded, once the service is in place.
            if (!openServer(manager, service, tx)) {
                stop()
                reportState(ERROR_INTERNAL)
                return false
            }
            true
        } catch (e: SecurityException) {
            log("Permission denied: ${e.message}")
            stop()
            false
        } catch (e: Exception) {
            log("Peripheral start failed: ${e.message}")
            stop()
            false
        }
    }

    private fun advertise(adv: BluetoothLeAdvertiser, service: UUID, serviceData: ByteArray) {
        try {
            adv.startAdvertising(
                AdvertiseSettings.Builder()
                    .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
                    .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
                    .setConnectable(true)
                    .setTimeout(0)
                    .build(),
                // Legacy advertising is 31 bytes: flags (3) + 128-bit UUID (18).
                AdvertiseData.Builder()
                    .setIncludeDeviceName(false)
                    .addServiceUuid(ParcelUuid(service))
                    .build(),
                // Scan response: 128-bit service data, 2 + 16 + 7 = 25 bytes.
                AdvertiseData.Builder()
                    .setIncludeDeviceName(false)
                    .addServiceData(ParcelUuid(service), serviceData)
                    .build(),
                advertiseCallback
            )
        } catch (e: SecurityException) {
            log("Permission denied: ${e.message}")
            advertising = false
            reportState(ERROR_INTERNAL)
        } catch (e: Exception) {
            log("Advertising failed: ${e.message}")
            advertising = false
            reportState(ERROR_INTERNAL)
        }
    }

    private fun openServer(manager: BluetoothManager, service: UUID, tx: UUID): Boolean {
        val gatt = manager.openGattServer(context, gattCallback) ?: run {
            log("Could not open GATT server")
            return false
        }
        server = gatt
        val characteristic = BluetoothGattCharacteristic(
            tx,
            BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE
        )
        val gattService = BluetoothGattService(service, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        gattService.addCharacteristic(characteristic)
        // The outcome arrives in onServiceAdded.
        if (!gatt.addService(gattService)) {
            log("Service could not be added")
            return false
        }
        return true
    }

    fun stop() {
        try {
            rxWakeLock?.takeIf { it.isHeld }?.release()
        } catch (_: Exception) {
        }
        pendingAdvertise = null
        // Also cancels a start whose verdict has not arrived yet.
        try {
            advertiser?.stopAdvertising(advertiseCallback)
        } catch (_: Exception) {
        }
        advertising = false
        advertiser = null
        try {
            server?.close()
        } catch (_: Exception) {
        }
        server = null
        serving = false
        connected.clear()
        reportState()
    }

    /** Keeps an incoming connection up from this side too (see the class doc). */
    private fun hold(address: String?) {
        val device = connected[address ?: return] ?: return
        try {
            server?.connect(device, false)
        } catch (e: SecurityException) {
            log("Permission denied: ${e.message}")
        } catch (e: Exception) {
            log("Could not hold the link: ${e.message}")
        }
    }

    // =========================================================================
    // Callbacks
    // =========================================================================

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
            main.post {
                advertising = true
                log("Advertising")
                reportState()
            }
        }

        override fun onStartFailure(errorCode: Int) {
            main.post {
                advertising = false
                log("Advertising failed ($errorCode)")
                reportState(errorCode)
            }
        }
    }

    private val gattCallback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            main.post {
                if (server == null) return@post // stopped meanwhile
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    serving = true
                    reportState()
                    pendingAdvertise?.invoke()
                } else {
                    serving = false
                    log("Service not added ($status)")
                    reportState(ERROR_INTERNAL)
                }
                pendingAdvertise = null
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            val id = device.address
            main.post {
                when (newState) {
                    BluetoothProfile.STATE_CONNECTED -> {
                        connected[id] = device
                        channel?.invokeMethod("onBleConnected", mapOf("deviceId" to id))
                    }
                    BluetoothProfile.STATE_DISCONNECTED -> {
                        connected.remove(id)
                        channel?.invokeMethod("onBleDisconnected", mapOf("deviceId" to id))
                    }
                }
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            // Mesh centrals write whole chunks; long (prepared) writes are
            // not part of the protocol.
            val accepted = characteristic.uuid == txUuid && !preparedWrite &&
                offset == 0 && value != null
            if (accepted) {
                val id = device.address
                val chunk = value!!.copyOf()
                // Each chunk extends the window (non-counted lock: one release time).
                try {
                    rxWakeLock?.acquire(RX_AWAKE_MS)
                } catch (_: Exception) {
                }
                main.post {
                    channel?.invokeMethod("onBleData", mapOf("deviceId" to id, "data" to chunk))
                }
            }
            if (responseNeeded) {
                try {
                    server?.sendResponse(
                        device, requestId,
                        if (accepted) BluetoothGatt.GATT_SUCCESS
                        else BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED,
                        0, null
                    )
                } catch (_: Exception) {
                    // Permission revoked, or the stack gave up on this link:
                    // nothing here may take the app down.
                }
            }
        }

        override fun onExecuteWrite(device: BluetoothDevice, requestId: Int, execute: Boolean) {
            try {
                server?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
            } catch (_: Exception) {
            }
        }
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    /** [error]: an AdvertiseCallback.ADVERTISE_FAILED_* code when something failed. */
    private fun reportState(error: Int? = null) {
        val state = mutableMapOf<String, Any>("advertising" to advertising, "serving" to serving)
        if (error != null) state["error"] = error
        if (Looper.myLooper() == Looper.getMainLooper()) {
            channel?.invokeMethod("onPeripheralState", state)
        } else {
            main.post { channel?.invokeMethod("onPeripheralState", state) }
        }
    }

    private fun parseUuid(value: String?): UUID? =
        try {
            UUID.fromString(value)
        } catch (_: Exception) {
            null
        }

    private fun log(message: String) {
        if (logging) Log.d(TAG, message)
    }
}
