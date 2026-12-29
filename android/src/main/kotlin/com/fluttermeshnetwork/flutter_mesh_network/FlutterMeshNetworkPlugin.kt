package com.fluttermeshnetwork.flutter_mesh_network

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * Plugin entry point. Two channels:
 *   - `flutter_mesh_network/ble`    → [BlePeripheralHandler], plus the runtime
 *     permission request BLE needs (scan/advertise/connect on Android 12+,
 *     fine location below).
 *   - `flutter_mesh_network/nearby` → [WifiAwareHandler], created on first
 *     use so apps that do not enable the nearby transport pay nothing.
 *
 * Both answer `setupProblem`: what the app's manifest lacks, in words a
 * developer can act on.
 */
class FlutterMeshNetworkPlugin : FlutterPlugin, ActivityAware,
    PluginRegistry.RequestPermissionsResultListener {

    companion object {
        private const val PERMISSION_REQUEST = 0x4D53
    }

    private var context: Context? = null
    private var activityBinding: ActivityPluginBinding? = null

    private var bleChannel: MethodChannel? = null
    private var nearbyChannel: MethodChannel? = null

    private var ble: BlePeripheralHandler? = null
    private var wifiAware: WifiAwareHandler? = null

    private var pendingPermissions: MethodChannel.Result? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val appContext = binding.applicationContext
        context = appContext

        val bleHandler = BlePeripheralHandler(appContext)
        ble = bleHandler
        bleChannel = MethodChannel(binding.binaryMessenger, "flutter_mesh_network/ble").also {
            bleHandler.setMethodChannel(it)
            it.setMethodCallHandler { call, result -> onBleCall(bleHandler, call, result) }
        }

        nearbyChannel = MethodChannel(binding.binaryMessenger, "flutter_mesh_network/nearby").also {
            it.setMethodCallHandler { call, result ->
                if (call.method == "setupProblem") {
                    result.success(setupProblem(wifiAwareManifestPermissions(), "the nearby transport (Wi-Fi Aware)"))
                } else {
                    nearby(it).onMethodCall(call, result)
                }
            }
        }
    }

    private fun onBleCall(handler: BlePeripheralHandler, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "requestPermissions" -> requestPermissions(call.argument<Boolean>("nearby") == true, result)
            "setupProblem" -> result.success(setupProblem(bluetoothManifestPermissions(), "Bluetooth"))
            else -> handler.onMethodCall(call, result)
        }
    }

    private fun nearby(channel: MethodChannel): WifiAwareHandler =
        wifiAware ?: WifiAwareHandler(context!!).also {
            it.setMethodChannel(channel)
            wifiAware = it
        }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        bleChannel?.setMethodCallHandler(null)
        nearbyChannel?.setMethodCallHandler(null)
        bleChannel = null
        nearbyChannel = null
        ble?.dispose()
        ble = null
        wifiAware?.dispose()
        wifiAware = null
        pendingPermissions?.success(false)
        pendingPermissions = null
        context = null
    }

    // =========================================================================
    // Setup check
    // =========================================================================

    /** What Bluetooth needs declared in the manifest on this Android version. */
    private fun bluetoothManifestPermissions(): List<String> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            listOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                Manifest.permission.BLUETOOTH_CONNECT
            )
        } else {
            listOf(
                Manifest.permission.BLUETOOTH,
                Manifest.permission.BLUETOOTH_ADMIN,
                Manifest.permission.ACCESS_FINE_LOCATION // scans find nothing without it there
            )
        }

    /** What Wi-Fi Aware needs declared in the manifest on this Android version. */
    private fun wifiAwareManifestPermissions(): List<String> = listOf(
        Manifest.permission.ACCESS_WIFI_STATE,
        Manifest.permission.CHANGE_WIFI_STATE,
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.NEARBY_WIFI_DEVICES
        } else {
            Manifest.permission.ACCESS_FINE_LOCATION
        }
    )

    /**
     * Names the permissions of [needed] that the app's manifest does not
     * declare for this Android version, or returns null when none is missing.
     * An undeclared permission can never be granted — the runtime request just
     * answers "denied" — so this is said in words instead.
     */
    private fun setupProblem(needed: List<String>, what: String): String? {
        val ctx = context ?: return null
        val declared = try {
            @Suppress("DEPRECATION")
            ctx.packageManager.getPackageInfo(ctx.packageName, PackageManager.GET_PERMISSIONS)
                .requestedPermissions?.toSet() ?: emptySet()
        } catch (e: Exception) {
            return null // cannot tell: do not stand in the way
        }
        val missing = needed.filter { it !in declared }
        if (missing.isEmpty()) return null
        return "AndroidManifest.xml does not declare " +
            missing.joinToString(" ") { "<uses-permission android:name=\"$it\" />" } +
            ", which $what needs on Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT}). " +
            "Add it to android/app/src/main/AndroidManifest.xml (see \"Android setup\" in the " +
            "flutter_mesh_network README)."
    }

    // =========================================================================
    // Permissions
    // =========================================================================

    private fun requiredPermissions(nearby: Boolean): List<String> {
        val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            mutableListOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                Manifest.permission.BLUETOOTH_CONNECT
            )
        } else {
            mutableListOf(Manifest.permission.ACCESS_FINE_LOCATION) // BLE scanning needs it there
        }
        if (nearby) {
            // Wi-Fi Aware: nearby Wi-Fi devices on 13+, fine location below.
            val p = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
                Manifest.permission.NEARBY_WIFI_DEVICES else Manifest.permission.ACCESS_FINE_LOCATION
            if (p !in list) list.add(p)
        }
        return list
    }

    private fun requestPermissions(nearby: Boolean, result: MethodChannel.Result) {
        val ctx = context
        if (ctx == null) {
            result.success(false)
            return
        }
        val missing = requiredPermissions(nearby).filter {
            ctx.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            result.success(true)
            return
        }
        val activity: Activity? = activityBinding?.activity
        if (activity == null) {
            result.success(false) // no foreground activity to show the dialog
            return
        }
        pendingPermissions?.success(false) // a newer request replaces an unanswered one
        pendingPermissions = result
        activity.requestPermissions(missing.toTypedArray(), PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val granted = grantResults.isNotEmpty() &&
            grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        pendingPermissions?.success(granted)
        pendingPermissions = null
        return true
    }

    // =========================================================================
    // ActivityAware
    // =========================================================================

    override fun onAttachedToActivity(binding: ActivityPluginBinding) = attach(binding)

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = attach(binding)

    override fun onDetachedFromActivityForConfigChanges() = detach()

    override fun onDetachedFromActivity() = detach()

    private fun attach(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addRequestPermissionsResultListener(this)
    }

    private fun detach() {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding = null
        // The dialog cannot answer any more; do not leave Dart waiting.
        pendingPermissions?.success(false)
        pendingPermissions = null
    }
}
