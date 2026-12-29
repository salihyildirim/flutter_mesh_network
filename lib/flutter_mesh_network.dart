/// Offline mesh networking for Flutter: device-to-device messaging over
/// Bluetooth LE (and optionally Wi-Fi Aware / MultipeerConnectivity), with
/// no internet or cellular infrastructure.
library;

export 'src/config.dart';
export 'src/logger.dart' show MeshLogger;
export 'src/mesh_network.dart';
export 'src/models/device_sighting.dart';
export 'src/models/enums.dart';
export 'src/models/mesh_message.dart';
export 'src/models/mesh_node.dart';
export 'src/protocol/codec.dart' show MeshCodec;
export 'src/protocol/frame.dart' show Frame, FrameReader;
export 'src/storage/mesh_store.dart' show MeshStore, MemoryMeshStore;
export 'src/transport/ble_transport.dart' show BleStatus;
export 'src/transport/transport.dart' show MeshTransport, PeerSighting;
