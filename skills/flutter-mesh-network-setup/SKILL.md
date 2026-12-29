---
name: flutter-mesh-network-setup
description: >-
  Use when adding the flutter_mesh_network package to a Flutter app, or when
  it does not start or phones do not find each other: Android and iOS
  platform setup, permissions, creating and starting the single MeshNetwork,
  the network key, and showing the user whether the mesh is working.
---

# Set up flutter_mesh_network

flutter_mesh_network is offline phone-to-phone messaging over Bluetooth Low
Energy. Phones relay each other's messages and keep them until someone comes
into range. There is no server and no pairing.

## Guidelines

### Platform setup

* Android: set `minSdk = 26` in `android/app/build.gradle.kts` (or
  `minSdkVersion 26` in `build.gradle`). The build fails without it.
* Android: add exactly one permission to
  `android/app/src/main/AndroidManifest.xml`:
  `<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />`.
  Omit `android:maxSdkVersion` only if the app uses location itself.
* Do not add `BLUETOOTH_SCAN`, `BLUETOOTH_ADVERTISE`, `BLUETOOTH_CONNECT`,
  `BLUETOOTH` or `BLUETOOTH_ADMIN`: the plugin declares them.
* iOS: add `NSBluetoothAlwaysUsageDescription` to `ios/Runner/Info.plist`,
  and `UIBackgroundModes` with `bluetooth-central` and
  `bluetooth-peripheral`.
* iOS: the deployment target must be 13.0 or later. On Flutter 3.32 and
  older an app targets 12.0 by default, and `pod install` then fails with
  "requires a higher minimum iOS deployment version". Set every
  `IPHONEOS_DEPLOYMENT_TARGET` in `ios/Runner.xcodeproj/project.pbxproj` to
  `13.0`, and `platform :ios` in `ios/Podfile` if that line is not
  commented out.
* Do not add `permission_handler` for Bluetooth. Call the static
  `MeshNetwork.requestPermissions()` before `start()`.
* A `StateError` from `start()` or `requestPermissions()` means the platform
  setup is incomplete. Its message names the missing entry and the file. Fix
  the file. Never catch and ignore it.

### The MeshNetwork instance

* Create exactly one `MeshNetwork` for the life of the app, in a service,
  singleton or top-level provider. Never create it in a widget's `build`,
  and not in `initState` of a widget that can be rebuilt. A second instance
  throws `StateError`.
* Let app code receive the `MeshNetwork` through its constructor. Tests can
  then pass a simulated one (see the flutter-mesh-network-testing skill).
* Subscribe to `onMessage` and `onNodeChanged` before calling `start()`.
* `userId` must be unique per device and the same on every start, 1 to 128
  characters (`userName` at most 128). Generate a random id once per
  install and store it. Never use the display name.
* `start()` completes even when Bluetooth is off or permission was refused.
  It does not mean "connected". Read `activeTransports` and follow
  `onActiveTransportsChanged` and `MeshNetwork.radioState` to tell the user.
* Call `stop()` when the user leaves the feature and `start()` again later.
  Call `dispose()` only when the instance is never used again.

### Network key and identifiers

* Give every real app a `networkKey`: exactly 32 random bytes, the same on
  every phone of the network. Any other length throws `ArgumentError`.
* Generate the key with `Random.secure()`, share it out of band (QR code),
  keep it in secure storage. Never hard-code it in source.
* Without a key, anybody in range can read and forge messages. Acceptable
  for a demo only.
* Set your own `bleServiceUuid` and `bleTxCharUuid` (two fresh UUIDs, the
  same on every phone). The defaults are public UUIDs other gadgets use.
  Write them in full 128-bit form (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`);
  a short 16-bit UUID throws `ArgumentError`.

### Things to ask the user instead of deciding

* Commercial apps need a paid `flutter_blue_plus` license. If the app is
  for-profit, tell the user and set `MeshConfig(commercialBleLicense: true)`
  only when they confirm they hold one.
* `TransportType.nearby` is experimental and links same-platform phones
  only. Leave `MeshConfig.transports` at its default unless asked.
* Running in the background on Android needs a foreground service of type
  `connectedDevice`, which the app must add. The package does not.

### What cannot be assumed

* The iOS simulator has no Bluetooth. Verify radio behaviour on physical
  phones.
* Range is tens of metres in the open and a few metres through concrete.

## Examples

### The app's single mesh

```dart
import 'dart:async';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';

/// Owns the app's single mesh. Create it once, for example in main().
class MeshService {
  MeshService(this.mesh);

  /// For production: `MeshService(MeshNetwork(config: meshConfig(key)))`.
  final MeshNetwork mesh;

  /// Returns false when the user refused the permissions.
  Future<bool> start({required String userId, required String userName}) async {
    if (!await MeshNetwork.requestPermissions()) return false;
    await mesh.start(userId: userId, userName: userName);
    return true;
  }

  /// Whether a radio is up right now ("listening").
  bool get isListening => mesh.activeTransports.isNotEmpty;

  /// Emits [isListening] each time it changes.
  Stream<bool> get listening =>
      mesh.onActiveTransportsChanged.map((active) => active.isNotEmpty);

  Future<void> dispose() => mesh.dispose();
}

MeshConfig meshConfig(List<int> networkKey) => MeshConfig(
      networkKey: networkKey,
      // Generate your own two UUIDs; every phone uses the same pair.
      bleServiceUuid: '8f1d0001-5c1b-4b6e-9a53-2f6f1c0a7e11',
      bleTxCharUuid: '8f1d0002-5c1b-4b6e-9a53-2f6f1c0a7e11',
    );
```

### A new network key

```dart
import 'dart:convert';
import 'dart:math';

List<int> newNetworkKey() {
  final random = Random.secure();
  return List<int>.generate(32, (_) => random.nextInt(256));
}

/// Text for a QR code; the other phones decode it with [base64Decode].
String keyAsText(List<int> key) => base64Encode(key);
```

### Telling the user why nothing happens

```dart
import 'package:flutter_mesh_network/flutter_mesh_network.dart';

String? problemFor(RadioState state) => switch (state) {
      RadioState.on => null,
      RadioState.off => 'Turn Bluetooth on.',
      RadioState.unauthorized => 'Allow Bluetooth for this app in Settings.',
      RadioState.unavailable => 'This device has no Bluetooth.',
    };

// MeshNetwork.radioState.listen((s) => showBanner(problemFor(s)));
// On Android, MeshNetwork.requestBluetoothOn() shows the system dialog.
```
