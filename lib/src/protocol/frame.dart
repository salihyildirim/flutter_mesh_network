import 'dart:typed_data';

/// Length-prefixed frames: how a message survives transports that split it
/// into arbitrary chunks (a BLE write carries at most MTU − 3 bytes).
///
/// Layout: `0x4D 'M'`, version, body length (uint32, big-endian), body.
///
/// The old approach of "a message is complete when the bytes look like a
/// whole JSON object" broke whenever a chunk happened to end on a `}`
/// inside the payload; an explicit length cannot be fooled.
abstract final class Frame {
  /// First byte of every frame.
  static const magic = 0x4D;

  /// Wire protocol version. Devices drop frames of other versions.
  static const version = 2;

  /// Bytes before the body.
  static const headerLength = 6;

  /// Upper bound for a frame body, whatever the configuration says: a
  /// sender cannot make a receiver buffer more than this.
  static const maxBodyLength = 64 * 1024;

  /// Wraps [body] into a frame.
  static Uint8List wrap(List<int> body) {
    if (body.length > maxBodyLength) {
      throw ArgumentError.value(body.length, 'body', 'Frame body too large');
    }
    final frame = Uint8List(headerLength + body.length)
      ..[0] = magic
      ..[1] = version;
    ByteData.sublistView(frame).setUint32(2, body.length);
    frame.setRange(headerLength, frame.length, body);
    return frame;
  }
}

/// Reassembles frames from the chunks of a single sender, in order.
///
/// Garbage (wrong magic or version, impossible length) discards the buffer
/// instead of waiting forever; a frame that stops arriving half-way is
/// dropped when the next chunk comes after [staleAfter] — the sender gave
/// up on it, and gluing a new frame onto its remains would corrupt both.
class FrameReader {
  FrameReader({
    this.maxBodyLength = Frame.maxBodyLength,
    this.staleAfter = const Duration(seconds: 10),
  });

  final int maxBodyLength;
  final Duration staleAfter;

  Uint8List _buffer = Uint8List(0);
  DateTime? _lastChunkAt;

  /// Bytes waiting for the rest of their frame.
  int get pending => _buffer.length;

  /// Adds [chunk] and returns the bodies of all frames it completed.
  List<Uint8List> add(List<int> chunk, {DateTime? now}) {
    final at = now ?? DateTime.now();
    final last = _lastChunkAt;
    if (_buffer.isNotEmpty && last != null && at.difference(last) > staleAfter) {
      _buffer = Uint8List(0);
    }
    _lastChunkAt = at;
    _buffer = _buffer.isEmpty
        ? Uint8List.fromList(chunk)
        : (BytesBuilder(copy: false)
              ..add(_buffer)
              ..add(chunk))
            .takeBytes();

    final bodies = <Uint8List>[];
    while (_buffer.length >= Frame.headerLength) {
      final length = ByteData.sublistView(_buffer).getUint32(2);
      if (_buffer[0] != Frame.magic ||
          _buffer[1] != Frame.version ||
          length > maxBodyLength) {
        _buffer = Uint8List(0); // not a frame we can read: resynchronise
        break;
      }
      final end = Frame.headerLength + length;
      if (_buffer.length < end) break;
      bodies.add(Uint8List.sublistView(_buffer, Frame.headerLength, end));
      _buffer = Uint8List.sublistView(_buffer, end);
    }
    return bodies;
  }

  /// Forgets any partial frame (e.g. the sender disconnected).
  void reset() {
    _buffer = Uint8List(0);
    _lastChunkAt = null;
  }
}
