// The SQLite store on a real SQLite: every statement it runs, and a database
// written by 0.1.3 opened by this version.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/src/storage/mesh_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

MeshMessage _message(
  String id, {
  String? to,
  MessageType type = MessageType.text,
  MessagePriority priority = MessagePriority.normal,
  String payload = 'selam',
  required DateTime at,
  Duration ttl = const Duration(hours: 6),
  double? latitude,
  double? longitude,
}) =>
    MeshMessage(
      id: id,
      senderId: 'ada',
      senderName: 'Ada',
      targetId: to,
      type: type,
      priority: priority,
      payload: payload,
      latitude: latitude,
      longitude: longitude,
      hopCount: 1,
      createdAt: at,
      expiresAt: at.add(ttl),
      visitedNodes: const ['ada', 'bob'],
    );

void main() {
  late Directory dir;
  late SqliteMeshStore store;
  final now = DateTime.now();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('mesh_store_');
    await databaseFactory.setDatabasesPath(dir.path);
    store = SqliteMeshStore('mesh.db');
  });

  tearDown(() async {
    await store.close();
    await dir.delete(recursive: true);
  });

  Future<List<String>> ids(Future<List<MeshMessage>> messages) async =>
      [for (final m in await messages) m.id];

  test('a message comes back as it was stored, once', () async {
    const payload = 'ğüşİ 😀 "tırnak" \\ \n sekme\t';
    final message = _message('a',
        to: 'cy', at: now, payload: payload, latitude: 41.01, longitude: 28.97);
    expect(await store.insertMessage(message), isTrue);
    expect(await store.insertMessage(_message('a', at: now, payload: 'kopya')),
        isFalse,
        reason: 'the id is taken: the copy is not stored');

    final back = (await store.getMessages()).single;
    expect(back.payload, payload);
    expect(back.senderId, 'ada');
    expect(back.senderName, 'Ada');
    expect(back.targetId, 'cy');
    expect(back.type, MessageType.text);
    expect(back.priority, MessagePriority.normal);
    expect([back.latitude, back.longitude], [41.01, 28.97]);
    expect([back.hopCount, back.maxHops], [1, 10]);
    expect(back.createdAt, now);
    expect(back.expiresAt, now.add(const Duration(hours: 6)));
    expect(back.visitedNodes, ['ada', 'bob']);
  });

  test('history is filtered by type and limit, newest first', () async {
    final minute = const Duration(minutes: 1);
    await store.insertMessage(_message('old', at: now.subtract(minute * 2)));
    await store.insertMessage(_message('sos',
        at: now.subtract(minute),
        type: MessageType.sos,
        priority: MessagePriority.critical));
    await store.insertMessage(_message('new', at: now));
    await store.insertMessage(_message('cmd',
        at: now, type: MessageType.command, payload: 'x' * 16384));

    expect(await ids(store.getMessages()), ['new', 'sos', 'old'],
        reason: 'text and SOS unless asked otherwise');
    expect(await ids(store.getMessages(limit: 1)), ['new']);
    expect(await ids(store.getMessages(types: [MessageType.command])), ['cmd']);
    expect(
        (await store.getMessages(types: [MessageType.command])).single.payload,
        hasLength(16384));
    expect(await store.getMessages(types: []), isEmpty);
  });

  test('live messages are the unexpired ones, most urgent first', () async {
    final hour = const Duration(hours: 1);
    await store.insertMessage(_message('expired', at: now.subtract(hour * 7)));
    await store.insertMessage(_message('text', at: now.subtract(hour)));
    await store.insertMessage(_message('beacon',
        at: now,
        type: MessageType.beacon,
        priority: MessagePriority.low,
        ttl: const Duration(minutes: 10)));
    await store.insertMessage(_message('sos',
        at: now.subtract(hour * 2),
        type: MessageType.sos,
        priority: MessagePriority.critical,
        ttl: hour * 24));

    expect(await ids(store.getLiveMessages(now)), ['sos', 'text', 'beacon']);
    expect(await ids(store.getLiveMessages(now, limit: 1)), ['sos']);
    expect(await ids(store.getLiveMessages(now.add(hour))), ['sos', 'text'],
        reason: 'the beacon has expired by then');
  });

  test('old messages and stale nodes are deleted, the rest stays', () async {
    final day = const Duration(days: 1);
    await store.insertMessage(_message('old', at: now.subtract(day * 2)));
    await store.insertMessage(_message('new', at: now));
    expect(await store.deleteMessagesCreatedBefore(now.subtract(day)), 1);
    expect(await ids(store.getMessages()), ['new']);

    await store.upsertNode(MeshNode(
        id: 'bob',
        name: 'Bob',
        lastSeen: now,
        latitude: 1.5,
        longitude: 2.5,
        connectionType: TransportType.nearby,
        signalStrength: -60));
    await store.upsertNode(MeshNode(
        id: 'bob', name: 'Bobby', status: NodeStatus.sos, lastSeen: now));
    await store.upsertNode(
        MeshNode(id: 'gone', name: 'Gone', lastSeen: now.subtract(day * 8)));
    expect(await store.deleteNodesSeenBefore(now.subtract(day * 7)), 1);

    final bob = (await store.getAllNodes()).single;
    expect([bob.id, bob.name, bob.status], ['bob', 'Bobby', NodeStatus.sos],
        reason: 'the newer state replaced the older one');
    expect(bob.lastSeen, now);
  });

  test('a node comes back as it was stored', () async {
    await store.upsertNode(MeshNode(
        id: 'bob',
        name: 'Bob',
        lastSeen: now,
        latitude: 1.5,
        longitude: 2.5,
        connectionType: TransportType.nearby,
        signalStrength: -60));
    final bob = (await store.getAllNodes()).single;
    expect([bob.latitude, bob.longitude], [1.5, 2.5]);
    expect(bob.connectionType, TransportType.nearby);
    expect(bob.signalStrength, -60);
    expect(bob.status, NodeStatus.active);
  });

  test('a closed store opens again on its next use', () async {
    await store.insertMessage(_message('a', at: now));
    await store.close();
    expect(await ids(store.getMessages()), ['a']);
    expect(await ids(SqliteMeshStore('mesh.db').getMessages()), ['a'],
        reason: 'it is on disk: another instance reads it');
  });

  test('a database written by 0.1.3 keeps its messages', () async {
    // The schema of 0.1.3 (version 1), and rows as its toDbMap() wrote them:
    // type and priority by index, dates as local ISO-8601 text, the route as
    // JSON. Its type indices were text 0, location 1, sos 2.
    final old = await databaseFactory.openDatabase(
      p.join(dir.path, 'old.db'),
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE messages (
              id            TEXT PRIMARY KEY,
              senderId      TEXT NOT NULL,
              senderName    TEXT NOT NULL,
              targetId      TEXT,
              type          INTEGER NOT NULL,
              priority      INTEGER NOT NULL,
              payload       TEXT NOT NULL,
              latitude      REAL,
              longitude     REAL,
              hopCount      INTEGER NOT NULL DEFAULT 0,
              maxHops       INTEGER NOT NULL DEFAULT 10,
              createdAt     TEXT NOT NULL,
              expiresAt     TEXT NOT NULL,
              visitedNodes  TEXT NOT NULL DEFAULT '[]'
            )
          ''');
          await db.execute(
              'CREATE INDEX idx_messages_created ON messages(createdAt)');
          await db.execute('CREATE INDEX idx_messages_type ON messages(type)');
          await db.execute('''
            CREATE TABLE nodes (
              id              TEXT PRIMARY KEY,
              name            TEXT NOT NULL,
              role            INTEGER NOT NULL DEFAULT 0,
              status          INTEGER NOT NULL DEFAULT 0,
              latitude        REAL,
              longitude       REAL,
              batteryLevel    REAL,
              connectionType  INTEGER,
              lastSeen        TEXT NOT NULL,
              signalStrength  INTEGER NOT NULL DEFAULT 0
            )
          ''');
        },
      ),
    );
    Map<String, Object?> row(String id, int type, int priority, DateTime at,
            {double? latitude}) =>
        {
          'id': id,
          'senderId': 'AA:BB:CC:DD:EE:FF',
          'senderName': 'Eski Telefon',
          'type': type,
          'priority': priority,
          'payload': 'eski',
          if (latitude != null) 'latitude': latitude,
          if (latitude != null) 'longitude': 29.0,
          'hopCount': 1,
          'maxHops': 10,
          'createdAt': at.toIso8601String(),
          'expiresAt': at.add(const Duration(hours: 24)).toIso8601String(),
          'visitedNodes': jsonEncode(['AA:BB:CC:DD:EE:FF']),
        };
    final hour = const Duration(hours: 1);
    await old.insert('messages', row('text', 0, 1, now.subtract(hour * 30)));
    await old.insert(
        'messages', row('location', 1, 0, now.subtract(hour), latitude: 39.9));
    await old.insert(
        'messages', row('sos', 2, 3, now.subtract(hour), latitude: 41.0));
    await old.insert('nodes', {
      'id': 'AA:BB:CC:DD:EE:FF',
      'name': 'Eski Telefon',
      'role': 2,
      'status': 3,
      'batteryLevel': 0.5,
      'connectionType': 1,
      'lastSeen': now.toIso8601String(),
      'signalStrength': -70,
    });
    await old.close();

    final upgraded = SqliteMeshStore('old.db');
    addTearDown(upgraded.close);
    final history = await upgraded.getMessages(types: MessageType.values);
    expect({
      for (final m in history) m.id: m.type
    }, {
      'text': MessageType.text,
      'location': MessageType.location,
      'sos': MessageType.sos,
    });
    final sos = history.firstWhere((m) => m.id == 'sos');
    expect(sos.priority, MessagePriority.critical);
    expect([sos.latitude, sos.longitude], [41.0, 29.0]);
    expect(sos.visitedNodes, ['AA:BB:CC:DD:EE:FF']);
    expect(await ids(upgraded.getLiveMessages(now)), isEmpty,
        reason: 'history, not traffic: an SOS of 0.1.x is not raised again');

    expect(await upgraded.getAllNodes(), isEmpty,
        reason: '0.1.x keyed nodes by Bluetooth address: they start clean');
    await upgraded.upsertNode(MeshNode(id: 'bob', name: 'Bob', lastSeen: now));
    expect((await upgraded.getAllNodes()).single.id, 'bob');
    expect(await upgraded.insertMessage(_message('new', at: now)), isTrue);
  });
}
