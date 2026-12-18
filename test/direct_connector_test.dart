// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// Port of the C# TestDirectConnector: direct connect attempts with no server, players on
// localhost given the lobby events brainCloud would send, with their calls to brainCloud captured.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:braincloud/braincloud.dart';
import 'package:braincloud/src/internal/direct/direct_connector.dart';
import 'package:braincloud/src/internal/direct/direct_packet.dart';
import 'package:braincloud/src/internal/direct/nat_probe.dart';
import 'package:braincloud/src/internal/direct/stun_client.dart';
import 'package:braincloud/src/internal/rtt_comms.dart';
import 'package:braincloud/src/internal/server_call.dart';
import 'package:braincloud/src/internal/service_operation.dart';
import 'package:test/test.dart';

const LOBBY = '24223:directLobby:1';
const CX_A = '24223:a:cx', CX_B = '24223:b:cx', CX_C = '24223:c:cx';
final CIPHER = DirectPacket.supportedCiphers[0];
final KEY_AB = Uint8List.fromList(List.generate(16, (i) => i + 1));
final LOOPBACK = InternetAddress.loopbackIPv4;

class Player {
  final String cxId;
  final List<ServerCall> sent = [];
  late final NatProbe probe;
  late final DirectConnector connector;
  int candidatesDelivered = 0;
  Player(this.cxId);

  Iterable<ServerCall> calls(ServiceOperation operation) => sent.where((c) => c.getOperation.value == operation.value);
}

/// DIRECT_CONNECT's data; peers are (cxId, netId, pairKey or null) triples.
Map<String, dynamic> directConnect(int netId, String owner, String? cipher, List<Object?> peers) => {
      'lobbyId': LOBBY,
      'timeoutSecs': 6,
      'netId': netId,
      'ownerCxId': owner,
      'peers': [
        for (var i = 0; i < peers.length; i += 3)
          {
            'cxId': peers[i],
            'netId': peers[i + 1],
            if (peers[i + 2] != null) 'pairKey': base64.encode(peers[i + 2] as Uint8List),
          }
      ],
      'cipher': cipher,
    };

/// A direct ROOM_READY's data, as brainCloud sends it once every member reached every other.
Map<String, dynamic> roomReady(String lobbyId, [int keepAliveRateSecs = 0]) => {
      'lobbyId': lobbyId,
      'connectData': {
        'type': 'direct',
        'peers': [],
        if (keepAliveRateSecs > 0) 'keepAliveRateSecs': keepAliveRateSecs,
      },
    };

/// The candidates player [from] sent to brainCloud, as brainCloud passes them on.
Map<String, dynamic> candidatesFrom(Player from, ServerCall call) {
  final data = call.getJsonData!;
  return {'lobbyId': data['lobbyId'], 'cxId': from.cxId, 'candidates': data['candidates']};
}

bool done(Player p) =>
    p.connector.state == DirectAttemptState.connected || p.connector.state == DirectAttemptState.failed;

Map<String, dynamic>? reported(Player p) {
  final calls = p.calls(ServiceOperation.directConnectResult).toList();
  if (calls.isEmpty) return null;
  expect(calls.length, 1);
  expect(calls.single.getJsonData!['lobbyId'], LOBBY);
  return calls.single.getJsonData!['peers'] as Map<String, dynamic>;
}

