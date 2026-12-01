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
 * A received chunk keeps the CPU awake for a few seconds: with the screen
 * off the device may suspend between the Bluetooth stack handing over the
 * write and Dart decoding, verifying and relaying the frame.
 */
class BlePeripheralHandler(private val context: Context) {

    companion object {
        private const val TAG = "MeshBle"
        private const val RX_AWAKE_MS = 15_000L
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
    private var logging = false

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
            if (!openServer(manager, service, tx)) return false
            val adv = adapter.bluetoothLeAdvertiser ?: run {
                log("Advertising not supported")
                reportState()
                return false
            }
            advertiser = adv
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

    private fun openServer(manager: BluetoothManager, service: UUID, tx: UUID): Boolean {
        val gatt = manager.openGattServer(context, gattCallback) ?: run {
            log("Could not open GATT server")
            return false
        }
        val characteristic = BluetoothGattCharacteristic(
            tx,
            BluetoothGattCharacteristic.PROPERTY_WRITE or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE
        )
        val gattService = BluetoothGattService(service, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        gattService.addCharacteristic(characteristic)
        gatt.addService(gattService)
        server = gatt
        return true
    }

    fun stop() {
        try {
            rxWakeLock?.takeIf { it.isHeld }?.release()
        } catch (_: Exception) {
        }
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
        reportState()
    }

    // =========================================================================
    // Callbacks
    // =========================================================================

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
            advertising = true
            log("Advertising")
            reportState()
        }

        override fun onStartFailure(errorCode: Int) {
            advertising = false
            log("Advertising failed ($errorCode)")
            reportState()
        }
    }

    private val gattCallback = object : BluetoothGattServerCallback() {
        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                val id = device.address
                main.post {
                    channel?.invokeMethod("onBleDisconnected", mapOf("deviceId" to id))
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
                } catch (_: SecurityException) {
                }
            }
        }

        override fun onExecuteWrite(device: BluetoothDevice, requestId: Int, execute: Boolean) {
            try {
                server?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, 0, null)
            } catch (_: SecurityException) {
            }
        }
    }

    // =========================================================================
    // Helpers
    // =========================================================================

    private fun reportState() {
        val state = mapOf("advertising" to advertising, "serving" to (server != null))
        main.post { channel?.invokeMethod("onPeripheralState", state) }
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
