// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// Port of the C# TestDirectMesh: the direct mesh with no server, two to four players on localhost,
// each with what a successful attempt hands over, and a clock the test moves on.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:braincloud/braincloud.dart';
import 'package:braincloud/src/internal/direct/direct_connector.dart';
import 'package:braincloud/src/internal/direct/direct_mesh_transport.dart';
import 'package:braincloud/src/internal/direct/direct_packet.dart';
import 'package:braincloud/src/internal/direct/direct_udp.dart';
import 'package:braincloud/src/internal/direct/stun_client.dart';
import 'package:braincloud/src/internal/server_call.dart';
import 'package:braincloud/src/internal/service_operation.dart';
import 'package:test/test.dart';

const LOBBY = '24223:directLobby:1';
const CX = ['24223:a:cx', '24223:b:cx', '24223:c:cx', '24223:d:cx'];
final CIPHER = DirectPacket.supportedCiphers[0];
final LOOPBACK = InternetAddress.loopbackIPv4;

class Listener implements DirectMeshListener {
  final List<Map<String, dynamic>> system = [];
  final List<(int, Uint8List)> relay = [];
  final List<String> errors = [];

  @override
  void onMeshSystem(String json) => system.add(jsonDecode(json) as Map<String, dynamic>);

  // What RelayComms passes to the game: without the length prefix, RELAY byte and header
  @override
  void onMeshRelay(int netId, Uint8List packet) => relay.add((netId, packet.sublist(11)));

  @override
  void onMeshError(String message) => errors.add(message);

  Iterable<Map<String, dynamic>> ops(String op) => system.where((m) => m['op'] == op);

  List<String> texts(int from) => [for (final (n, d) in relay) if (n == from) utf8.decode(d)];
}

class Node {
  final int netId;
  final DirectUdp socket;
  late DirectSession session;
  late DirectMeshTransport mesh;
  late DirectConnection connection;
  final Listener listener = Listener();
  final List<ServerCall> sent = [];
  bool paused = false;
  Node(this.netId, this.socket);

  StunEndpoint get endPoint => StunEndpoint(LOOPBACK, socket.port);

  Iterable<ServerCall> calls(ServiceOperation op) => sent.where((c) => c.getOperation.value == op.value);

  /// Sends a packet to [to] sealed with this player's own key, from this player's socket.
  void sendRaw(Node to, List<int> packet) =>
      socket.send(session.senderFor(to.netId).seal(Uint8List.fromList(packet), 0, packet.length), to.endPoint);
}

Uint8List pairKey(int a, int b) {
  final low = a < b ? a : b, high = a < b ? b : a;
  return Uint8List.fromList(List.generate(16, (i) => (low * 40 + high * 7 + i + 1) & 0xff));
}

Uint8List text(String s) => Uint8List.fromList(utf8.encode(s));
int bit(int netId) => 1 << netId;
const TO_ALL_PLAYERS = 0x000000FFFFFFFFFF;

/// Datagram lengths waiting on a socket, read off.
List<int> drain(DirectUdp socket) => [for (Datagram? d = socket.receive(); d != null; d = socket.receive()) d.data.length];

List<Datagram> drainRaw(RawDatagramSocket s) => [for (Datagram? d = s.receive(); d != null; d = s.receive()) d];

