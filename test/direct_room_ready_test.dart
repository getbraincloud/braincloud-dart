// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// Port of the C# TestRelayRoomReady: connectFromRoomReady with no server, against ROOM_READY events
// shaped as brainCloud sends them.

import 'dart:convert';

import 'package:braincloud/braincloud.dart';
import 'package:test/test.dart';

// A brainCloud relay server, with secure relay connections enabled for the app
const RELAY = '{"service":"lobby","operation":"ROOM_READY","data":{'
    '"lobbyId":"23823:relayLobby:7","passcode":"pc1",'
    '"connectData":{"address":"16.55.84.249","ports":{"ws":9001,"tcp":9000,"udp":9002},'
    '"secureUrl":"wss://node-1.hosted.example.com/9001"}}}';

// The same server without secure relay connections enabled for the app
const RELAY_NO_SECURE = '{"operation":"ROOM_READY","data":{'
    '"lobbyId":"23823:relayLobby:7","passcode":"pc1",'
    '"connectData":{"address":"16.55.84.249","ports":{"ws":9001,"tcp":9000,"udp":9002}}}}';

// Edgegap: one port per protocol, keyed by the protocol
const EDGEGAP = '{"operation":"ROOM_READY","data":{"lobbyId":"l2","passcode":"pc2",'
    '"connectData":{"address":"203.0.113.5","ports":{"udp":31001,"ws":31002,"wss":31003}}}}';

const GAMELIFT = '{"operation":"ROOM_READY","data":{"lobbyId":"l3","passcode":"pc3",'
    '"connectData":{"address":"198.51.100.7","ports":{"gamelift":7777}}}}';

const I3D = '{"operation":"ROOM_READY","data":{"lobbyId":"l4","passcode":"pc4",'
    '"connectData":{"address":"198.51.100.8","ports":{"i3d":8888}}}}';

const DIRECT = '{"operation":"ROOM_READY","data":{"lobbyId":"l5","passcode":"",'
    '"connectData":{"type":"direct","peers":[{"cxId":"a","netId":0},{"cxId":"b","netId":1}]}}}';

const DIRECT_NO_LOBBY = '{"operation":"ROOM_READY","data":{"passcode":"",'
    '"connectData":{"type":"direct","peers":[{"cxId":"a","netId":0},{"cxId":"b","netId":1}]}}}';

RoomReadyConnectOptions resolve(String json, RelayConnectionType preferred, bool ssl) =>
    BrainCloudRelay.resolveRoomReady(preferred, ssl, jsonDecode(json) as Map<String, dynamic>);

