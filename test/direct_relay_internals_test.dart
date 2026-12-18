// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// Port of the reliable-channel and direct parts of the C# TestRelayInternals: the channel driven
// directly, and two players' RelayComms connected directly as a game drives them. No server.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:braincloud/braincloud.dart';
import 'package:braincloud/src/internal/direct/direct_connector.dart';
import 'package:braincloud/src/internal/direct/direct_mesh_transport.dart';
import 'package:braincloud/src/internal/direct/direct_packet.dart';
import 'package:braincloud/src/internal/direct/direct_udp.dart';
import 'package:braincloud/src/internal/direct/relay_reliable_channel.dart';
import 'package:braincloud/src/internal/direct/stun_client.dart';
import 'package:braincloud/src/internal/relay_comms.dart';
import 'package:braincloud/src/internal/server_call.dart';
import 'package:braincloud/src/internal/service_operation.dart';
import 'package:test/test.dart';

/// A RELAY packet as the relay server sends it: length prefix, control byte, 8-byte header, payload.
Uint8List packetOf(bool reliable, bool ordered, int channel, int packetId, int netId, [String payload = 'x']) {
  final body = ascii.encode(payload);
  final data = Uint8List(11 + body.length);
  data[0] = data.length >> 8;
  data[1] = data.length;
  data[2] = RelayComms.RS2CL_RELAY;
  final rh = (reliable ? 0x8000 : 0) | (ordered ? 0x4000 : 0) | ((channel & 0x3) << 12) | (packetId & 0xFFF);
  data[3] = rh >> 8;
  data[4] = rh;
  data[10] = netId; // the low byte of the player mask is the sender
  data.setRange(11, data.length, body);
  return data;
}

int idOf(Uint8List data) => ((data[3] << 8) | data[4]) & 0xFFF;

