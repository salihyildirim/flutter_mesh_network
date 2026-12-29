import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';

void main() => runApp(const ExampleApp());

/// Minimal chat over the mesh. Every phone running this example with the
/// same demo key joins the same network; nothing else can read it.
class ExampleApp extends StatefulWidget {
  const ExampleApp({super.key});

  @override
  State<ExampleApp> createState() => _ExampleAppState();
}

class _ExampleAppState extends State<ExampleApp> {
  // A real app distributes its key out of band (QR code, pre-shared, …).
  static final _demoKey = List<int>.generate(32, (i) => i * 37 % 256);

  // Stable within this run; a real app stores one id per install.
  final _userId = 'u${Random.secure().nextInt(1 << 30)}';

  late final _mesh = MeshNetwork(
    config: MeshConfig(serviceName: 'mesh-demo', networkKey: _demoKey),
  );

  final _messages = <MeshMessage>[];

  /// Own messages a phone in range has taken.
  final _sent = <String>{};
  final _subs = <StreamSubscription<Object?>>[];
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _subs
      ..add(
        _mesh.onMessage.listen((m) => setState(() => _messages.insert(0, m))),
      )
      ..add(
        _mesh.onMessageAccepted.listen((m) => setState(() => _sent.add(m.id))),
      )
      ..add(_mesh.onNodeChanged.listen((_) => setState(() {})))
      ..add(MeshNetwork.bluetoothState.listen((_) => setState(() {})));
  }

  Future<void> _toggle() async {
    try {
      if (_running) {
        await _mesh.stop();
      } else {
        if (!await MeshNetwork.requestPermissions()) {
          _snack('Bluetooth permission denied.');
          return;
        }
        await _mesh.start(
          userId: _userId,
          userName: 'Demo ${_userId.substring(1, 5)}',
        );
        if (_mesh.activeTransports.isEmpty) {
          _snack(
            'Mesh is running but no radio is up: turn Bluetooth on and grant permissions.',
          );
        }
      }
      setState(() => _running = _mesh.isRunning);
    } catch (e) {
      _snack('Mesh ${_running ? 'stop' : 'start'} failed: $e');
    }
  }

  Future<void> _send() async {
    try {
      await _mesh.sendText(
        'Hello from $_userId at ${TimeOfDay.now().format(context)}',
      );
      _snack(
        'Sent · ${_mesh.neighborCount} in range, ${_mesh.pendingCount} waiting',
      );
    } catch (e) {
      _snack('Send failed: $e');
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _mesh.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          appBar: AppBar(
            title: Text(
              _running
                  ? 'Mesh · ${_mesh.neighborCount} in range · ${_mesh.onlineNodeCount} known'
                  : 'Mesh offline',
            ),
            actions: [
              IconButton(
                icon: Icon(_running ? Icons.stop : Icons.play_arrow),
                onPressed: _toggle,
              ),
            ],
          ),
          body: _messages.isEmpty
              ? const Center(child: Text('No messages yet'))
              : ListView.builder(
                  itemCount: _messages.length,
                  itemBuilder: (_, i) {
                    final m = _messages[i];
                    final mine = m.senderId == _mesh.userId;
                    return ListTile(
                      leading: Icon(
                        m.type == MessageType.sos
                            ? Icons.warning
                            : Icons.message,
                        color: m.type == MessageType.sos ? Colors.red : null,
                      ),
                      title: Text(m.payload),
                      subtitle: Text(
                        mine
                            ? (_sent.contains(m.id)
                                  ? 'me · sent'
                                  : 'me · waiting for a phone in range')
                            : '${m.senderName} · ${m.hopCount} hops',
                      ),
                    );
                  },
                ),
          floatingActionButton: _running
              ? FloatingActionButton(
                  onPressed: _send,
                  child: const Icon(Icons.send),
                )
              : null,
        ),
      ),
    );
  }
}