void main() {
  for (final (type, port) in [
    (RelayConnectionType.udp, 9002),
    (RelayConnectionType.tcp, 9000),
    (RelayConnectionType.websocket, 9001)
  ]) {
    test('relay server: the port for the preferred type (${type.name})', () {
      final r = resolve(RELAY, type, false);
      expect(r.error, isNull);
      expect(r.connectionType, type);
      expect(r.options!.host, '16.55.84.249');
      expect(r.options!.port, port);
      expect(r.options!.ssl, isFalse);
      expect(r.options!.passcode, 'pc1');
      expect(r.options!.lobbyId, '23823:relayLobby:7');
    });
  }

  test('relay server: a secure WebSocket uses the secureUrl as given', () {
    final r = resolve(RELAY, RelayConnectionType.websocket, true);
    expect(r.error, isNull);
    expect(r.connectionType, RelayConnectionType.websocket);
    expect(r.options!.ssl, isTrue);
    expect(r.options!.host, 'wss://node-1.hosted.example.com/9001');
    expect(r.options!.port, 0);
  });

  test('relay server: a secure WebSocket needs no address or ports', () {
    const wssOnly = '{"operation":"ROOM_READY","data":{"lobbyId":"l6","passcode":"pc6",'
        '"connectData":{"secureUrl":"wss://node-1.hosted.example.com/9001"}}}';
    final r = resolve(wssOnly, RelayConnectionType.websocket, true);
    expect(r.error, isNull);
    expect(r.options!.host, 'wss://node-1.hosted.example.com/9001');
    expect(r.options!.ssl, isTrue);
    expect(resolve(wssOnly, RelayConnectionType.udp, false).error, contains('no address or ports'));
  });

  test('ssl is ignored for UDP and TCP', () {
    final r = resolve(RELAY, RelayConnectionType.udp, true);
    expect(r.error, isNull);
    expect(r.options!.ssl, isFalse);
    expect(r.options!.port, 9002);
  });

  test('a secure WebSocket asked for but none offered fails rather than fall back', () {
    expect(resolve(RELAY_NO_SECURE, RelayConnectionType.websocket, true).error, contains('secure WebSocket'));
  });

  test('Edgegap: the port for the preferred type', () {
    final r = resolve(EDGEGAP, RelayConnectionType.udp, false);
    expect(r.error, isNull);
    expect(r.options!.host, '203.0.113.5');
    expect(r.options!.port, 31001);
  });

  test('Edgegap offers no secure WebSocket, even with a wss port', () {
    expect(resolve(EDGEGAP, RelayConnectionType.websocket, true).error, contains('secure WebSocket'));
  });

  test('Edgegap: a port not offered says which are', () {
    final error = resolve(EDGEGAP, RelayConnectionType.tcp, false).error;
    expect(error, contains('no tcp port'));
    expect(error, contains('udp'));
  });

  for (final (json, host, port, passcode) in [(GAMELIFT, '198.51.100.7', 7777, 'pc3'), (I3D, '198.51.100.8', 8888, 'pc4')]) {
    test('GameLift and i3D use their one port over WebSocket without SSL ($host)', () {
      final r = resolve(json, RelayConnectionType.udp, false);
      expect(r.error, isNull);
      expect(r.connectionType, RelayConnectionType.websocket);
      expect(r.options!.ssl, isFalse);
      expect(r.options!.host, host);
      expect(r.options!.port, port);
      expect(r.options!.passcode, passcode);
      expect(resolve(json, RelayConnectionType.websocket, true).error, contains('secure WebSocket'));
    });
  }

  test('a direct room connects directly with the lobby id alone', () {
    for (final preferred in [RelayConnectionType.udp, RelayConnectionType.websocket, RelayConnectionType.tcp]) {
      for (final ssl in [false, true]) {
        final r = resolve(DIRECT, preferred, ssl);
        expect(r.error, isNull);
        expect(r.connectionType, RelayConnectionType.direct);
        expect(r.options!.lobbyId, 'l5');
        expect(r.options!.host, isEmpty);
      }
    }
    expect(resolve(DIRECT_NO_LOBBY, RelayConnectionType.udp, false).error, contains('no lobbyId'));
  });

  test("the event's data object alone is accepted", () {
    final data = (jsonDecode(RELAY) as Map<String, dynamic>)['data'] as Map<String, dynamic>;
    final r = BrainCloudRelay.resolveRoomReady(RelayConnectionType.udp, false, data);
    expect(r.error, isNull);
    expect(r.options!.port, 9002);
    expect(r.options!.passcode, 'pc1');
  });

  test('a missing passcode or lobby id is refused', () {
    expect(resolve(RELAY.replaceFirst('"passcode":"pc1",', ''), RelayConnectionType.udp, false).error,
        contains('no passcode'));
    expect(resolve(RELAY.replaceFirst('"lobbyId":"23823:relayLobby:7",', ''), RelayConnectionType.udp, false).error,
        contains('no lobbyId'));
  });

  test('connectFromRoomReady reports an unusable event to the failure callback', () {
    final relay = BrainCloudClient(null).relayService;
    for (final Object? event in ['not json', '[1, 2]', null, DIRECT_NO_LOBBY, 42]) {
      int? status, reason;
      Object? error;
      relay.connectFromRoomReady(
          preferredType: RelayConnectionType.udp,
          useSsl: false,
          roomReady: event,
          onFailure: (s, r, e) {
            status = s;
            reason = r;
            error = e;
          });
      expect(status, 403, reason: 'for $event');
      expect(reason, ReasonCodes.rsClientError, reason: 'for $event');
      expect((error as Map)['status_message'], contains('cannot connect from ROOM_READY'), reason: 'for $event');
    }
    // No failure callback: nothing to report to, and nothing thrown
    expect(() => relay.connectFromRoomReady(preferredType: RelayConnectionType.udp, useSsl: false, roomReady: 'not json'),
        returnsNormally);
  });

  test('tryGetConnectOptionsFromRoomReady gives the choice without connecting', () {
    final relay = BrainCloudClient(null).relayService;
    var r = relay.tryGetConnectOptionsFromRoomReady(preferredType: RelayConnectionType.udp, useSsl: true, roomReady: GAMELIFT);
    expect(r.ok, isFalse);
    expect(r.error, contains('secure WebSocket'));

    r = relay.tryGetConnectOptionsFromRoomReady(preferredType: RelayConnectionType.tcp, useSsl: false, roomReady: RELAY);
    expect(r.ok, isTrue);
    expect(r.error, isNull);
    expect(r.connectionType, RelayConnectionType.tcp);
    expect(r.options!.port, 9000);
    expect(relay.isConnected(), isFalse, reason: 'it only works out the options');

    // A parsed map works as well as JSON
    r = relay.tryGetConnectOptionsFromRoomReady(
        preferredType: RelayConnectionType.tcp, useSsl: false, roomReady: jsonDecode(RELAY));
    expect(r.ok, isTrue);

    r = relay.tryGetConnectOptionsFromRoomReady(preferredType: RelayConnectionType.tcp, useSsl: false, roomReady: 'not json');
    expect(r.ok, isFalse);
    expect(r.error, isNotNull);
  });

  test('connectFromRoomReady hands a usable event to connect', () {
    // connect refuses a client that is not authenticated, which shows the event got that far
    final relay = BrainCloudClient(null).relayService;
    int? reason;
    relay.connectFromRoomReady(
        preferredType: RelayConnectionType.udp, useSsl: false, roomReady: RELAY, onFailure: (s, r, e) => reason = r);
    expect(reason, ReasonCodes.noSession);
    expect(relay.connectionType, RelayConnectionType.invalid);
  });

  test('other events and bad input are refused', () {
    expect(resolve(RELAY.replaceFirst('ROOM_READY', 'ROOM_ASSIGNED'), RelayConnectionType.udp, false).error,
        contains('not ROOM_ASSIGNED'));
    expect(BrainCloudRelay.resolveRoomReady(RelayConnectionType.udp, false, null).error, isNotNull);
    expect(resolve('{"operation":"ROOM_READY","data":{}}', RelayConnectionType.udp, false).error,
        contains('no connectData'));
    expect(resolve(RELAY, RelayConnectionType.invalid, false).error, contains('WEBSOCKET, TCP or UDP'));
  });
}
