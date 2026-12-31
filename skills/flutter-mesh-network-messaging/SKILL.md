---
name: flutter-mesh-network-messaging
description: >-
  Use when sending or receiving with flutter_mesh_network: text messages,
  application commands and acknowledgements, SOS, positions, delivery
  state ("did it go out"), the list of nearby users, and the mistakes that
  cause duplicate, missing or blocked messages.
---

# Message over flutter_mesh_network

## Guidelines

### Receiving

* `onMessage` also reports the messages this device sends. Skip them with
  `if (m.senderId == mesh.userId) return;` unless you want the echo.
* Every message arrives once per device. Use `MeshMessage.id` as its key.
* Treat `payload` as untrusted input: decode JSON inside `try`, check types,
  ignore what you do not understand. Never `as`-cast decoded JSON.
* `MeshMessage.createdAt` is the sender's clock and may be wrong. Order a
  conversation by arrival, or accept small disorder.
* `hopCount` is 0 for a message heard directly from its sender.
* `getMessages()` returns what this user sent and received for about a day
  (`MeshConfig.maxAge`). It is not an archive: keep what the app must not
  lose in your own model.

### Sending

* Payloads are strings of at most `MeshConfig.maxPayloadBytes` UTF-8 bytes
  (16 KiB by default, 48 KiB at most). Larger ones throw `ArgumentError`,
  and so does a smaller one made mostly of quotes, backslashes or control
  characters, which grow when encoded. Do not send files or images.
* Sending while the mesh is not running throws `StateError`.
* A send future completes after the first delivery round, which can take
  seconds. Never block the UI on it: update the screen from `onMessage`.
* Do not write retry loops or resend timers. The mesh keeps a message and
  offers it to every phone that appears until it expires. Sending again
  creates a second message.
* `targetId` is the recipient's `userId`. A directed message is relayed by
  other phones and reported only on the recipient's `onMessage`. It is not
  private from other holders of the network key. Pass `null` (or leave it
  out) for everyone; an empty string throws `ArgumentError`.
* Use `sendText` for human text and `sendCommand` for application data
  (JSON). Commands are high priority and live at most
  `MeshConfig.commandTtl` (10 minutes by default).
* Reserve `MessagePriority.critical` for alarms: it overtakes everything
  else. Give routine status traffic `MessagePriority.low`, a small
  `maxHops` and a short `ttl`.

### Delivery state

* There is no delivery guarantee. `isAccepted(id)` and `onMessageAccepted`
  mean "a phone in range took the message": show it as "sent".
* Only the recipient can confirm arrival. For anything that must be
  confirmed, have the recipient answer with `sendCommand(..., targetId:
  m.senderId)` carrying the original `id`.
* `pendingCount` is the number of this user's own messages still waiting
  for a first phone.
* `isAccepted` forgets after a restart. Store "sent" in your own model.

### People nearby

* `knownNodes` is keyed by `userId`. `MeshNode.isOnline()` means "heard
  from in the last five minutes", directly or through relays.
* `neighborCount` counts phones in direct radio range right now.
* `MeshNode.lastSighted` is the last direct radio contact; `lastSeen` also
  moves when a relayed message arrives.
* To guide a user towards a teammate, call
  `startPeerTracking(nodeId: id)`, read `signalStrength` and `signalAt`
  from `onNodeChanged`, and always call `stopPeerTracking()` afterwards: it
  costs battery.

### SOS and positions

* `sendSos` works without a position. It switches to the emergency
  strategy until `cancelSos()`, which you must call to clear the alarm on
  other phones.
* Receivers see `MessageType.sos` and `MessageType.sosCancel` on
  `onMessage`, and `NodeStatus.sos` on the node.
* `broadcastLocation` beacons are low priority and travel three hops. Send
  them on a timer of 30 seconds or more, never in a loop. Phones keep only
  a user's newest beacon for those that come into range later.

### Sharing Bluetooth with other code

* If the app scans with `flutter_blue_plus` itself, wrap that work in
  `mesh.withBleScanPaused(() => ...)`. Never call
  `FlutterBluePlus.startScan` or `stopScan` outside it while the mesh runs.

## Examples

### Chat with a "sent" tick

```dart
import 'dart:async';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';

class ChatMessage {
  ChatMessage(this.id, this.from, this.text, {required this.mine, this.sent = false});
  final String id, from, text;
  final bool mine;
  bool sent;
}

class Chat {
  Chat(this.mesh) {
    _subs = [
      mesh.onMessage.listen(_onMessage),
      mesh.onMessageAccepted.listen((m) => _byId[m.id]?.sent = true),
    ];
  }

  final MeshNetwork mesh;
  final messages = <ChatMessage>[];
  final _byId = <String, ChatMessage>{};
  late final List<StreamSubscription<MeshMessage>> _subs;

  void _onMessage(MeshMessage m) {
    if (m.type != MessageType.text || _byId.containsKey(m.id)) return;
    final entry = ChatMessage(m.id, m.senderName, m.payload, mine: m.senderId == mesh.userId);
    _byId[m.id] = entry;
    messages.add(entry);
  }

  /// Shows up through [_onMessage] at once; do not await this in the UI.
  Future<void> send(String text) => mesh.sendText(text);

  Future<void> close() async {
    for (final s in _subs) {
      await s.cancel();
    }
  }
}
```

### A command that is confirmed by its recipients

```dart
import 'dart:convert';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';

class Alarm {
  Alarm(this.mesh, {required this.onAlarm}) {
    mesh.onMessage.listen(_onMessage);
  }

  final MeshNetwork mesh;
  final void Function(String fromUserId) onAlarm;

  /// User ids that confirmed each alarm, by alarm message id.
  final confirmedBy = <String, Set<String>>{};

  Future<String> raise() async {
    final m = await mesh.sendCommand(
      jsonEncode({'type': 'alarm'}),
      priority: MessagePriority.critical,
    );
    // sendCommand completes after the first round over the radio: a
    // confirmation can be here already.
    confirmedBy.putIfAbsent(m.id, () => {});
    return m.id;
  }

  void _onMessage(MeshMessage m) {
    if (m.type != MessageType.command || m.senderId == mesh.userId) return;
    final Object? body;
    try {
      body = jsonDecode(m.payload);
    } on FormatException {
      return;
    }
    if (body is! Map) return;
    final of = body['of'];
    if (body['type'] == 'alarm') {
      onAlarm(m.senderId);
      mesh.sendCommand(jsonEncode({'type': 'ack', 'of': m.id}), targetId: m.senderId);
    } else if (body['type'] == 'ack' && of is String) {
      confirmedBy.putIfAbsent(of, () => {}).add(m.senderId);
    }
  }
}
```

### Who is here

```dart
import 'package:flutter_mesh_network/flutter_mesh_network.dart';

List<MeshNode> peopleHere(MeshNetwork mesh) =>
    mesh.knownNodes.values.where((n) => n.isOnline()).toList()
      ..sort((a, b) => a.name.compareTo(b.name));
```