Future<void> sleep(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

/// Two players' RelayComms connected directly, as a game drives them.
class MeshPair {
  late final RelayComms a, b;
  final List<String> systemA = [], systemB = [];
  final List<String> dataB = [];
  final List<ServerCall> callsA = [], callsB = [];
  int takes = 0;
  late final DirectUdp _a, _b;

  static Future<MeshPair> create({int keepAliveRateSecs = 0, bool directStatusOnA = false}) async {
    final pair = MeshPair();
    pair._a = await DirectUdp.bind();
    pair._b = await DirectUdp.bind();
    final key = Uint8List.fromList(List.generate(16, (i) => i + 1));
    pair.a = pair._comms('1:a:cx', 0, 1, '1:b:cx', pair._a, pair._b, key, keepAliveRateSecs, directStatusOnA);
    pair.b = pair._comms('1:b:cx', 1, 0, '1:a:cx', pair._b, pair._a, key, keepAliveRateSecs, false);
    pair.a.lobbyCallsForTests = pair.callsA.add;
    pair.b.lobbyCallsForTests = pair.callsB.add;
    pair.a.registerSystemCallback((m) => pair.systemA.add(m!['op']));
    pair.b.registerSystemCallback((m) => pair.systemB.add(m!['op']));
    pair.b.registerRelayCallback((netId, data) => pair.dataB.add('$netId:${utf8.decode(data)}'));
    return pair;
  }

  RelayComms _comms(String cx, int netId, int peerNetId, String peerCx, DirectUdp socket, DirectUdp peerSocket,
      Uint8List key, int keepAliveRateSecs, bool directStatus) {
    final client = BrainCloudClient(null);
    // Both take part in direct connect; no RTT, so no network test
    client.rttComms.directConnectProbe.enabled = true;
    final comms = RelayComms(client)
      ..assumeAuthenticatedForTests = true
      ..cxIdForTests = cx
      ..directStatusEnabled = directStatus;
    final peer = DirectPeer(peerCx, peerNetId)..address = StunEndpoint(InternetAddress.loopbackIPv4, peerSocket.port);
    final session = DirectSession(DirectPacket.supportedCiphers[0], netId, {peerNetId: key});
    final connection = DirectConnection('1:lobby:1', socket, session, '1:a:cx', [peer], keepAliveRateSecs);
    var taken = false;
    comms.takeDirectConnectionForTests = (lobbyId) {
      ++takes;
      if (taken || lobbyId != '1:lobby:1') return null;
      taken = true;
      return connection;
    };
    return comms;
  }

  void connect(RelayComms comms) =>
      comms.connect(RelayConnectionType.direct, RelayConnectOptions(false, '', 0, '', '1:lobby:1'), null, null);

  Future<void> pump(int rounds) async {
    for (var i = 0; i < rounds; ++i) {
      a.update();
      b.update();
      await sleep(5);
    }
  }

  void close() {
    _a.close();
    _b.close();
  }

  int stops(List<ServerCall> calls) =>
      calls.where((c) => c.getOperation.value == ServiceOperation.roomStopped.value).length;
}

void main() {
  group('reliable channel, incoming', () {
    late RelayReliableChannel channel;
    late List<int> delivered;
    setUp(() {
      channel = RelayReliableChannel();
      delivered = [];
    });
    void receive(Uint8List data) =>
        expect(channel.receive(data, (netId, packet) => delivered.add(idOf(packet))), ReceiveOutcome.accepted);

    test('ordered reliable is held until the earlier packets arrive', () {
      receive(packetOf(true, true, 0, 2, 1));
      receive(packetOf(true, true, 0, 1, 1));
      expect(delivered, isEmpty);
      receive(packetOf(true, true, 0, 0, 1));
      expect(delivered, [0, 1, 2]);
    });

    test('ordered reliable: a duplicate is dropped', () {
      receive(packetOf(true, true, 0, 0, 1));
      receive(packetOf(true, true, 0, 0, 1));
      receive(packetOf(true, true, 0, 2, 1));
      receive(packetOf(true, true, 0, 2, 1));
      receive(packetOf(true, true, 0, 1, 1));
      expect(delivered, [0, 1, 2]);
    });

    test('ordered reliable: each sender and channel is its own stream', () {
      receive(packetOf(true, true, 0, 0, 1));
      receive(packetOf(true, true, 0, 0, 2));
      receive(packetOf(true, true, 1, 0, 1));
      expect(delivered, [0, 0, 0]);
    });

    test('ordered reliable: too many waiting drops the link', () {
      var outcome = ReceiveOutcome.accepted;
      for (var id = 1; id < 1000 && outcome == ReceiveOutcome.accepted; ++id) {
        outcome = channel.receive(packetOf(true, true, 0, id, 1), (n, p) => delivered.add(idOf(p)));
      }
      expect(outcome, ReceiveOutcome.tooManyOutOfOrder);
      expect(delivered, isEmpty);
    });

    test('ordered unreliable: an older packet is dropped', () {
      receive(packetOf(false, true, 0, 0, 1));
      receive(packetOf(false, true, 0, 3, 1));
      receive(packetOf(false, true, 0, 2, 1));
      receive(packetOf(false, true, 0, 3, 1));
      expect(delivered, [0, 3]);
    });

    test('unordered reliable: a resend is delivered once between players directly', () {
      channel.peerToPeer = true;
      receive(packetOf(true, false, 0, 5, 1));
      receive(packetOf(true, false, 0, 5, 1));
      receive(packetOf(true, false, 0, 5, 2));
      receive(packetOf(true, false, 1, 5, 1));
      receive(packetOf(true, false, 0, 6, 1));
      expect(delivered, [5, 5, 5, 6]);
    });

    test('unordered reliable: ids are forgotten long before a stream wraps round', () {
      channel.peerToPeer = true;
      for (var i = 0; i <= RelayReliableChannel.MAX_PACKET_ID + 1; ++i) {
        receive(packetOf(true, false, 0, i & RelayReliableChannel.MAX_PACKET_ID, 1));
      }
      expect(delivered.length, RelayReliableChannel.MAX_PACKET_ID + 2);
    });

    test('unordered reliable through a relay server is left as it was', () {
      receive(packetOf(true, false, 0, 5, 1));
      receive(packetOf(true, false, 0, 5, 1));
      expect(delivered, [5, 5]);
    });

    test('between players directly, a peer cannot make this player hold without limit', () {
      channel.peerToPeer = true;
      var outcome = ReceiveOutcome.accepted;
      var sent = 0;
      for (var mask = 0; mask < 5000 && outcome == ReceiveOutcome.accepted; ++mask, ++sent) {
        final p = packetOf(true, true, 0, 0, 1)
          ..[7] = mask >> 8
          ..[8] = mask;
        outcome = channel.receive(p, (n, d) => delivered.add(idOf(d)));
      }
      expect(outcome, ReceiveOutcome.tooManyOutOfOrder);
      expect(sent, allOf(greaterThan(4000), lessThan(5000)));

      final legitimate = RelayReliableChannel()..peerToPeer = true;
      for (var mask = 0; mask < 3000; ++mask) {
        final p = packetOf(true, true, 0, 0, 1)
          ..[7] = mask >> 8
          ..[8] = mask;
        expect(legitimate.receive(p, (n, d) {}), ReceiveOutcome.accepted, reason: 'mask $mask');
      }

      final held = RelayReliableChannel()..peerToPeer = true;
      outcome = ReceiveOutcome.accepted;
      sent = 0;
      for (var stream = 0; stream < 3 && outcome == ReceiveOutcome.accepted; ++stream) {
        for (var id = 1; id <= 500 && outcome == ReceiveOutcome.accepted; ++id, ++sent) {
          outcome = held.receive(packetOf(true, true, stream, id, 1), (n, d) {});
        }
      }
      expect(outcome, ReceiveOutcome.tooManyOutOfOrder);
      expect(sent, lessThan(1500));

      final relayed = RelayReliableChannel();
      for (var mask = 0; mask < 1000; ++mask) {
        final p = packetOf(true, true, 0, 1, 1)
          ..[7] = mask >> 8
          ..[8] = mask;
        expect(relayed.receive(p, (n, d) {}), ReceiveOutcome.accepted);
      }
    });

    test('unreliable unordered is always delivered', () {
      receive(packetOf(false, false, 0, 1, 1));
      receive(packetOf(false, false, 0, 1, 1));
      expect(delivered, [1, 1]);
    });

    test('a tracked packet id sets where an ordered stream starts', () {
      channel.setTrackedPacketId(2, 1, 6);
      channel.setTrackedPacketId(2, 1, 6);
      receive(packetOf(true, true, 2, 7, 1));
      expect(delivered, [7]);
    });

    test('tracked packet ids are forgotten on reset', () {
      channel.setTrackedPacketId(0, 1, 6);
      channel.reset();
      receive(packetOf(true, true, 0, 7, 1));
      expect(delivered, isEmpty, reason: 'a new connection starts at packet 0');
    });

    test('packet ids compare across the wrap', () {
      expect(RelayReliableChannel.packetLE(1, 2), isTrue);
      expect(RelayReliableChannel.packetLE(2, 1), isFalse);
      expect(RelayReliableChannel.packetLE(RelayReliableChannel.MAX_PACKET_ID, 0), isTrue);
      expect(RelayReliableChannel.packetLE(0, RelayReliableChannel.MAX_PACKET_ID), isFalse);
    });
  });

  group('reliable channel, outgoing', () {
    test('next packet id counts up per stream and wraps', () {
      final channel = RelayReliableChannel();
      final a = (0x8000 << 48) | 0x100, b = (0x8000 << 48) | 0x200;
      expect(channel.nextPacketId(a), 0);
      expect(channel.nextPacketId(a), 1);
      expect(channel.nextPacketId(b), 0);
      for (var i = 2; i <= RelayReliableChannel.MAX_PACKET_ID; ++i) {
        channel.nextPacketId(a);
      }
      expect(channel.nextPacketId(a), 0);
    });

    test('reliables are resent until acknowledged', () {
      final channel = RelayReliableChannel();
      final sent = <Uint8List>[];
      final packet = Uint8List.fromList([RelayComms.CL2RS_RELAY, 1, 2, 3]);
      channel.trackReliable(42, packet, 0, 0, 1000);
      expect(channel.processResends(1040, (p) {
        sent.add(p);
        return true;
      }), isTrue);
      expect(sent, isEmpty, reason: 'not yet: channel 0 waits 50 ms');
      expect(channel.processResends(1051, (p) {
        sent.add(p);
        return true;
      }), isTrue);
      expect(sent.length, 1);
      expect(identical(sent[0], packet), isTrue);
      channel.acknowledge(42);
      expect(channel.unacknowledgedCount, 0);
      expect(channel.processResends(5000, (p) {
        sent.add(p);
        return true;
      }), isTrue);
      expect(sent.length, 1);
    });

    test('reliables give up after ten seconds', () {
      final channel = RelayReliableChannel();
      channel.trackReliable(42, Uint8List.fromList([RelayComms.CL2RS_RELAY]), 0, 0, 1000);
      expect(channel.processResends(1000 + RelayReliableChannel.RELIABLE_GIVE_UP_MS, (p) => true), isTrue);
      expect(channel.processResends(1001 + RelayReliableChannel.RELIABLE_GIVE_UP_MS, (p) => true), isFalse);
    });
  });

  group('direct, through RelayComms', () {
    final pairs = <MeshPair>[];
    MeshPair track(MeshPair pair) => (pairs..add(pair)).last;
    tearDown(() {
      for (final p in pairs) {
        p.close();
      }
      pairs.clear();
    });

    test('mesh events reach the game in the order they arrived, CONNECT before data', () {
      final comms = RelayComms(BrainCloudClient(null));
      final seen = <String>[];
      comms.registerSystemCallback((m) => seen.add('system'));
      comms.registerRelayCallback((netId, data) => seen.add('relay $netId'));
      comms.onMeshSystem('{"op":"CONNECT","cxId":"1:b:cx","ownerCxId":"1:a:cx","netId":1}');
      comms.onMeshRelay(1, packetOf(false, false, 0, 0, 1));
      comms.update();
      comms.update();
      expect(seen, ['system', 'relay 1']);
    });

    test('connects, sends and ends the match, even when the game leaves at once', () async {
      final pair = track(await MeshPair.create());
      pair.connect(pair.a);
      pair.connect(pair.a); // again, before connecting: the same connection carries on
      pair.connect(pair.b);
      await pair.pump(20);
      expect(pair.a.isConnected && pair.b.isConnected, isTrue);
      expect(pair.a.connectionType, RelayConnectionType.direct);
      expect(pair.a.mesh, isNotNull);
      expect(pair.systemB, ['CONNECT', 'CONNECT']);

      pair.a.send(Uint8List.fromList(utf8.encode('hello')), 1 << 1, true, true, 0);
      await pair.pump(10);
      expect(pair.dataB, ['0:hello']);

      var lost = 0;
      pair.a.mesh!.dropForTests = (to, packet) => packet[0] == DirectMeshTransport.END_MATCH && lost++ < 1;
      pair.a.endMatch({'winner': 'a'});
      pair.a.disconnect();
      await pair.pump(80);
      expect(pair.systemA.last, 'END_MATCH');
      expect(pair.systemB, ['CONNECT', 'CONNECT', 'END_MATCH'], reason: 'no DISCONNECT or MIGRATE_OWNER');
      expect(pair.a.isConnected || pair.b.isConnected, isFalse);
      expect(pair.a.connectionType, RelayConnectionType.invalid);
    });

    test('a player that leaves comes back by connecting to the lobby again', () async {
      final pair = track(await MeshPair.create());
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      expect(pair.a.isConnected && pair.b.isConnected, isTrue);

      pair.b.disconnect();
      await pair.pump(20);
      expect(pair.systemA.last, 'DISCONNECT');
      expect(pair.b.isConnected, isFalse);
      expect(pair.b.resumableDirectLobbyId, '1:lobby:1');

      final takes = pair.takes;
      pair.connect(pair.b);
      await pair.pump(30);
      expect(pair.takes, takes + 1, reason: "asked brainCloud's attempt first, which had nothing");
      expect(pair.b.isConnected, isTrue);
      expect(pair.b.resumableDirectLobbyId, isNull);
      expect(pair.systemA.last, 'CONNECT', reason: 'A takes B back');

      pair.a.send(Uint8List.fromList(utf8.encode('welcome back')), 1 << 1, true, true, 0);
      await pair.pump(10);
      expect(pair.dataB.last, '0:welcome back');
    });

    test('after the match ends nothing is kept to resume', () async {
      final pair = track(await MeshPair.create());
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      pair.a.endMatch({});
      await pair.pump(80);
      expect(pair.a.resumableDirectLobbyId, isNull);
      expect(pair.b.resumableDirectLobbyId, isNull);
    });

    test('resumeDirect only in a running direct match with a peer to retry', () async {
      final pair = track(await MeshPair.create());
      expect(pair.a.resumeDirect(), isFalse, reason: 'no match');
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      expect(pair.a.resumeDirect(), isFalse, reason: 'nobody lost');
    });

    test('DIRECT_STATUS on register, then on changes only, and only when opted in', () async {
      final pair = track(await MeshPair.create(directStatusOnA: true));
      final statuses = <Map<String, dynamic>>[];
      pair.a.registerSystemCallback((m) {
        if (m!['op'] == 'DIRECT_STATUS') statuses.add(m);
      });
      pair.a.update();
      expect(statuses.length, 1, reason: 'the current status, on registering');
      expect(statuses[0]['stage'], RelayComms.STAGE_NONE);

      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(40);
      final connected = statuses.last;
      expect(connected['stage'], RelayComms.STAGE_CONNECTED);
      final peer = (connected['peers'] as List).single;
      expect(peer['state'], DirectPeerStatus.CONNECTED);
      expect(peer['profileId'], 'b');
      expect(statuses.length, lessThan(10), reason: 'changes only, not every frame');

      pair.b.disconnect();
      await pair.pump(20);
      expect((statuses.last['peers'] as List).single['state'], DirectPeerStatus.LEFT);
      expect(pair.systemB, isNot(contains('DIRECT_STATUS')), reason: "B didn't opt in");

      final count = statuses.length;
      pair.a.directStatusEnabled = false;
      pair.connect(pair.b);
      await pair.pump(30);
      expect(statuses.length, count);
    });

    test('a left match is resumable only within the window', () async {
      final pair = track(await MeshPair.create());
      pair.b.resumeWindowMsForTests = 100;
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      pair.b.disconnect();
      await pair.pump(5);
      expect(pair.b.resumableDirectLobbyId, '1:lobby:1');

      await sleep(150);
      await pair.pump(1);
      expect(pair.b.resumableDirectLobbyId, isNull, reason: 'window passed: socket and keys dropped');

      pair.connect(pair.b);
      await pair.pump(10);
      expect(pair.b.isConnected, isFalse);
      expect(pair.systemA.last, 'DISCONNECT', reason: 'A never takes B back');
    });

    test('a left match keeps its path open while resumable', () async {
      final pair = track(await MeshPair.create());
      pair.b.keepMappingMsForTests = 20;
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      pair.b.disconnect();
      await pair.pump(30);
      expect(pair.b.keepMappingsSentForTests, greaterThan(2));
      expect(pair.systemA.last, 'DISCONNECT', reason: 'A drops them unread');

      pair.connect(pair.b);
      await pair.pump(30);
      expect(pair.b.isConnected, isTrue);
      expect(pair.systemA.last, 'CONNECT');
    });

    test('the last to leave stops the room and keeps nothing to resume', () async {
      final pair = track(await MeshPair.create(keepAliveRateSecs: 30));
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      pair.b.disconnect();
      await pair.pump(1);
      await sleep(DirectMeshTransport.LEAVE_LINGER_MS + 100);
      await pair.pump(5);
      expect(pair.b.resumableDirectLobbyId, '1:lobby:1', reason: 'A still playing');

      pair.a.disconnect();
      await pair.pump(80);
      expect(pair.stops(pair.callsA), 1);
      expect(pair.a.resumableDirectLobbyId, isNull, reason: 'brainCloud has ended the match');
    });

    test('players leaving together stop the lobby once', () async {
      final pair = track(await MeshPair.create(keepAliveRateSecs: 30));
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      expect(pair.a.isConnected && pair.b.isConnected, isTrue);
      pair.a.disconnect();
      pair.b.disconnect();
      await pair.pump(80);
      expect(pair.a.isConnected || pair.b.isConnected, isFalse);
      final stopsA = pair.stops(pair.callsA), stopsB = pair.stops(pair.callsB);
      expect(stopsA + stopsB, 1, reason: 'brainCloud gets it once');
      expect(stopsA, 1, reason: 'from the lowest net id');
    });

    test('connect while connected directly is ignored, as in C#', () async {
      final pair = track(await MeshPair.create());
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      expect(pair.a.isConnected, isTrue);
      final mesh = pair.a.mesh;
      var called = false;
      pair.a.connect(RelayConnectionType.direct, RelayConnectOptions(false, '', 0, '', '1:other:1'),
          (_) => called = true, (s, r, e) => called = true);
      pair.a.connect(RelayConnectionType.websocket, RelayConnectOptions(false, 'relay.example', 9000, '', '1:lobby:1'),
          (_) => called = true, (s, r, e) => called = true);
      await pair.pump(10);
      expect(pair.a.mesh, same(mesh));
      expect(pair.a.connectionType, RelayConnectionType.direct);
      expect(called, isFalse);
      expect(pair.systemB, ['CONNECT', 'CONNECT'], reason: 'B never lost A');
    });

    test('resetCommunication closes a match kept to resume', () async {
      final pair = track(await MeshPair.create());
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      pair.b.disconnect();
      await pair.pump(5);
      expect(pair.b.resumableDirectLobbyId, '1:lobby:1');
      pair.b.dispose();
      expect(pair.b.resumableDirectLobbyId, isNull);
      expect(pair._b.isClosed, isTrue);
    });

    test('a resume ticket whose socket died is dropped', () async {
      final pair = track(await MeshPair.create());
      pair.connect(pair.a);
      pair.connect(pair.b);
      await pair.pump(20);
      pair.b.disconnect();
      await pair.pump(5);
      pair._b.killForTests();
      await pair.pump(1);
      expect(pair.b.resumableDirectLobbyId, isNull);
    });

    test('CONNECT and MIGRATE_OWNER without an owner do not throw or drop later events', () {
      final comms = RelayComms(BrainCloudClient(null))..cxIdForTests = '1:a:cx';
      final ops = <String>[];
      comms.registerSystemCallback((m) => ops.add(m!['op']));
      comms.onMeshSystem('{"op":"CONNECT","cxId":"1:a:cx","netId":0}');
      comms.onMeshSystem('{"op":"MIGRATE_OWNER"}');
      comms.onMeshSystem('{"op":"CONNECT","cxId":"1:b:cx","ownerCxId":"1:b:cx","netId":1}');
      comms.update();
      expect(ops, ['CONNECT', 'MIGRATE_OWNER', 'CONNECT']);
      expect(comms.getOwnerCxId(), '');
    });

    test('connect direct with nothing taken over fails with a message', () async {
      final failures = <Object?>[];
      final comms = RelayComms(BrainCloudClient(null))..assumeAuthenticatedForTests = true;
      comms.takeDirectConnectionForTests = (_) => null;
      comms.connect(RelayConnectionType.direct, RelayConnectOptions(false, '', 0, '', 'nope'), null,
          (s, r, e) => failures.add(e));
      comms.update();
      expect(failures.single.toString(), contains('no direct connection for lobby nope'));
      expect(comms.connectionType, RelayConnectionType.invalid);
    });
  });
}
