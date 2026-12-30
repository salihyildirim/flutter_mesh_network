import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';

/// Structured logger for the mesh network library.
///
/// Off unless [MeshConfig.enableLogging] is set (the default is on in debug
/// builds only). Log lines carry types, sizes and counts — never message
/// payloads, names or positions.
class MeshLogger {
  MeshLogger._();

  /// Master switch, set from [MeshConfig.enableLogging].
  static bool enabled = kDebugMode;

  /// Logs a BLE transport event.
  static void ble(String message) => _log(message, name: 'mesh.ble');

  /// Logs a Wi-Fi Aware / MultipeerConnectivity transport event.
  static void nearby(String message) => _log(message, name: 'mesh.nearby');

  /// Logs a routing event.
  static void mesh(String message) => _log(message, name: 'mesh.core');

  /// Logs a storage event.
  static void storage(String message) => _log(message, name: 'mesh.storage');

  /// Logs an error with the given [tag] and optional [error] object.
  static void error(String tag, String message, [Object? error]) {
    if (!enabled) return;
    dev.log('[$tag] $message', name: 'mesh.error', error: error, level: 1000);
    if (kReleaseMode) {
      debugPrint(
          '[mesh.error][$tag] $message${error == null ? '' : ': $error'}');
    }
  }

  static void _log(String message, {required String name}) {
    if (!enabled) return;
    dev.log(message, name: name);
    // dart:developer output never reaches a release build's system log;
    // mirror it so a phone in the field can still be diagnosed when an app
    // opts in.
    if (kReleaseMode) debugPrint('[$name] $message');
  }
}