void main() {
  final nodes = <Node>[];
  final extra = <RawDatagramSocket>[];
  var now = 1000000;

  tearDown(() {
    for (final node in nodes) {
      node.mesh.closeNow();
      node.socket.close();
    }
    for (final s in extra) {
      s.close();
    }
    nodes.clear();
    extra.clear();
  });

  Future<RawDatagramSocket> newSocket() async {
    final s = await RawDatagramSocket.bind(LOOPBACK, 0);
    extra.add(s);
    return s;
  }

  /// [count] players (net ids from 0, owner 0), each with what a successful attempt hands over. Not started.
  Future<List<Node>> lobby(int count,
      {int keepAliveRateSecs = 0, void Function(List<Node>)? beforeMesh}) async {
    final all = <Node>[];
    for (var i = 0; i < count; ++i) {
      all.add(Node(i, await DirectUdp.bind()));
    }
    for (final node in all) {
      final keys = <int, Uint8List>{};
      final peers = <DirectPeer>[];
      for (final other in all) {
        if (other == node) continue;
        keys[other.netId] = pairKey(node.netId, other.netId);
        peers.add(DirectPeer(CX[other.netId], other.netId)
          ..address = other.endPoint
          ..reached = true);
      }
      node.session = DirectSession(CIPHER, node.netId, keys);
      node.connection = DirectConnection(LOBBY, node.socket, node.session, CX[0], peers, keepAliveRateSecs);
    }
    beforeMesh?.call(all);
    for (final node in all) {
      node.mesh = DirectMeshTransport(node.connection, CX[node.netId], node.listener, null, node.sent.add);
    }
    nodes.addAll(all);
    return all;
  }

  void startAll(Iterable<Node> ns) {
    for (final n in ns) {
      n.mesh.start(now);
    }
  }

  /// Updates every node not paused, [rounds] times, moving the clock on [stepMs] each round.
  Future<void> pump([int rounds = 20, int stepMs = 10]) async {
    for (var i = 0; i < rounds; ++i) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      now += stepMs;
      for (final node in List.of(nodes)) {
        if (!node.paused) node.mesh.update(now);
      }
    }
  }

  /// Runs closing meshes until done, the others idle, as RelayComms does after close.
  Future<void> pumpClosing(List<Node> ns, [int rounds = 40, List<Node> updating = const []]) async {
    for (var i = 0; i < rounds; ++i) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      now += 50;
      for (final node in ns) {
        if (!node.mesh.isClosed) node.mesh.updateClosing(now);
      }
      for (final node in updating) {
        node.mesh.update(now);
      }
    }
  }

  test('each player raises CONNECT for itself first, then for each peer as it connects', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    for (final node in ns) {
      final connects = node.listener.ops('CONNECT').toList();
      expect(connects.length, 2, reason: 'net id ${node.netId}');
      expect(connects[0]['cxId'], CX[node.netId], reason: 'itself first, as the relay sends it');
      expect(connects[0]['netId'], node.netId);
      expect(connects[0]['ownerCxId'], CX[0]);
      expect(connects[1]['cxId'], CX[1 - node.netId]);
      expect(connects[1]['netId'], 1 - node.netId);
      expect(connects[1]['ownerCxId'], CX[0]);
      expect(node.mesh.roundTripMs, greaterThanOrEqualTo(0), reason: 'the pings measured it');
    }
  });

  test('game data reaches only the players addressed, with the sender\'s net id', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    ns[0].mesh.sendRelay(text('to b'), bit(1), false, false, 0, now);
    ns[0].mesh.sendRelay(text('to all'), TO_ALL_PLAYERS & ~bit(0), true, true, 1, now);
    await pump();
    expect(ns[1].listener.texts(0), ['to b', 'to all']);
    expect(ns[2].listener.texts(0), ['to all']);
    expect(ns[0].listener.relay, isEmpty, reason: 'not addressed to itself');

    ns[2].mesh.sendRelay(text('echo'), bit(2) | bit(0), false, false, 0, now);
    await pump();
    expect(ns[2].listener.texts(2), ['echo']);
    expect(ns[0].listener.texts(2), ['echo']);
    expect(ns[1].listener.texts(2), isEmpty);
  });

  test('a lost reliable packet is resent and delivered once', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    var dropped = 0;
    ns[0].mesh.dropForTests = (to, packet) => packet[0] == DirectMeshTransport.RELAY && dropped++ < 2;
    ns[0].mesh.sendRelay(text('important'), bit(1), true, false, 0, now);
    await pump(1);
    expect(ns[1].listener.relay, isEmpty, reason: 'the first copy was lost');
    await pump(40, 50);
    expect(dropped, greaterThanOrEqualTo(2));
    expect(ns[1].listener.texts(0), ['important']);
  });

  test('a lost ACK means a resend, which is not delivered again', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    var acksDropped = 0;
    ns[1].mesh.dropForTests = (to, packet) => packet[0] == DirectMeshTransport.ACK && acksDropped++ < 2;
    ns[0].mesh.sendRelay(text('once'), bit(1), true, false, 0, now);
    await pump(40, 50);
    expect(acksDropped, greaterThanOrEqualTo(2));
    expect(ns[1].listener.texts(0), ['once']);
  });

  test('ordered reliable packets are delivered in order when one is lost', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    var droppedFirst = false;
    ns[0].mesh.dropForTests = (to, packet) {
      if (droppedFirst || packet[0] != DirectMeshTransport.RELAY) return false;
      droppedFirst = true;
      return true;
    };
    for (var i = 0; i < 5; ++i) {
      ns[0].mesh.sendRelay(text('m$i'), bit(1), true, true, 2, now);
    }
    await pump(1);
    expect(ns[1].listener.relay, isEmpty, reason: 'held until the first arrives');
    await pump(40, 50);
    expect(ns[1].listener.texts(0), ['m0', 'm1', 'm2', 'm3', 'm4']);
  });

  test('reliable packets are per peer, so one losing them does not hold up another', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    ns[0].mesh.dropForTests = (to, packet) => to == 2 && packet[0] == DirectMeshTransport.RELAY;
    ns[0].mesh.sendRelay(text('both'), bit(1) | bit(2), true, false, 0, now);
    await pump(5, 50);
    expect(ns[1].listener.texts(0), ['both']);
    expect(ns[2].listener.relay, isEmpty);
    await pump(25, 500);
    expect(ns[0].listener.ops('DISCONNECT').map((m) => m['cxId']), [CX[2]]);
    ns[0].mesh.sendRelay(text('after'), bit(1), true, false, 0, now);
    await pump();
    expect(ns[1].listener.texts(0), ['both', 'after']);
  });

  test('a peer not heard from for 10 seconds is disconnected', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[1].paused = true;
    await pump(9, 1000);
    expect(ns[0].listener.ops('DISCONNECT'), isEmpty);
    await pump(3, 1000);
    expect(ns[0].listener.ops('DISCONNECT').single['cxId'], CX[1]);
    expect(ns[0].listener.errors, isEmpty);
  });

  test('one peer of two going quiet is a disconnect, not a failure', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    ns[2].paused = true;
    await pump(12, 1000);
    expect(ns[0].listener.ops('DISCONNECT').single['cxId'], CX[2]);
    expect(ns[0].listener.errors, isEmpty);
  });

  for (final endMatch in [false, true]) {
    test('when the last peer went quiet the lobby is never stopped (endMatch $endMatch)', () async {
      final ns = await lobby(2, keepAliveRateSecs: 2);
      startAll(ns);
      await pump();
      ns[1].paused = true;
      await pump(12, 1000);
      expect(ns[0].listener.ops('DISCONNECT').length, 1);
      if (endMatch) expect(ns[0].mesh.endMatch(null, now), isNull);
      ns[0].mesh.close(now);
      expect(ns[0].calls(ServiceOperation.roomStopped), isEmpty);
    });
  }

  test('a peer that went quiet long ago does not stop the owner, last to leave, stopping the lobby', () async {
    final ns = await lobby(3, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[2].paused = true;
    await pump(12, 1000);
    await pump(30, 1000);
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    ns[1].paused = true;
    await pump();
    expect(ns[0].listener.ops('DISCONNECT').length, 2);
    expect(ns[0].listener.errors, isEmpty);
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    expect(ns[0].calls(ServiceOperation.roomStopped).length, 1);
  });

  test('DISCONNECT is sent three times, so one lost copy is not taken for going quiet', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    var lost = 0;
    ns[1].mesh.dropForTests =
        (to, packet) => packet[0] == DirectMeshTransport.DISCONNECT && lost++ < DirectMeshTransport.DISCONNECT_COPIES - 1;
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    ns[1].paused = true;
    await pump();
    expect(ns[0].listener.ops('DISCONNECT').length, 1);
  });

  test('END_MATCH from the new owner reaches a player that has not lost the old one yet', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    ns[0].mesh.dropForTests = (to, packet) => to == 2 && packet[0] == DirectMeshTransport.DISCONNECT;
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    ns[0].paused = true;
    await pump();
    expect(ns[1].mesh.ownerCxId, CX[1]);
    expect(ns[2].mesh.ownerCxId, CX[0], reason: 'C has not lost A yet');

    expect(ns[1].mesh.endMatch({'winner': 'b'}, now), isNull);
    await pump();
    expect(ns[2].listener.ops('END_MATCH'), isEmpty, reason: 'held while A is still the owner here');

    await pump(12, 1000);
    expect(ns[2].listener.ops('MIGRATE_OWNER').single['cxId'], CX[1]);
    expect(ns[2].listener.ops('END_MATCH').single['data']['winner'], 'b');
  });

  test('END_MATCH from a member that would not be owner is never held', () async {
    final ns = await lobby(4);
    startAll(ns);
    await pump();
    final a = ns[0], b = ns[1], c = ns[2], d = ns[3];
    c.sendRaw(d, [DirectMeshTransport.END_MATCH, 0, 60, 0x7b, 0x7d]);
    await pump();
    b.mesh.sendDisconnect();
    b.mesh.close(now);
    b.paused = true;
    await pump();
    a.paused = true;
    await pump(12, 1000);
    expect(d.mesh.ownerCxId, CX[2]);
    expect(d.listener.ops('END_MATCH'), isEmpty);
  });

  test('a held END_MATCH is dropped when its sender is lost before the owner', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    final a = ns[0], b = ns[1], c = ns[2];
    b.sendRaw(c, [DirectMeshTransport.END_MATCH, 0, 61, 0x7b, 0x7d]);
    await pump();
    b.paused = true;
    await pump(12, 1000);
    expect(c.listener.ops('DISCONNECT').single['cxId'], CX[1]);
    a.mesh.sendDisconnect();
    a.mesh.close(now);
    a.paused = true;
    await pump();
    expect(c.mesh.ownerCxId, CX[2]);
    expect(c.listener.ops('END_MATCH'), isEmpty);
  });

  test('the owner, last to leave, tells brainCloud the match stopped', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    ns[1].paused = true;
    await pump();
    expect(ns[0].listener.errors, isEmpty);
    expect(ns[0].calls(ServiceOperation.roomStopped), isEmpty, reason: 'not while A is still playing');
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    expect(ns[0].calls(ServiceOperation.roomStopped).single.getJsonData!['lobbyId'], LOBBY);
    expect(ns[1].calls(ServiceOperation.roomStopped), isEmpty);
  });

  test('a member cannot make itself owner', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    for (final target in [ns[0], ns[1]]) {
      ns[2].sendRaw(target, [DirectMeshTransport.OWNER, 0, 50, 2]);
      ns[2].sendRaw(target, [DirectMeshTransport.END_MATCH, 0, 51, 0x7b, 0x7d]);
    }
    await pump();
    for (final node in [ns[0], ns[1]]) {
      expect(node.listener.ops('MIGRATE_OWNER'), isEmpty, reason: 'net id ${node.netId}');
      expect(node.listener.ops('END_MATCH'), isEmpty);
      expect(node.mesh.ownerCxId, CX[0]);
    }
  });

  test('system messages carry the profile ids, as the relay adds them', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    final connects = ns[0].listener.ops('CONNECT').toList();
    expect(connects[0]['profileId'], 'a');
    expect(connects[1]['profileId'], 'b');
    expect(connects[1]['ownerId'], 'a');
  });

  test('a socket that dies loses every peer at once, and nothing resumes on it', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    ns[0].socket.killForTests();
    await pump(1);
    expect(ns[0].listener.ops('DISCONNECT').map((m) => m['cxId']).toSet(), {CX[1], CX[2]});
    expect(ns[0].mesh.resume(now), isFalse);
  });

  test('a failed send to one peer does not cut off the others', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    // As a peer address that stops routing: Dart closes the socket on the failed send
    ns[0].socket.send(Uint8List(4), StunEndpoint(InternetAddress('255.255.255.255'), 9));
    await pump(10);
    expect(ns[0].socket.rebinds, 1);
    ns[1].mesh.sendRelay(text('still here'), bit(0), true, true, 0, now);
    await pump();
    expect(ns[0].listener.texts(1), ['still here']);
    expect(ns[0].listener.ops('DISCONNECT'), isEmpty);
  });

  test('a peer that never connects is given up, without a DISCONNECT', () async {
    final ns = await lobby(2);
    ns[0].mesh.start(now);
    ns[1].paused = true;
    await pump(DirectMeshTransport.CONNECT_TIMEOUT_MS ~/ 1000 + 5, 1000);
    expect(ns[0].listener.ops('CONNECT').length, 1, reason: 'only itself');
    expect(ns[0].listener.ops('DISCONNECT'), isEmpty);
    drain(ns[1].socket);
    ns[0].mesh.sendRelay(text('x'), bit(1), true, false, 0, now);
    await pump(3, 1000);
    expect(drain(ns[1].socket), isEmpty, reason: 'nothing is sent to it any more, not even pings');
  });

  test('a player leaving is a DISCONNECT for the others', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    await pump();
    expect(ns[0].listener.ops('DISCONNECT').single['cxId'], CX[1]);
    expect(ns[0].listener.errors, isEmpty);
  });

  test('the owner ending the match reaches everyone, and is delivered before its socket closes', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    expect(ns[1].mesh.endMatch({'x': 1}, now), contains('owner'));
    var endsDropped = 0;
    ns[0].mesh.dropForTests = (to, packet) => to == 2 && packet[0] == DirectMeshTransport.END_MATCH && endsDropped++ < 2;
    expect(ns[0].mesh.endMatch({'winner': 'b'}, now), isNull);
    expect(ns[0].listener.ops('END_MATCH').single['data']['winner'], 'b');
    expect(ns[0].mesh.close(now), isTrue);
    for (var i = 0; i < 40 && !ns[0].mesh.isClosed; ++i) {
      await pumpClosing([ns[0]], 1, [ns[1], ns[2]]);
    }
    expect(ns[0].mesh.isClosed, isTrue);
    expect(endsDropped, 3, reason: 'two copies to C lost, the third delivered');
    for (final node in [ns[1], ns[2]]) {
      expect(node.listener.ops('END_MATCH').single['data']['winner'], 'b');
    }
  });

  test('sends failing every frame through a network drop lose the peer, and the match still resumes', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    final unsendable = StunEndpoint(InternetAddress('255.255.255.255'), 9);
    ns[1].paused = true;
    // 16 ms frames, each with a failed send, past the peer timeout
    for (var i = 0; i < DirectMeshTransport.PEER_TIMEOUT_MS ~/ 100 + 20; ++i) {
      ns[0].socket.send(Uint8List(4), unsendable);
      await Future<void>.delayed(const Duration(milliseconds: 16));
      now += 100;
      ns[0].mesh.update(now);
    }
    expect(ns[0].socket.isDead, isFalse);
    expect(ns[0].listener.ops('DISCONNECT').length, 1, reason: 'lost to silence, as C#');

    ns[1].paused = false;
    expect(ns[0].mesh.resume(now), isTrue);
    await pump();
    expect(ns[1].listener.ops('CONNECT').length, 3, reason: 'B takes A back');
    ns[0].mesh.sendRelay(text('back'), bit(1), true, true, 0, now);
    await pump();
    expect(ns[1].listener.texts(0).last, 'back');
  });

  test('a lost peer is taken back only when it resumes in a later epoch', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[1].paused = true;
    await pump(DirectMeshTransport.PEER_TIMEOUT_MS ~/ 1000 + 1, 1000);
    expect(ns[0].listener.ops('DISCONNECT').length, 1);
    ns[1].paused = false;
    await pump(5, 100);
    expect(ns[0].listener.ops('CONNECT').length, 2, reason: 'still lost');
    await pump(3, 1000);

    expect(ns[1].mesh.resume(now), isTrue);
    await pump();
    expect(ns[0].listener.ops('CONNECT').length, 3, reason: 'A takes B back');
    expect(ns[1].listener.ops('DISCONNECT').length, 1, reason: 'B drops quiet A first');
    expect(ns[1].listener.ops('CONNECT').length, 3);
    expect(ns[0].mesh.peerStatuses(now).single.state, DirectPeerStatus.CONNECTED);

    ns[1].mesh.sendRelay(text('back'), bit(0), true, true, 0, now);
    await pump();
    expect(ns[0].listener.texts(1).last, 'back');
    expect(ns[1].mesh.resume(now), isFalse, reason: 'nothing left to retry');
  });

  test('lost peers get keep-mappings only within the resume window', () async {
    final ns = await lobby(2);
    ns[0].mesh.keepMappingMsForTests = 1000;
    startAll(ns);
    await pump();
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now, true);
    ns[1].paused = true;
    await pump();
    expect(ns[1].mesh.resumeTicket, isNotNull);
    drain(ns[1].socket);

    await pump(10, 1000);
    final kept = drain(ns[1].socket);
    expect(kept.length, greaterThan(5));
    expect(kept.every((l) => l == 1), isTrue, reason: '1-byte keep-mappings');

    await pump(DirectMeshTransport.RESUME_WINDOW_MS ~/ 1000, 1000);
    drain(ns[1].socket);
    await pump(10, 1000);
    expect(drain(ns[1].socket), isEmpty);
  });

  test('a keep-mapping is dropped unread', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    DirectMeshTransport.sendKeepMapping(ns[1].socket, ns[0].endPoint);
    await pump();
    expect(ns[0].listener.errors, isEmpty);
    expect(ns[0].mesh.peerStatuses(now).single.state, DirectPeerStatus.CONNECTED);
  });

  test('the last to leave stops the room and keeps nothing to resume', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now, true);
    ns[1].paused = true;
    for (var i = 0; i < 40 && !ns[1].mesh.isClosed; ++i) {
      await pump(1, 50);
      ns[1].mesh.updateClosing(now);
    }
    expect(ns[1].mesh.resumeTicket, isNotNull, reason: 'A still playing');
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now, true);
    expect(ns[0].calls(ServiceOperation.roomStopped).length, 1);
    expect(ns[0].mesh.resumeTicket, isNull);
  });

  test('a peer that left is not retried by resume', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    await pump();
    expect(ns[0].mesh.resume(now), isFalse, reason: 'B left; it is not a drop');
  });

  test('peer statuses show waiting, connected, quiet, left and lost', () async {
    final ns = await lobby(3);
    ns[0].mesh.start(now);
    expect(ns[0].mesh.peerStatuses(now).every((p) => p.state == DirectPeerStatus.WAITING), isTrue);
    ns[1].mesh.start(now);
    ns[2].mesh.start(now);
    await pump();
    expect(ns[0].mesh.peerStatuses(now).every((p) => p.state == DirectPeerStatus.CONNECTED), isTrue);

    ns[2].paused = true;
    await pump(3, 1000);
    var statuses = ns[0].mesh.peerStatuses(now);
    expect(statuses.singleWhere((p) => p.netId == 2).state, DirectPeerStatus.QUIET);
    expect(statuses.singleWhere((p) => p.netId == 2).silentMs, greaterThan(DirectPeerStatus.QUIET_AFTER_MS));

    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    ns[1].paused = true;
    await pump(DirectMeshTransport.PEER_TIMEOUT_MS ~/ 1000 + 1, 1000);
    statuses = ns[0].mesh.peerStatuses(now);
    expect(statuses.singleWhere((p) => p.netId == 1).state, DirectPeerStatus.LEFT);
    expect(statuses.singleWhere((p) => p.netId == 2).state, DirectPeerStatus.LOST);
  });

  test('the owner ending the match reaches a peer not heard from yet', () async {
    final ns = await lobby(3);
    ns[0].mesh.start(now);
    ns[1].mesh.start(now);
    ns[2].paused = true;
    await pump();
    expect(ns[0].mesh.endMatch({'winner': 'a'}, now), isNull);
    expect(ns[0].mesh.close(now), isTrue, reason: 'lingers until C acknowledges');
    ns[2].paused = false;
    ns[2].mesh.start(now);
    for (var i = 0; i < 40 && !ns[0].mesh.isClosed; ++i) {
      await pumpClosing([ns[0]], 1, [ns[1], ns[2]]);
    }
    expect(ns[0].mesh.isClosed, isTrue);
    expect(ns[2].listener.ops('END_MATCH').single['data']['winner'], 'a');
  });

  test('END_MATCH gives up after 5 seconds when a peer never acknowledges', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[0].mesh.dropForTests = (to, packet) => packet[0] == DirectMeshTransport.END_MATCH;
    ns[0].mesh.endMatch(null, now);
    expect(ns[0].mesh.close(now), isTrue);
    now += 4000;
    expect(ns[0].mesh.updateClosing(now), isTrue);
    now += 1500;
    expect(ns[0].mesh.updateClosing(now), isFalse);
    expect(ns[0].mesh.isClosed, isTrue);
  });

  test('END_MATCH from a peer that is not the owner is ignored', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[1].sendRaw(ns[0], [DirectMeshTransport.END_MATCH, 0, 9, 0x7b, 0x7d]);
    await pump();
    expect(ns[0].listener.ops('END_MATCH'), isEmpty);
  });

  test('when the owner leaves the lowest net id left takes over, and everyone agrees', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    ns[0].paused = true;
    await pump();
    for (final node in [ns[1], ns[2]]) {
      expect(node.listener.ops('DISCONNECT').single['cxId'], CX[0]);
      expect(node.listener.ops('MIGRATE_OWNER').single['cxId'], CX[1]);
      expect(node.mesh.ownerCxId, CX[1]);
    }
    expect(ns[1].mesh.endMatch(null, now), isNull);
    await pump();
    expect(ns[2].listener.ops('END_MATCH').length, 1);
  });

  test('a lobby that outlives its match is kept alive by the owner, and told when the match stops', () async {
    final ns = await lobby(2, keepAliveRateSecs: 2);
    startAll(ns);
    expect(ns[0].calls(ServiceOperation.roomKeepAlive).length, 1, reason: 'at once');
    await pump(10, 210);
    expect(ns[0].calls(ServiceOperation.roomKeepAlive).length, 2, reason: 'then every 2 seconds');
    expect(ns[0].calls(ServiceOperation.roomKeepAlive).first.getJsonData!['lobbyId'], LOBBY);
    expect(ns[1].calls(ServiceOperation.roomKeepAlive), isEmpty, reason: "the owner's job alone");
    ns[0].mesh.endMatch(null, now);
    expect(ns[0].calls(ServiceOperation.roomStopped).single.getJsonData!['lobbyId'], LOBBY);
  });

  test('a lobby that ends with its match sends neither keep-alive nor stopped', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump(10, 500);
    ns[0].mesh.endMatch(null, now);
    expect(ns[0].sent, isEmpty);
  });

  test('a packet claiming another sender is dropped', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    final packet = [DirectMeshTransport.RELAY, 0, 0, 0x80, 0, 0, 0, 0, 2, 0x78];
    ns[1].sendRaw(ns[0], packet);
    await pump();
    expect(ns[0].listener.relay, isEmpty);
    packet[8] = 1;
    ns[1].sendRaw(ns[0], packet);
    await pump();
    expect(ns[0].listener.texts(1), ['x']);
  });

  test('a datagram that does not open changes nothing', () async {
    final ns = await lobby(2);
    ns[0].mesh.start(now);
    final stranger = DirectSession(CIPHER, 1, {0: Uint8List.fromList(List.filled(16, 7))});
    final ping = Uint8List.fromList([DirectMeshTransport.PING, 0, 0, 0, 1]);
    final elsewhere = await newSocket();
    elsewhere.send(stranger.senderFor(0).seal(ping, 0, 5), LOOPBACK, ns[0].socket.port);
    ns[1].paused = true;
    await pump();
    expect(ns[0].listener.ops('CONNECT').length, 1, reason: 'B did not connect');
    expect(drainRaw(elsewhere), isEmpty, reason: 'nothing was answered');
  });

  test("traffic follows the peer to the address its latest genuine datagram came from", () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    final moved = await newSocket();
    final ping = Uint8List.fromList([DirectMeshTransport.PING, 0, 0, 0, 1]);
    moved.send(ns[1].session.senderFor(0).seal(ping, 0, 5), LOOPBACK, ns[0].socket.port);
    ns[1].paused = true;
    await pump(5);
    final got = drainRaw(moved);
    expect(got, isNotEmpty, reason: 'A answered at the new address');
    final pong = ns[1].session.receiverFor(0).open(got.first.data, got.first.data.length);
    expect(pong, isNotNull);
    expect(pong![0], DirectMeshTransport.PONG);
  });

  test('a punch from a peer still in its attempt is answered, but does not connect it', () async {
    final ns = await lobby(2);
    ns[0].mesh.start(now);
    ns[1].paused = true;
    ns[1].sendRaw(ns[0], [DirectConnector.PUNCH, 0, 0, 0, 42]);
    await pump(3);
    expect(ns[0].listener.ops('CONNECT').length, 1, reason: 'B has not taken the connection over');
    final types = <int>[];
    for (Datagram? d = ns[1].socket.receive(); d != null; d = ns[1].socket.receive()) {
      final opened = ns[1].session.receiverFor(0).open(d.data, d.data.length);
      if (opened != null) types.add(opened[0]);
    }
    expect(types, contains(DirectConnector.PUNCH_ACK));
  });

  test('END_MATCH then disconnect in one frame still ends the match for everyone', () async {
    final ns = await lobby(3);
    startAll(ns);
    await pump();
    var lost = 0;
    ns[0].mesh.dropForTests = (to, packet) => packet[0] == DirectMeshTransport.END_MATCH && lost++ < 2;
    ns[0].mesh.endMatch({'winner': 'a'}, now);
    ns[0].mesh.sendDisconnect();
    expect(ns[0].mesh.close(now), isTrue);
    for (var i = 0; i < 40 && !ns[0].mesh.isClosed; ++i) {
      await pumpClosing([ns[0]], 1, [ns[1], ns[2]]);
    }
    for (final node in [ns[1], ns[2]]) {
      expect(node.listener.ops('END_MATCH').length, 1, reason: 'net id ${node.netId}');
      expect(node.listener.ops('DISCONNECT'), isEmpty, reason: 'no DISCONNECT after END_MATCH');
      expect(node.listener.ops('MIGRATE_OWNER'), isEmpty);
    }
  });

  test("when brainCloud's lobby owner is not the players' owner, both tell brainCloud the match stopped", () async {
    final ns = await lobby(2, keepAliveRateSecs: 2);
    for (final node in ns) {
      node.connection.lobbyOwnerCxId = CX[1];
    }
    startAll(ns);
    await pump();
    expect(ns[0].calls(ServiceOperation.roomKeepAlive).length, greaterThan(0));
    expect(ns[1].calls(ServiceOperation.roomKeepAlive).length, greaterThan(0));
    ns[0].mesh.endMatch(null, now);
    await pump();
    expect(ns[0].calls(ServiceOperation.roomStopped).single.getJsonData!['lobbyId'], LOBBY);
    expect(ns[1].calls(ServiceOperation.roomStopped).single.getJsonData!['lobbyId'], LOBBY);
  });

  test('the last to leave stops the lobby, whether or not it is an owner', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    ns[0].paused = true;
    await pump();
    expect(ns[0].calls(ServiceOperation.roomStopped), isEmpty, reason: 'B is still playing');
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    expect(ns[1].calls(ServiceOperation.roomStopped).single.getJsonData!['lobbyId'], LOBBY);
  });

  test('players leaving together tell brainCloud the match stopped once', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    for (final node in ns) {
      node.mesh.sendDisconnect();
    }
    for (final node in ns) {
      expect(node.mesh.close(now), isTrue, reason: 'listening for the others leaving');
    }
    await pumpClosing(ns);
    expect(ns.every((n) => n.mesh.isClosed), isTrue);
    expect(ns[0].calls(ServiceOperation.roomStopped).length, 1, reason: 'the lowest net id among them');
    expect(ns[1].calls(ServiceOperation.roomStopped), isEmpty);
  });

  test('the last to leave stops the lobby in the same call as disconnect', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    ns[1].paused = true;
    await pump();
    ns[0].mesh.sendDisconnect();
    expect(ns[0].calls(ServiceOperation.roomStopped).length, 1);
    ns[0].mesh.close(now);
    expect(ns[0].calls(ServiceOperation.roomStopped).length, 1, reason: 'once');
  });

  test('players leaving together, hearing each other before closing, still stop the lobby once', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    for (final node in ns) {
      node.mesh.sendDisconnect();
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    now += 10;
    for (final node in ns) {
      node.mesh.update(now);
    }
    expect(ns.every((n) => n.listener.ops('DISCONNECT').length == 1), isTrue, reason: 'each heard the other leave');
    for (final node in ns) {
      node.mesh.close(now);
    }
    await pumpClosing(ns);
    expect(ns[0].calls(ServiceOperation.roomStopped).length, 1);
    expect(ns[1].calls(ServiceOperation.roomStopped), isEmpty);
  });

  test('a player leaving alone does not stop the lobby while it listens for others leaving', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[0].mesh.sendDisconnect();
    expect(ns[0].mesh.close(now), isTrue);
    await pumpClosing([ns[0]]);
    expect(ns[0].mesh.isClosed, isTrue);
    expect(ns[0].calls(ServiceOperation.roomStopped), isEmpty, reason: 'B is still playing');
  });

  test('disconnect then END_MATCH in one frame ends nothing', () async {
    final ns = await lobby(2, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[0].mesh.sendDisconnect();
    expect(ns[0].mesh.endMatch(null, now), contains('closing'));
    expect(ns[0].listener.ops('END_MATCH'), isEmpty);
    expect(ns[0].calls(ServiceOperation.roomStopped), isEmpty);
  });

  test('END_MATCH twice ends the match once', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    expect(ns[0].mesh.endMatch(null, now), isNull);
    expect(ns[0].mesh.endMatch(null, now), isNull);
    await pump();
    expect(ns[0].listener.ops('END_MATCH').length, 1);
    expect(ns[1].listener.ops('END_MATCH').length, 1);
  });

  test('a player cut off from the owner alone does not stop the lobby on taking over', () async {
    final ns = await lobby(3, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[0].mesh.dropForTests = (to, packet) => to == 1;
    ns[1].mesh.dropForTests = (to, packet) => to == 0;
    await pump(12, 1000);
    expect(ns[1].mesh.ownerCxId, CX[1], reason: 'B took over from the owner it lost');
    expect(ns[1].mesh.endMatch(null, now), isNull);
    expect(ns[1].calls(ServiceOperation.roomStopped), isEmpty, reason: 'A and C may still be playing');
  });

  test('taking over from an owner that left stops the lobby on END_MATCH', () async {
    final ns = await lobby(3, keepAliveRateSecs: 30);
    startAll(ns);
    await pump();
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    ns[0].paused = true;
    await pump();
    expect(ns[1].mesh.ownerCxId, CX[1]);
    expect(ns[1].mesh.endMatch(null, now), isNull);
    expect(ns[1].calls(ServiceOperation.roomStopped).length, 1);
  });

  for (final reasonCode in [ReasonCodes.invalidRequest, ReasonCodes.lobbyNotFound, ReasonCodes.lobbyMemberNotFound]) {
    test('keep-alives stop once brainCloud says the match is over ($reasonCode)', () async {
      final ns = await lobby(2, keepAliveRateSecs: 2);
      startAll(ns);
      ns[0].calls(ServiceOperation.roomKeepAlive).single.getCallback!.onErrorCallback(400, reasonCode, 'refused');
      await pump(10, 500);
      expect(ns[0].calls(ServiceOperation.roomKeepAlive).length, 1, reason: 'no more, each one billed');
    });
  }

  test('keep-alives go on after a failure that may pass', () async {
    final ns = await lobby(2, keepAliveRateSecs: 2);
    startAll(ns);
    ns[0].calls(ServiceOperation.roomKeepAlive).single.getCallback!.onErrorCallback(900, 90001, 'timed out');
    await pump(10, 250);
    expect(ns[0].calls(ServiceOperation.roomKeepAlive).length, 2);
  });

  test("no keep-alive follows this player's own stop", () async {
    final ns = await lobby(2, keepAliveRateSecs: 2);
    startAll(ns);
    await pump();
    ns[1].mesh.sendDisconnect();
    ns[1].mesh.close(now);
    ns[1].paused = true;
    await pump();
    ns[0].mesh.sendDisconnect();
    expect(ns[0].calls(ServiceOperation.roomStopped).length, 1);
    final keepAlives = ns[0].calls(ServiceOperation.roomKeepAlive).length;
    now += 5000;
    ns[0].mesh.update(now);
    expect(ns[0].calls(ServiceOperation.roomKeepAlive).length, keepAlives);
  });

  test('a datagram held up on the way does not move the peer back to where it was', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[1].paused = true;
    final moved = await newSocket(), before = await newSocket();
    final ping = Uint8List.fromList([DirectMeshTransport.PING, 0, 0, 0, 1]);
    final earlier = ns[1].session.senderFor(0).seal(ping, 0, 5);
    final later = ns[1].session.senderFor(0).seal(ping, 0, 5);
    moved.send(later, LOOPBACK, ns[0].socket.port);
    await pump(3);
    expect(ns[0].mesh.peerAddressForTests(1), StunEndpoint(LOOPBACK, moved.port));
    before.send(earlier, LOOPBACK, ns[0].socket.port);
    await pump(3);
    expect(ns[0].mesh.peerAddressForTests(1), StunEndpoint(LOOPBACK, moved.port));
  });

  for (final packet in [
    [DirectMeshTransport.PING, 0, 0, 0, 1, 9],
    [DirectMeshTransport.OWNER, 0, 1],
    [DirectMeshTransport.ACK, 0, 0],
    [99, 1, 2, 3],
  ]) {
    test('a packet of the wrong length or an unknown type changes nothing: $packet', () async {
      final ns = await lobby(2);
      ns[0].mesh.start(now);
      ns[1].paused = true;
      final before = ns[0].mesh.peerAddressForTests(1);
      final elsewhere = await newSocket();
      elsewhere.send(ns[1].session.senderFor(0).seal(Uint8List.fromList(packet), 0, packet.length), LOOPBACK,
          ns[0].socket.port);
      await pump(3);
      expect(ns[0].mesh.peerAddressForTests(1), before, reason: 'not moved');
      expect(ns[0].listener.ops('CONNECT').length, 1, reason: 'B did not connect');
    });
  }

  test('when the owner leaves, a peer that has not connected yet is not made owner', () async {
    final ns = await lobby(3);
    ns[0].mesh.start(now);
    ns[2].mesh.start(now);
    ns[1].paused = true;
    await pump();
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    ns[0].paused = true;
    await pump();
    expect(ns[2].mesh.ownerCxId, CX[2]);
    expect(ns[2].listener.ops('MIGRATE_OWNER').single['cxId'], CX[2]);
    expect(ns[2].mesh.endMatch(null, now), isNull);
  });

  test('closing forgets the keys', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    ns[0].mesh.closeNow();
    expect(() => ns[0].session.senderFor(1), throwsArgumentError);
    expect(() => ns[0].session.receiverFor(1), throwsArgumentError);
  });

  test('a held-up datagram arriving just after the handover does not move the peer back', () async {
    final ping = Uint8List.fromList([DirectMeshTransport.PING, 0, 0, 0, 1]);
    late Uint8List earlier;
    final before = await newSocket();
    final ns = await lobby(2, beforeMesh: (all) {
      earlier = all[1].session.senderFor(0).seal(ping, 0, 5);
      final later = all[1].session.senderFor(0).seal(ping, 0, 5);
      final h = DirectPacket.tryReadHeader(later, later.length)!;
      all[0].connection.peers.single.moveAddress(all[1].endPoint, h.epoch, h.sequence);
    });
    ns[0].mesh.start(now);
    ns[1].paused = true;
    before.send(earlier, LOOPBACK, ns[0].socket.port);
    await pump(3);
    expect(ns[0].mesh.peerAddressForTests(1), ns[1].endPoint, reason: "the attempt's ordering carried over");
  });

  test('an owner elected before a lower net id connected gives way, so every player agrees', () async {
    final ns = await lobby(3);
    ns[0].mesh.start(now);
    ns[2].mesh.start(now);
    ns[1].paused = true;
    await pump();
    ns[0].mesh.sendDisconnect();
    ns[0].mesh.close(now);
    ns[0].paused = true;
    await pump();
    expect(ns[2].mesh.ownerCxId, CX[2]);

    ns[1].mesh.start(now);
    ns[1].paused = false;
    await pump(65, 1000);
    expect(ns[2].mesh.ownerCxId, CX[1]);
    expect(ns[1].mesh.ownerCxId, CX[1]);
    expect(ns[1].mesh.endMatch(null, now), isNull);
    await pump();
    expect(ns[2].listener.ops('END_MATCH').length, 1, reason: "C takes B's END_MATCH");
  });

  test('closing overwrites the derived keys too', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    final receiver = ns[0].session.receiverFor(1);
    final sender = ns[0].session.senderFor(1);
    final ping = Uint8List.fromList([DirectMeshTransport.PING, 0, 0, 0, 7]);
    final fromB = ns[1].session.senderFor(0).seal(ping, 0, 5);
    ns[0].mesh.closeNow();
    expect(receiver.open(fromB, fromB.length), isNull);
    expect(() => sender.seal(ping, 0, 5), throwsStateError);
  });

  test('an END_MATCH payload too big for one datagram is refused', () async {
    final ns = await lobby(2);
    startAll(ns);
    await pump();
    expect(ns[0].mesh.endMatch({'big': 'x' * DirectMeshTransport.MAX_PACKET_LENGTH}, now), contains('too big'));
    expect(ns[0].listener.ops('END_MATCH'), isEmpty);
  });

  group('four players in and out of a long match', () {
    var seq = 0;

    // Leave as RelayComms does mid-match, keeping the resume ticket
    Future<DirectConnection?> leave(Node node) async {
      node.mesh.sendDisconnect();
      var lingering = node.mesh.close(now, true);
      for (var i = 0; lingering && i < 200; ++i) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
        now += 50;
        for (final other in nodes) {
          if (other != node && !other.paused) other.mesh.update(now);
        }
        lingering = node.mesh.updateClosing(now);
      }
      node.paused = true;
      expect(node.mesh.isClosed, isTrue, reason: 'net id ${node.netId} finished leaving');
      return node.mesh.resumeTicket;
    }

    // Return as RelayComms does: a new mesh from the ticket
    void returnWith(Node node, DirectConnection? ticket) {
      expect(ticket, isNotNull, reason: 'net id ${node.netId} kept nothing to come back with');
      node.mesh = DirectMeshTransport(ticket!, CX[node.netId], node.listener, null, node.sent.add);
      node.paused = false;
      node.mesh.start(now);
    }

    int allBut(int netId, int count) {
      var mask = 0;
      for (var i = 0; i < count; ++i) {
        if (i != netId) mask |= bit(i);
      }
      return mask;
    }

    // Each active player sends a reliable ordered move to all others every 100 ms
    Future<void> play(int seconds) async {
      for (var step = 0; step < seconds * 10; ++step) {
        ++seq;
        for (final node in nodes) {
          if (node.paused || node.mesh.isClosed) continue;
          node.mesh.sendRelay(text('${node.netId}:$seq'), allBut(node.netId, nodes.length), true, true, 0, now);
        }
        await pump(1, 100);
      }
    }

    List<Node> active() => nodes.where((n) => !n.paused).toList();

    // All active players connected, same owner, moves in order with no repeats
    void assertConsistent(String when) {
      final act = active();
      for (final node in act) {
        final connected = node.mesh
            .peerStatuses(now)
            .where((p) => p.state == DirectPeerStatus.CONNECTED)
            .map((p) => p.netId)
            .toSet();
        expect(connected, act.where((o) => o != node).map((o) => o.netId).toSet(),
            reason: '$when: net id ${node.netId} sees the others connected');
        expect(node.mesh.ownerCxId, act[0].mesh.ownerCxId, reason: '$when: net id ${node.netId} agrees on the owner');
        for (final sender in nodes) {
          if (sender == node) continue;
          final seqs = node.listener.texts(sender.netId).map((t) => int.parse(t.split(':')[1])).toList();
          for (var i = 1; i < seqs.length; ++i) {
            expect(seqs[i], greaterThan(seqs[i - 1]),
                reason: "$when: net id ${node.netId} got net id ${sender.netId}'s moves in order, once");
          }
        }
      }
      expect(act.any((n) => CX[n.netId] == act[0].mesh.ownerCxId), isTrue, reason: '$when: the owner is still playing');
    }

    Future<void> assertFlowing(Node from, Node to, String when) async {
      final before = to.listener.texts(from.netId).length;
      await play(2);
      expect(to.listener.texts(from.netId).length, greaterThan(before),
          reason: '$when: moves flow from net id ${from.netId} to ${to.netId}');
    }

    test('each leaves and returns over a long match, owner included', () async {
      final ns = await lobby(4);
      startAll(ns);
      await play(20);
      assertConsistent('start');
      for (final leaver in [2, 3, 1, 0]) {
        final node = ns[leaver];
        final ticket = await leave(node);
        await play(15);
        for (final other in active()) {
          expect(other.mesh.peerStatuses(now).singleWhere((p) => p.netId == leaver).state, DirectPeerStatus.LEFT);
        }
        assertConsistent('after net id $leaver left');
        returnWith(node, ticket);
        await play(15);
        assertConsistent('after net id $leaver returned');
        for (final other in active().where((o) => o != node)) {
          await assertFlowing(node, other, 'after $leaver returned');
          await assertFlowing(other, node, 'after $leaver returned');
        }
      }
      final owner = ns[0].mesh.ownerCxId;
      final ownerNode = ns.singleWhere((n) => CX[n.netId] == owner);
      expect(ownerNode.mesh.endMatch({'round': 1}, now), isNull);
      await pump(20, 50);
      for (final node in ns) {
        expect(node.listener.ops('END_MATCH').length, 1, reason: 'net id ${node.netId} gets END_MATCH once');
      }
    });

    test('the owner leaves and returns as a player; the new owner keeps it', () async {
      final ns = await lobby(3);
      startAll(ns);
      await play(10);
      assertConsistent('start');
      final ticket = await leave(ns[0]);
      await play(15);
      assertConsistent('after the owner left');
      expect(ns[1].mesh.ownerCxId, CX[1]);
      returnWith(ns[0], ticket);
      await play(15);
      assertConsistent('after the old owner returned');
      for (final node in ns) {
        expect(node.mesh.ownerCxId, CX[1], reason: 'net id ${node.netId} keeps the new owner');
      }
    });

    test('a player leaves and returns; the owner is unchanged', () async {
      final ns = await lobby(3);
      startAll(ns);
      await play(10);
      final ticket = await leave(ns[2]);
      await play(15);
      returnWith(ns[2], ticket);
      await play(15);
      assertConsistent('after net id 2 returned');
      for (final node in ns) {
        expect(node.mesh.ownerCxId, CX[0]);
        expect(node.listener.ops('MIGRATE_OWNER'), isEmpty);
      }
    });

    test('ownership moves twice while away; the returning player adopts the current owner', () async {
      final ns = await lobby(4);
      startAll(ns);
      await play(10);
      final ticketA = await leave(ns[0]);
      await play(15);
      final ticketB = await leave(ns[1]);
      await play(15);
      assertConsistent('after A and B left');
      expect(ns[2].mesh.ownerCxId, CX[2]);
      returnWith(ns[0], ticketA);
      await play(15);
      assertConsistent('after A returned');
      returnWith(ns[1], ticketB);
      await play(15);
      assertConsistent('after B returned');
      for (final node in ns) {
        expect(node.mesh.ownerCxId, CX[2], reason: 'net id ${node.netId} keeps C');
      }
    });

    test('two leave together, and both return', () async {
      final ns = await lobby(4);
      startAll(ns);
      await play(10);
      final ticketB = await leave(ns[1]);
      final ticketD = await leave(ns[3]);
      await play(15);
      assertConsistent('B and D left');
      returnWith(ns[1], ticketB);
      returnWith(ns[3], ticketD);
      await play(15);
      assertConsistent('B and D returned');
      await assertFlowing(ns[1], ns[3], 'returners to each other');
      await assertFlowing(ns[3], ns[1], 'returners to each other');
    });

    test('the same player leaves and returns three times', () async {
      final ns = await lobby(4);
      startAll(ns);
      await play(10);
      for (var round = 1; round <= 3; ++round) {
        final ticket = await leave(ns[2]);
        await play(8);
        returnWith(ns[2], ticket);
        await play(8);
        assertConsistent('return $round');
      }
      expect(ns[0].listener.ops('DISCONNECT').where((m) => m['cxId'] == CX[2]).length, 3);
      expect(ns[0].listener.ops('CONNECT').where((m) => m['cxId'] == CX[2]).length, 4);
    });

    test('a quiet player resumes in place', () async {
      final ns = await lobby(4);
      startAll(ns);
      await play(10);
      for (final node in ns) {
        node.mesh.dropForTests = (to, packet) => node.netId == 2 || to == 2;
      }
      await play(12);
      for (final node in ns) {
        node.mesh.dropForTests = null;
      }
      expect(ns[0].mesh.peerStatuses(now).singleWhere((p) => p.netId == 2).state, DirectPeerStatus.LOST);
      expect(ns[2].mesh.peerStatuses(now).every((p) => p.state == DirectPeerStatus.LOST), isTrue);
      expect(ns[2].mesh.resume(now), isTrue);
      await play(15);
      assertConsistent('C resumed');
      await assertFlowing(ns[2], ns[0], 'C resumed');
      await assertFlowing(ns[0], ns[2], 'C resumed');
    });

    test('returning after the match ended is not taken back', () async {
      final ns = await lobby(4);
      startAll(ns);
      await play(10);
      final ticket = await leave(ns[0]);
      await play(10);
      assertConsistent('A left');
      expect(ns[1].mesh.ownerCxId, CX[1]);
      expect(ns[1].mesh.endMatch(null, now), isNull);
      await pump(20, 50);
      for (final node in ns.skip(1)) {
        expect(node.listener.ops('END_MATCH').length, 1);
      }
      final connectsBefore = ns[0].listener.ops('CONNECT').length;
      returnWith(ns[0], ticket);
      await play(12);
      expect(ns[0].listener.ops('CONNECT').length, connectsBefore + 1, reason: 'only its own CONNECT');
      expect(ns[0].mesh.peerStatuses(now).every((p) => p.state == DirectPeerStatus.WAITING), isTrue);
    });
  });
}