Future<void> sleep(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

/// A plain socket standing in for another player, or for someone on the path.
Future<RawDatagramSocket> bindLoopback() => RawDatagramSocket.bind(LOOPBACK, 0);

List<Datagram> drain(RawDatagramSocket s) {
  final got = <Datagram>[];
  for (Datagram? d = s.receive(); d != null; d = s.receive()) {
    got.add(d);
  }
  return got;
}

void main() {
  final players = <Player>[];
  final sockets = <RawDatagramSocket>[];

  tearDown(() {
    for (final p in players) {
      p.connector.takeConnection(LOBBY)?.socket.close();
      p.connector.onRttDisconnected();
    }
    players.clear();
    for (final s in sockets) {
      s.close();
    }
    sockets.clear();
  });

  Player newPlayer(String cxId, {bool enabled = true, int budgetMs = 3000}) {
    final p = Player(cxId);
    p.probe = NatProbe(null, (_) {})..enabled = enabled;
    p.connector = DirectConnector(null, p.probe, p.sent.add)
      // No STUN service here: localhost is the address the peer can reach
      ..localAddressesForTests = (() => [LOOPBACK])
      ..punchBudgetMsForTests = budgetMs;
    players.add(p);
    return p;
  }

  Future<RawDatagramSocket> socket() async {
    final s = await bindLoopback();
    // Never listened to, so receive() reads it directly
    sockets.add(s);
    return s;
  }

  /// Runs the players, passing candidates between them when [deliver] allows, until all are done.
  Future<void> runAll(List<Player> ps, int ms, bool Function(Player from, Player to) deliver) async {
    final clock = Stopwatch()..start();
    while (clock.elapsedMilliseconds < ms) {
      for (final p in ps) {
        p.connector.update();
        final sent = p.calls(ServiceOperation.sendDirectConnectCandidates).toList();
        while (p.candidatesDelivered < sent.length) {
          final call = sent[p.candidatesDelivered++];
          for (final other in ps) {
            if (other != p && deliver(p, other)) {
              other.connector.onLobbyEvent('DIRECT_CONNECT_CANDIDATES', candidatesFrom(p, call));
            }
          }
        }
      }
      if (ps.every(done)) return;
      await sleep(5);
    }
  }

  Future<void> run(Player a, Player b, [int ms = 5000]) => runAll({a, b}.toList(), ms, (_, __) => true);

  Future<void> start2(Player a, Player b, [Uint8List? keyForB]) async {
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, keyForB ?? KEY_AB]));
  }

  test('two players reach each other and report it', () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    expect(a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB])), isFalse,
        reason: 'passed on to the game');
    expect(b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB])), isFalse);
    await run(a, b);

    expect(a.connector.state, DirectAttemptState.connected);
    expect(b.connector.state, DirectAttemptState.connected);
    expect(reported(a), {CX_B: true});
    expect(reported(b), {CX_A: true});

    final bSeenByA = a.connector.peers.single;
    expect(bSeenByA.reached, isTrue);
    expect(bSeenByA.address, StunEndpoint(LOOPBACK, b.connector.port));
    expect(bSeenByA.roundTripMs, greaterThanOrEqualTo(0));

    final first = (a.calls(ServiceOperation.sendDirectConnectCandidates).single.getJsonData!['candidates'] as List).single;
    expect(first['type'], 'host');
    expect(first['ip'], '127.0.0.1');
    expect(first['port'], a.connector.port);

    expect(a.connector.takeConnection(LOBBY), isNull, reason: 'before ROOM_READY');
    a.connector.onRoomReady(roomReady(LOBBY, 30));
    final connection = a.connector.takeConnection(LOBBY)!;
    expect(connection.keepAliveRateSecs, 30);
    expect(connection.session.netId, 0);
    expect(connection.ownerCxId, CX_A);
    expect(connection.peers.single.cxId, CX_B);
    expect(a.connector.state, DirectAttemptState.none);
    expect(a.connector.takeConnection(LOBBY), isNull, reason: 'taken once');
    connection.socket.close();
  });

  test('a candidate it cannot send to is dropped, and the attempt connects through the others', () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    // As another LAN's address: Dart closes the socket on the failed send
    final unsendable = InternetAddress('255.255.255.255');
    b.connector.localAddressesForTests = () => [unsendable, LOOPBACK];
    await start2(a, b);
    await run(a, b);
    expect(a.connector.state, DirectAttemptState.connected);
    expect(b.connector.state, DirectAttemptState.connected);
    expect(reported(a), {CX_B: true});
    final socket = a.connector.socketForTests!;
    expect(socket.sendFailedTo(StunEndpoint(unsendable, b.connector.port)), isTrue);
    expect(socket.rebinds, 1, reason: 'not punched again');
    expect(socket.isDead, isFalse);
  });

  test('a socket that dies fails the attempt at once, reporting no peer reached', () async {
    final a = newPlayer(CX_A, budgetMs: 30000);
    newPlayer(CX_B);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    final clock = Stopwatch()..start();
    while (a.connector.state != DirectAttemptState.punching && clock.elapsedMilliseconds < 3000) {
      a.connector.update();
      await sleep(5);
    }
    expect(a.connector.state, DirectAttemptState.punching);
    a.connector.socketForTests!.killForTests();
    a.connector.update();
    expect(a.connector.state, DirectAttemptState.failed, reason: 'not at the 30 s deadline');
    expect(reported(a), {CX_B: false});
    expect(a.connector.socketForTests, isNull);
  });

  test('a ROOM_READY for another lobby, or naming a server, does not hand over', () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    await start2(a, b);
    await run(a, b);
    expect(a.connector.state, DirectAttemptState.connected);

    a.connector.onRoomReady(roomReady('24223:otherLobby:2'));
    expect(a.connector.takeConnection(LOBBY), isNull);
    expect(a.connector.state, DirectAttemptState.connected);

    a.connector.onRoomReady({
      'lobbyId': LOBBY,
      'connectData': {'address': 'relay.example', 'ports': {'udp': 9000}}
    });
    expect(a.connector.state, DirectAttemptState.failed);
    expect(a.connector.socketForTests, isNull);
    expect(a.connector.takeConnection(LOBBY), isNull);
  });

  test('ROOM_READY reaches the connector through filterEvent and is passed on', () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    await start2(a, b);
    await run(a, b);
    final message = {'service': 'lobby', 'operation': 'ROOM_READY', 'data': roomReady(LOBBY, 15)};
    final before = jsonEncode(message);
    expect(a.connector.filterEvent('lobby', 'room_ready', message), isFalse, reason: 'the game connects from it');
    expect(jsonEncode(message), before, reason: 'unchanged');
    final connection = a.connector.takeConnection(LOBBY)!;
    expect(connection.keepAliveRateSecs, 15);
    connection.socket.close();
  });

  test("the lobby owner is followed from the lobby's events after the handover", () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    await start2(a, b);
    await run(a, b);
    a.connector.onRoomReady(roomReady(LOBBY, 30));
    final connection = a.connector.takeConnection(LOBBY)!;
    expect(connection.lobbyOwnerCxId, CX_A);

    Map<String, dynamic> left(String lobby, String owner) => {
          'service': 'lobby',
          'operation': 'MEMBER_LEFT',
          'data': {'lobbyId': lobby, 'lobby': {'ownerCxId': owner}}
        };
    final message = left(LOBBY, CX_B);
    final before = jsonEncode(message);
    expect(a.connector.filterEvent('lobby', 'member_left', message), isFalse);
    expect(jsonEncode(message), before, reason: 'passed on unchanged');
    expect(connection.lobbyOwnerCxId, CX_B);

    a.connector.filterEvent('lobby', 'member_left', left('24223:otherLobby:2', CX_C));
    expect(connection.lobbyOwnerCxId, CX_B);
    connection.socket.close();
  });

  test('candidates that arrive before DIRECT_CONNECT are kept', () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB]));
    final clock = Stopwatch()..start();
    while (b.calls(ServiceOperation.sendDirectConnectCandidates).isEmpty && clock.elapsedMilliseconds < 3000) {
      b.connector.update();
      await sleep(5);
    }
    expect(
        a.connector.onLobbyEvent(
            'DIRECT_CONNECT_CANDIDATES', candidatesFrom(b, b.calls(ServiceOperation.sendDirectConnectCandidates).single)),
        isTrue);
    b.candidatesDelivered = 1;

    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    await run(a, b);
    expect(reported(a), {CX_B: true});
    expect(reported(b), {CX_A: true});
  });

  test("candidates are the library's, and only from a peer in the attempt", () async {
    final a = newPlayer(CX_A, budgetMs: 600);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    final candidates = {
      'lobbyId': LOBBY,
      'cxId': CX_C,
      'candidates': [
        {'type': 'host', 'ip': '127.0.0.1', 'port': 9}
      ]
    };
    expect(a.connector.onLobbyEvent('DIRECT_CONNECT_CANDIDATES', candidates), isTrue);
    await runAll([a], 2000, (_, __) => true);
    expect(a.connector.peers.single.candidates, isEmpty, reason: 'C is not a peer in this attempt');
    expect(reported(a), {CX_B: false});
  });

  test("a peer never heard from is reported not reached before the server's timer", () async {
    final a = newPlayer(CX_A, budgetMs: 500);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    await runAll([a], 3000, (_, __) => true);
    expect(a.connector.state, DirectAttemptState.failed);
    expect(reported(a), {CX_B: false});
    expect(a.connector.takeConnection(LOBBY), isNull);
  });

  test('a player with another key is never reached', () async {
    final a = newPlayer(CX_A, budgetMs: 800), b = newPlayer(CX_B, budgetMs: 800);
    await start2(a, b, Uint8List.fromList(List.generate(16, (i) => 100 + i)));
    await run(a, b, 3000);
    expect(reported(a), {CX_B: false});
    expect(reported(b), {CX_A: false});
    expect(a.connector.peers.single.address, isNull, reason: 'nothing that did not open moved the address');
  });

  test('DIRECT_CONNECT_FAILED stops the attempt, with nothing to report', () async {
    final a = newPlayer(CX_A);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    a.connector.update();
    expect(a.connector.onLobbyEvent('DIRECT_CONNECT_FAILED', {'lobbyId': LOBBY, 'reason': 'MEMBER_LEFT'}), isFalse);
    expect(a.connector.state, DirectAttemptState.failed);
    await runAll([a], 300, (_, __) => true);
    expect(reported(a), isNull);
  });

  test('turned off, every peer is reported not reached at once', () {
    final a = newPlayer(CX_A, enabled: false);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    expect(a.connector.state, DirectAttemptState.failed);
    expect(reported(a), {CX_B: false});
    expect(a.calls(ServiceOperation.sendDirectConnectCandidates), isEmpty, reason: 'no address is shared');
  });

  for (final cipher in ['aes-512-future', null]) {
    test('a cipher this library does not support is refused: $cipher', () {
      final a = newPlayer(CX_A);
      a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, cipher, [CX_B, 1, KEY_AB]));
      expect(reported(a), {CX_B: false});
      expect(a.calls(ServiceOperation.sendDirectConnectCandidates), isEmpty);
    });
  }

  test('a net id the relay protocol cannot address is refused, and reported', () {
    final a = newPlayer(CX_A);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 40, KEY_AB]));
    expect(reported(a), {CX_B: false});
    expect(a.calls(ServiceOperation.sendDirectConnectCandidates), isEmpty);
    final c = newPlayer(CX_C);
    c.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(40, CX_A, CIPHER, [CX_A, 0, KEY_AB]));
    expect(reported(c), {CX_A: false}, reason: "this player's own");
  });

  test('while waiting to be taken over, each peer is punched to keep the path open', () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    await start2(a, b);
    await run(a, b);
    expect(a.connector.state, DirectAttemptState.connected);
    a.connector.keepMappingMsForTests = 50;
    final openedByB = b.connector.datagramsOpened;
    final clock = Stopwatch()..start();
    while (clock.elapsedMilliseconds < 400) {
      a.connector.update();
      b.connector.update();
      await sleep(5);
    }
    expect(b.connector.datagramsOpened - openedByB, greaterThanOrEqualTo(3), reason: 'A kept punching B');
    expect(a.connector.state, DirectAttemptState.connected);
  });

  test("a peer's address only moves to a later datagram", () {
    final peer = DirectPeer(CX_B, 1);
    final first = StunEndpoint(LOOPBACK, 1000), second = StunEndpoint(LOOPBACK, 2000);
    final epoch1 = DirectPacket.makeEpoch(Uint8List(4), 1), epoch2 = DirectPacket.makeEpoch(Uint8List(4), 2);
    peer.moveAddress(first, epoch1, 5);
    peer.moveAddress(second, epoch1, 4);
    expect(peer.address, first, reason: 'an earlier sequence number');
    peer.moveAddress(second, epoch1, 5);
    expect(peer.address, first, reason: 'the same datagram again');
    peer.moveAddress(second, epoch2, 0);
    expect(peer.address, second, reason: 'a later epoch');
    peer.moveAddress(first, epoch1, 99);
    expect(peer.address, second, reason: 'an earlier epoch');
  });

  test('a peer without a pair key is refused', () {
    final a = newPlayer(CX_A);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, null]));
    expect(reported(a), {CX_B: false});
    expect(a.calls(ServiceOperation.sendDirectConnectCandidates), isEmpty);
  });

  test("the game's copy of DIRECT_CONNECT has no pair keys", () {
    final a = newPlayer(CX_A);
    final message = {
      'service': 'lobby',
      'operation': 'DIRECT_CONNECT',
      'data': directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB])
    };
    expect(a.connector.filterEvent('lobby', 'direct_connect', message), isFalse);
    final forGame = jsonEncode(message);
    expect(forGame, isNot(contains('pairKey')));
    expect(forGame, isNot(contains(base64.encode(KEY_AB))));
    final peer = ((message['data'] as Map)['peers'] as List).single;
    expect(peer['cxId'], CX_B);
    expect(peer['netId'], 1);
    expect(a.connector.state, DirectAttemptState.gathering, reason: 'and the library took part');
  });

  test('standing aside, the connector takes no part and consumes nothing', () {
    final a = newPlayer(CX_A, enabled: false)..connector.standAside = true;
    expect(a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB])), isFalse);
    expect(a.connector.onLobbyEvent('DIRECT_CONNECT_CANDIDATES', {'lobbyId': LOBBY, 'cxId': CX_B, 'candidates': []}),
        isFalse);
    a.connector.update();
    expect(a.connector.state, DirectAttemptState.none);
    expect(a.sent, isEmpty);
  });

  test('three players each reach both others', () async {
    final keyAC = Uint8List.fromList(List.generate(16, (i) => 40 + i));
    final keyBC = Uint8List.fromList(List.generate(16, (i) => 70 + i));
    final a = newPlayer(CX_A), b = newPlayer(CX_B), c = newPlayer(CX_C);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB, CX_C, 2, keyAC]));
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB, CX_C, 2, keyBC]));
    c.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(2, CX_A, CIPHER, [CX_A, 0, keyAC, CX_B, 1, keyBC]));
    await runAll([a, b, c], 5000, (_, __) => true);
    expect(reported(a), {CX_B: true, CX_C: true});
    expect(reported(b), {CX_A: true, CX_C: true});
    expect(reported(c), {CX_A: true, CX_B: true});
  });

  test('a peer is also punched where its punches come from', () async {
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    await start2(a, b);
    await runAll([a, b], 5000, (from, _) => from == b);
    expect(b.connector.peers.single.candidates, isEmpty, reason: "A's candidates never arrived");
    expect(reported(a), {CX_B: true});
    expect(reported(b), {CX_A: true});
  });

  test('gathering offers the public address STUN sees', () async {
    final stun = await socket();
    var requests = 0;
    stun.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (Datagram? d = stun.receive(); d != null; d = stun.receive()) {
        final b = d.data;
        if (b.length < 20 || b[0] != 0 || b[1] != 1) continue;
        ++requests;
        final reply = Uint8List(40)
          ..[0] = 1
          ..[1] = 1
          ..[3] = 20
          ..setRange(4, 20, b, 4)
          ..[21] = 0x20
          ..[23] = 8
          ..[25] = 1;
        final port = d.port ^ 0x2112;
        reply[26] = port >> 8;
        reply[27] = port;
        for (var i = 0; i < 4; ++i) {
          reply[28 + i] = d.address.rawAddress[i] ^ reply[4 + i];
        }
        reply
          ..[32] = 0x80
          ..[33] = 0x28
          ..[35] = 4;
        ByteData.sublistView(reply).setUint32(36, StunClient.fingerprint(reply, 32));
        stun.send(reply, d.address, d.port);
      }
    });
    final a = newPlayer(CX_A), b = newPlayer(CX_B);
    for (final p in [a, b]) {
      p.probe.setStunSection({'host': '127.0.0.1', 'port': stun.port});
      p.connector.localAddressesForTests = () => []; // STUN's answer alone
    }
    await start2(a, b);
    await run(a, b);
    final sent = (a.calls(ServiceOperation.sendDirectConnectCandidates).single.getJsonData!['candidates'] as List).single;
    expect(sent['type'], 'srflx');
    expect(sent['port'], a.connector.port, reason: "asked from the game's own socket");
    expect(requests, greaterThanOrEqualTo(2));
    expect(reported(a), {CX_B: true});
    expect(reported(b), {CX_A: true});
  });

  // B's side of the pair, played by hand from a plain socket
  DirectSession sessionOf(int me, int peer) => DirectSession(CIPHER, me, {peer: KEY_AB});
  Uint8List punchFrom(DirectSession s, int peer, int type, List<int> id) =>
      s.senderFor(peer).seal(Uint8List.fromList([type, ...id]), 0, 5);

  test('an acknowledgement of a punch never sent does not reach the peer', () async {
    final a = newPlayer(CX_A, budgetMs: 800);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    await runAll([a], 200, (_, __) => false);
    expect(a.connector.state, DirectAttemptState.punching);
    final s = await socket();
    s.send(punchFrom(sessionOf(1, 0), 0, DirectConnector.PUNCH_ACK, [0x7F, 0, 0, 1]), LOOPBACK, a.connector.port);
    await runAll([a], 2000, (_, __) => false);
    expect(a.connector.peers.single.reached, isFalse);
    expect(reported(a), {CX_B: false});
  });

  test('candidates from a non-peer while punching are ignored', () async {
    final a = newPlayer(CX_A, budgetMs: 800);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    await runAll([a], 200, (_, __) => false);
    expect(a.connector.state, DirectAttemptState.punching);
    expect(
        a.connector.onLobbyEvent('DIRECT_CONNECT_CANDIDATES', {
          'lobbyId': LOBBY,
          'cxId': CX_C,
          'candidates': [
            {'type': 'host', 'ip': '127.0.0.1', 'port': 9}
          ]
        }),
        isTrue);
    expect(a.connector.peers.single.candidates, isEmpty);
  });

  test('a new attempt while still gathering does not wait for the old one', () async {
    // A STUN service that never answers keeps the first attempt gathering
    final silent = await socket();
    final a = newPlayer(CX_A);
    a.probe.setStunSection({'host': '127.0.0.1', 'port': silent.port});
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    await sleep(100);
    expect(a.connector.state, DirectAttemptState.gathering);
    final first = a.connector.socketForTests!;

    final clock = Stopwatch()..start();
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    expect(clock.elapsedMilliseconds, lessThan(200));
    // Unlike C#, closing a socket a probe is reading is safe in Dart, so it closes at once
    expect(first.isClosed, isTrue);

    // And the new attempt gets its own result, not the abandoned one's
    await runAll([a], 3000, (_, __) => false);
    expect(a.calls(ServiceOperation.sendDirectConnectCandidates).length, 1);
  });

  test('only punch-sized datagrams are opened', () async {
    final a = newPlayer(CX_A, budgetMs: 800);
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    await runAll([a], 200, (_, __) => false);
    final b = sessionOf(1, 0);
    final big = b.senderFor(0).seal(Uint8List(1000), 0, 1000);
    final s = await socket();
    for (var i = 0; i < 20; ++i) {
      s.send(big, LOOPBACK, a.connector.port);
    }
    await runAll([a], 300, (_, __) => false);
    expect(a.connector.datagramsOpened, 0);
    s.send(punchFrom(b, 0, DirectConnector.PUNCH, [0, 0, 0, 1]), LOOPBACK, a.connector.port);
    await runAll([a], 300, (_, __) => false);
    expect(a.connector.datagramsOpened, 1, reason: 'a punch is');
  });

  test('old punches are forgotten', () async {
    final a = newPlayer(CX_A, budgetMs: 1500)..connector.punchRecordMsForTests = 300;
    a.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(0, CX_A, CIPHER, [CX_B, 1, KEY_AB]));
    a.connector.onLobbyEvent('DIRECT_CONNECT_CANDIDATES', {
      'lobbyId': LOBBY,
      'cxId': CX_B,
      'candidates': [
        {'type': 'host', 'ip': '127.0.0.1', 'port': 9}
      ]
    });
    await runAll([a], 1200, (_, __) => false);
    // One address punched every 100 ms, each remembered for 300 ms
    expect(a.connector.punchesRemembered, inInclusiveRange(1, 6));
  });

  test("events are recognised whatever their case", () {
    final a = newPlayer(CX_A);
    final candidates = {
      'service': 'lobby',
      'operation': 'DIRECT_CONNECT_CANDIDATES',
      'data': {
        'lobbyId': LOBBY,
        'cxId': CX_B,
        'candidates': [
          {'type': 'host', 'ip': '10.1.2.3', 'port': 4000}
        ]
      }
    };
    expect(a.connector.filterEvent('LOBBY', 'direct_connect_candidates', candidates), isTrue, reason: 'kept from the game');
  });

  test("through RTTComms, the attempt's events are the library's", () {
    final rtt = RTTComms(BrainCloudClient(null));
    final toGame = <RTTCommandResponse>[];
    rtt.registerRTTCallback(ServiceName.lobby, toGame.add);
    rtt.receiveForTests(jsonEncode({
      'service': 'lobby',
      'operation': 'DIRECT_CONNECT_CANDIDATES',
      'data': {
        'lobbyId': LOBBY,
        'cxId': CX_B,
        'candidates': [
          {'type': 'host', 'ip': '10.1.2.3', 'port': 4000}
        ]
      }
    }));
    rtt.receiveForTests(jsonEncode({'service': 'lobby', 'operation': 'STARTING', 'data': {'lobbyId': LOBBY}}));
    rtt.update();
    expect(toGame.length, 1, reason: 'only STARTING reaches the game');
    expect(toGame.single.operation, 'STARTING');
    expect(toGame.toString(), isNot(contains('10.1.2.3')));
  });

  test("a peer's cxId in an RTT message never becomes this player's connection id", () {
    final rtt = RTTComms(BrainCloudClient(null));
    rtt.receiveForTests(jsonEncode({'service': 'rtt', 'operation': 'CONNECT', 'data': {'cxId': CX_A, 'evs': 'evs-a', 'heartbeatSeconds': 30}}));
    rtt.receiveForTests(jsonEncode({
      'service': 'lobby',
      'operation': 'DIRECT_CONNECT_CANDIDATES',
      'data': {'lobbyId': LOBBY, 'cxId': CX_B, 'candidates': []}
    }));
    expect(rtt.rttConnectionID, CX_A);
    expect(rtt.rttEventServer, 'evs-a');
  });

  test('the failure callback never gets a direct connect message', () {
    RTTCommandResponse r(String op, Map<String, dynamic> data) =>
        RTTCommandResponse(service: 'lobby', operation: op, data: data);
    expect(RTTComms.forFailureCallback(r('direct_connect_candidates', {'candidates': []})), 'RTT connection closed');
    expect(RTTComms.forFailureCallback(r('direct_connect', {'pairKey': 'AQID'})), 'RTT connection closed');
    expect(RTTComms.forFailureCallback(r('starting', {'x': 1})), {'x': 1});
  });

  test('a punch from an unknown address earns a few punches back, not a stream', () async {
    final b = newPlayer(CX_B, budgetMs: 1500);
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB]));
    await runAll([b], 200, (_, __) => false);
    expect(b.connector.state, DirectAttemptState.punching);
    final elsewhere = await socket();
    elsewhere.send(punchFrom(sessionOf(0, 1), 1, DirectConnector.PUNCH, [0, 0, 0, 9]), LOOPBACK, b.connector.port);
    await runAll([b], 1000, (_, __) => false);
    expect(drain(elsewhere).length, 1 + DirectConnector.TRIGGERED_PUNCHES,
        reason: 'its PUNCH_ACK, and TRIGGERED_PUNCHES punches back');
    await runAll([b], 400, (_, __) => false);
    expect(drain(elsewhere), isEmpty, reason: 'and then nothing more');
  });

  test('a lost punch back is retried', () async {
    final b = newPlayer(CX_B, budgetMs: 2000);
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB]));
    await runAll([b], 200, (_, __) => false);
    final aSession = sessionOf(0, 1);
    final a = await socket();
    a.send(punchFrom(aSession, 1, DirectConnector.PUNCH, [0, 0, 0, 1]), LOOPBACK, b.connector.port);

    var punchesSeen = 0;
    final clock = Stopwatch()..start();
    while (!b.connector.peers.single.reached && clock.elapsedMilliseconds < 1500) {
      b.connector.update();
      for (final d in drain(a)) {
        final packet = aSession.receiverFor(1).open(d.data, d.data.length);
        if (packet == null || packet[0] != DirectConnector.PUNCH) continue;
        // The first is lost; the second is answered
        if (++punchesSeen == 2) {
          a.send(punchFrom(aSession, 1, DirectConnector.PUNCH_ACK, packet.sublist(1)), LOOPBACK, b.connector.port);
        }
      }
      await sleep(5);
    }
    expect(punchesSeen, greaterThanOrEqualTo(2));
    expect(b.connector.peers.single.reached, isTrue);
  });

  test('a repeat punch renews the count without an extra punch now', () async {
    final b = newPlayer(CX_B, budgetMs: 1500);
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB]));
    await runAll([b], 200, (_, __) => false);
    final aSession = sessionOf(0, 1);
    final a = await socket();
    a.send(punchFrom(aSession, 1, DirectConnector.PUNCH, [0, 0, 0, 1]), LOOPBACK, b.connector.port);
    a.send(punchFrom(aSession, 1, DirectConnector.PUNCH, [0, 0, 0, 2]), LOOPBACK, b.connector.port);
    await sleep(20);
    await runAll([b], 1000, (_, __) => false);
    expect(drain(a).length, 2 + DirectConnector.TRIGGERED_PUNCHES);
  });

  test('an address that is paid up gives its slot back', () async {
    final b = newPlayer(CX_B, budgetMs: 2500);
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB]));
    await runAll([b], 200, (_, __) => false);
    final aSession = sessionOf(0, 1);
    for (var i = 0; i < DirectConnector.MAX_CANDIDATES; ++i) {
      final filler = await socket();
      filler.send(punchFrom(aSession, 1, DirectConnector.PUNCH, [0, 0, 1, i]), LOOPBACK, b.connector.port);
    }
    await runAll([b], 800, (_, __) => false);
    final late = await socket();
    late.send(punchFrom(aSession, 1, DirectConnector.PUNCH, [0, 0, 2, 0]), LOOPBACK, b.connector.port);
    await runAll([b], 300, (_, __) => false);
    expect(drain(late).length, greaterThan(1), reason: 'its acknowledgement and at least one punch back');
  });

  test('two unknown addresses in one burst are both punched back', () async {
    final b = newPlayer(CX_B, budgetMs: 1500);
    b.connector.onLobbyEvent('DIRECT_CONNECT', directConnect(1, CX_A, CIPHER, [CX_A, 0, KEY_AB]));
    await runAll([b], 200, (_, __) => false);
    final aSession = sessionOf(0, 1);
    final first = await socket(), second = await socket();
    first.send(punchFrom(aSession, 1, DirectConnector.PUNCH, [0, 0, 0, 1]), LOOPBACK, b.connector.port);
    second.send(punchFrom(aSession, 1, DirectConnector.PUNCH, [0, 0, 0, 2]), LOOPBACK, b.connector.port);
    await runAll([b], 1000, (_, __) => false);
    expect(drain(first).length, 1 + DirectConnector.TRIGGERED_PUNCHES);
    expect(drain(second).length, 1 + DirectConnector.TRIGGERED_PUNCHES, reason: 'neither starves the other');
  });

  test('other events pass through unchanged', () {
    final a = newPlayer(CX_A);
    final message = {'service': 'lobby', 'operation': 'STARTING', 'data': {'lobbyId': LOBBY}};
    final before = jsonEncode(message);
    expect(a.connector.filterEvent('lobby', 'starting', message), isFalse);
    expect(jsonEncode(message), before);
    expect(a.connector.filterEvent('chat', 'direct_connect', message), isFalse, reason: "only the lobby service's");
    expect(a.connector.state, DirectAttemptState.none);
  });

  test("the log shows neither pair keys nor other players' addresses", () {
    const start = '{"operation":"DIRECT_CONNECT","data":{"peers":[{"cxId":"x","netId":1,"pairKey" : "AQID+/BAUGBw=="}]}}';
    const candidates = '{"operation":"DIRECT_CONNECT_CANDIDATES","data":{"cxId":"x","candidates":[{"type":"host","ip":"10.1.2.3","port":4000},{"type":"srflx","ip":"203.0.113.9","port":4001}]}}';
    expect(DirectConnector.redactForLog(start), isNot(contains('AQID')));
    expect(DirectConnector.redactForLog(start), contains('"cxId":"x"'));
    expect(DirectConnector.redactForLog(candidates), allOf(isNot(contains('10.1.2.3')), isNot(contains('203.0.113.9'))));
    expect(DirectConnector.redactForLog(candidates), contains('DIRECT_CONNECT_CANDIDATES'));
  });

  test('the network report lists the ciphers this build supports', () {
    final natInfo = NatReport(StunClient.MAPPING_EIM, true, null, null).toNatInfo();
    expect(natInfo['crypto'], DirectPacket.supportedCiphers);
    expect(natInfo['crypto'], contains(DirectPacket.CIPHER_HMAC_SHA256));
  });
}
