// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// Port of the C# TestStunClient: the STUN codec against RFC 5769, and the network test against
// STUN responders on loopback. No brainCloud server.

import 'dart:io';
import 'dart:typed_data';

import 'package:braincloud/src/internal/direct/direct_udp.dart';
import 'package:braincloud/src/internal/direct/nat_probe.dart';
import 'package:braincloud/src/internal/direct/stun_client.dart';
import 'package:braincloud/src/internal/server_call.dart';
import 'package:test/test.dart';

Uint8List hex(String s) => Uint8List.fromList(
    s.split(' ').where((p) => p.isNotEmpty).map((p) => int.parse(p, radix: 16)).toList());

final TX = hex('b7 e7 a7 01 bc 34 d6 86 fa 87 df ae');

/// A Binding success response to TX carrying the given attributes, optionally with a FINGERPRINT.
Uint8List response(Uint8List attributes, [bool withFingerprint = false]) {
  final body = attributes.length + (withFingerprint ? 8 : 0);
  final msg = Uint8List(20 + body)
    ..setAll(0, hex('01 01'))
    ..[2] = body >> 8
    ..[3] = body
    ..setAll(4, hex('21 12 a4 42'))
    ..setAll(8, TX)
    ..setAll(20, attributes);
  if (withFingerprint) {
    final at = 20 + attributes.length;
    msg.setAll(at, hex('80 28 00 04'));
    ByteData.sublistView(msg).setUint32(at + 4, StunClient.fingerprint(msg, at));
  }
  return msg;
}

/// A STUN server on loopback answering as the brainCloud service does: XOR-MAPPED-ADDRESS then
/// FINGERPRINT, and no reply to a request it will not serve.
class FakeStun {
  final RawDatagramSocket _socket;
  StunEndpoint Function(StunEndpoint from)? mapTo;
  Uint8List? requiredToken;
  bool silent = false;
  int dropFirst = 0;
  int requests = 0;

  FakeStun._(this._socket) {
    _socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      for (Datagram? d = _socket.receive(); d != null; d = _socket.receive()) {
        _handle(d);
      }
    });
  }

  static Future<FakeStun> start() async => FakeStun._(await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0));

  StunEndpoint get endPoint => StunEndpoint(InternetAddress.loopbackIPv4, _socket.port);

  void close() => _socket.close();

  void _handle(Datagram d) {
    final b = d.data;
    if (b.length < 20 || b[0] != 0 || b[1] != 1) return;
    final count = ++requests;
    if (silent || count <= dropFirst || !_hasToken(b)) return;
    final source = StunEndpoint(d.address, d.port);
    final mapped = mapTo != null ? mapTo!(source) : source;
    _socket.send(_answer(b, mapped), d.address, d.port);
  }

  bool _hasToken(Uint8List msg) {
    final token = requiredToken;
    if (token == null) return true;
    if (msg.length < 24 + token.length) return false;
    if (msg[20] != 0xBC || msg[21] != 0x01 || ((msg[22] << 8) | msg[23]) != token.length) return false;
    for (var i = 0; i < token.length; ++i) {
      if (msg[24 + i] != token[i]) return false;
    }
    return true;
  }

  static Uint8List _answer(Uint8List request, StunEndpoint mapped) {
    final msg = Uint8List(40)
      ..[0] = 0x01
      ..[1] = 0x01
      ..[3] = 20
      ..setRange(4, 20, request, 4)
      ..[21] = 0x20
      ..[23] = 8
      ..[25] = 0x01;
    final port = mapped.port ^ 0x2112;
    msg[26] = port >> 8;
    msg[27] = port;
    final ip = mapped.address.rawAddress;
    for (var i = 0; i < 4; ++i) {
      msg[28 + i] = ip[i] ^ msg[4 + i];
    }
    msg
      ..[32] = 0x80
      ..[33] = 0x28
      ..[35] = 4;
    ByteData.sublistView(msg).setUint32(36, StunClient.fingerprint(msg, 32));
    return msg;
  }
}

void main() {
  final servers = <FakeStun>[];
  Future<FakeStun> start() async {
    final s = await FakeStun.start();
    servers.add(s);
    return s;
  }

  tearDown(() {
    for (final s in servers) {
      s.close();
    }
    servers.clear();
  });

  // Shorter timeouts than the library's, with room for a slow machine
  Future<List<StunResult>> probeWithToken(Uint8List? token, List<FakeStun> to) async {
    final socket = await DirectUdp.bind(InternetAddress.loopbackIPv4);
    try {
      return await StunClient.probe(socket, [for (final s in to) s.endPoint], token, attempts: 3, firstTimeoutMs: 200);
    } finally {
      socket.close();
    }
  }

  Future<List<StunResult>> probe(List<FakeStun> to) => probeWithToken(null, to);

  String errors(List<StunResult> r) => r.map((x) => '${x.server}: ${x.error ?? "ok"}').join('; ');

  group('codec', () {
    test('FINGERPRINT matches the RFC 5769 sample request', () {
      final request = hex('00 01 00 58 21 12 a4 42 b7 e7 a7 01 bc 34 d6 86 fa 87 df ae 80 22 00 10 53 54 55 4e 20 74 65 73 74 20 63 6c 69 65 6e 74 '
          '00 24 00 04 6e 00 01 ff 80 29 00 08 93 2f f9 b1 51 26 3b 36 00 06 00 09 65 76 74 6a 3a 68 36 76 59 20 20 20 '
          '00 08 00 14 9a ea a7 0c bf d8 cb 56 78 1e f2 b5 b2 d3 f2 49 c1 b5 71 a2 80 28 00 04 e5 7a 3b cf');
      expect(StunClient.fingerprint(request, request.length - 8), 0xe57a3bcf);
    });

    test('parses the RFC 5769 IPv4 address', () {
      final msg = response(hex('00 20 00 08 00 01 a1 47 e1 12 a6 43'));
      final p = StunClient.parseResponse(msg, msg.length, TX);
      expect(p.error, isNull);
      expect(p.mapped, StunEndpoint(InternetAddress('192.0.2.1'), 32853));
    });

    test('parses the RFC 5769 IPv6 address', () {
      final msg = response(hex('00 20 00 14 00 02 a1 47 01 13 a9 fa a5 d3 f1 79 bc 25 f4 b5 be d2 b9 d9'));
      final p = StunClient.parseResponse(msg, msg.length, TX);
      expect(p.error, isNull);
      expect(p.mapped, StunEndpoint(InternetAddress('2001:db8:1234:5678:11:2233:4455:6677'), 32853));
    });

    test('checks the FINGERPRINT', () {
      final msg = response(hex('00 20 00 08 00 01 a1 47 e1 12 a6 43'), true);
      expect(StunClient.parseResponse(msg, msg.length, TX).mapped, isNotNull);
      msg[msg.length - 1] ^= 1;
      final p = StunClient.parseResponse(msg, msg.length, TX);
      expect(p.mapped, isNull);
      expect(p.error, contains('FINGERPRINT'));
    });

    test('rejects what is not our answer', () {
      final good = response(hex('00 20 00 08 00 01 a1 47 e1 12 a6 43'));
      final otherTx = Uint8List.fromList(TX)..[11] ^= 1;
      expect(StunClient.parseResponse(good, good.length, otherTx).error, contains('transaction id'));
      final errorResponse = Uint8List.fromList(good)..[1] = 0x11;
      expect(StunClient.parseResponse(errorResponse, errorResponse.length, TX).error, contains('Binding success'));
      expect(StunClient.parseResponse(good, good.length - 4, TX).error, contains('length'));
      expect(StunClient.parseResponse(good, 12, TX).error, contains('header'));
      final noAddress = response(Uint8List(0));
      expect(StunClient.parseResponse(noAddress, noAddress.length, TX).error, contains('XOR-MAPPED-ADDRESS'));
    });

    test('puts the token first', () {
      final token = Uint8List.fromList(List.generate(48, (i) => i + 1));
      final msg = StunClient.buildRequest(TX, token);
      expect(msg.length, 20 + 4 + 48);
      expect(msg.sublist(0, 8), hex('00 01 00 34 21 12 a4 42'));
      expect(msg.sublist(8, 20), TX);
      expect(msg.sublist(20, 24), hex('bc 01 00 30'));
      expect(msg.sublist(24), token);
    });

    test('pads a token that is not a multiple of 4', () {
      final msg = StunClient.buildRequest(TX, Uint8List.fromList([1, 2, 3, 4, 5]));
      expect(msg.length, 20 + 4 + 8);
      expect(msg.sublist(2, 4), hex('00 0c'), reason: 'the message length counts the padding');
      expect(msg.sublist(20, 24), hex('bc 01 00 05'), reason: 'the attribute length does not');
      expect(msg.sublist(24), hex('01 02 03 04 05 00 00 00'));
    });

    test('without a token is a bare header', () {
      final msg = StunClient.buildRequest(TX, null);
      expect(msg.sublist(0, 8), hex('00 01 00 00 21 12 a4 42'));
      expect(msg.length, 20);
    });
  });

  group('probe', () {
    test('the same public address from both servers is eim', () async {
      final results = await probe([await start(), await start()]);
      expect(results.every((r) => r.mapped != null), isTrue, reason: errors(results));
      expect(StunClient.classifyMapping(results), StunClient.MAPPING_EIM);
    });

    test('different public ports is apdm', () async {
      final symmetric = await start()
        ..mapTo = (from) => StunEndpoint(from.address, from.port == 65535 ? 1 : from.port + 1);
      final results = await probe([await start(), symmetric]);
      expect(results.every((r) => r.mapped != null), isTrue, reason: errors(results));
      expect(StunClient.classifyMapping(results), StunClient.MAPPING_APDM);
    });

    test('one answer is unknown', () async {
      final silent = await start()
        ..silent = true;
      final results = await probe([await start(), silent]);
      expect(results[0].mapped, isNotNull, reason: results[0].error);
      expect(results[1].mapped, isNull);
      expect(results[1].error, contains('no reply'));
      expect(StunClient.classifyMapping(results), StunClient.MAPPING_UNKNOWN);
    });

    test('resends after a lost request', () async {
      final lossy = await start()
        ..dropFirst = 1;
      final results = await probe([lossy]);
      expect(results[0].mapped, isNotNull, reason: results[0].error);
      expect(lossy.requests, greaterThanOrEqualTo(2));
    });

    test('sends the token', () async {
      final token = Uint8List.fromList(List.generate(48, (i) => i * 7));
      final server = await start()
        ..requiredToken = token;
      expect((await probeWithToken(token, [server]))[0].mapped, isNotNull);
      final wrong = Uint8List.fromList(token)..[0] ^= 1;
      expect((await probeWithToken(wrong, [server]))[0].mapped, isNull);
      expect((await probeWithToken(null, [server]))[0].mapped, isNull);
    });

    test('measure reports no address to the server', () async {
      final a = await start(), b = await start();
      final report = await NatProbe.measure([a.endPoint, b.endPoint], null);
      expect(report.mapping, StunClient.MAPPING_EIM, reason: report.detail);
      expect(report.udp, isTrue);
      expect(report.publicAddress, isNotNull);
      expect(report.detail, '2 of 2 STUN addresses answered');
      final natInfo = report.toNatInfo();
      // Never an address: only the version, the mapping, whether UDP works, and the ciphers
      expect(natInfo.keys.toSet(), {'v', 'mapping', 'udp', 'crypto'});
      expect(natInfo['v'], 1);
      expect(natInfo['mapping'], 'eim');
      expect(natInfo['udp'], true);
    });

    test('measure with no server addresses is unknown without UDP', () async {
      final report = await NatProbe.measure([], null);
      expect(report.mapping, StunClient.MAPPING_UNKNOWN);
      expect(report.udp, isFalse);
      expect(report.publicAddress, isNull);
    });

    test('an address it cannot send to is reported without waiting', () async {
      final clock = Stopwatch()..start();
      final report = await NatProbe.measure([StunEndpoint(InternetAddress.loopbackIPv6, 3478)], null);
      expect(report.mapping, StunClient.MAPPING_UNKNOWN);
      expect(report.udp, isFalse);
      expect(report.detail, contains('could not send'));
      expect(clock.elapsedMilliseconds, lessThan(1000));
    });

    test('a failed send is reported, not thrown, and the other server still answers', () async {
      final server = await start();
      // A broadcast without broadcastEnabled: refused by the OS, which closes a Dart socket
      final unsendable = StunEndpoint(InternetAddress('255.255.255.255'), 3478);
      final socket = await DirectUdp.bind();
      try {
        final clock = Stopwatch()..start();
        final results = await StunClient.probe(socket, [unsendable, server.endPoint], null, attempts: 3, firstTimeoutMs: 200);
        expect(results[0].mapped, isNull);
        expect(results[0].error, contains('could not send'));
        expect(results[0].error, isNot(contains('address')));
        expect(results[1].mapped, isNotNull, reason: errors(results));
        expect(clock.elapsedMilliseconds, lessThan(1000), reason: 'not retried until the last attempt');
        expect(socket.isDead, isFalse);
      } finally {
        socket.close();
      }
    });

    test('no route to every address says the network looks IPv6-only', () {
      final a = StunEndpoint(InternetAddress('192.0.2.1'), 3478);
      final b = StunEndpoint(InternetAddress('192.0.2.2'), 3478);
      var report = NatProbe.summarize([
        StunResult(a, null, 'could not send to it: NetworkUnreachable', true),
        StunResult(b, null, 'could not send to it: NetworkUnreachable', true),
      ]);
      expect(report.mapping, StunClient.MAPPING_UNKNOWN);
      expect(report.udp, isFalse);
      expect(report.detail, contains('IPv6-only'));
      report = NatProbe.summarize([
        StunResult(a, null, 'could not send to it: NetworkUnreachable', true),
        StunResult(b, null, 'no reply after 3 attempts'),
      ]);
      expect(report.detail, isNot(contains('IPv6-only')));
    });
  });

  group('network test and report', () {
    // Each test drives a NatProbe as RTTComms does and captures SET_NAT_INFO instead of sending it.
    // With 127.0.0.1 as the only STUN host the mapping is always "unknown"; only the reporting is tested.

    Future<NatProbe> newProbe(List<ServerCall> sent, [String host = '127.0.0.1']) async {
      final probe = NatProbe(null, sent.add);
      probe.setStunSection({'host': host, 'port': (await start()).endPoint.port});
      return probe;
    }

    // Calls update() every 10 ms, as RTTComms does each frame, until done or the time is up
    Future<bool> pump(NatProbe probe, bool Function() done, [int timeoutMs = 3000]) async {
      final clock = Stopwatch()..start();
      while (clock.elapsedMilliseconds < timeoutMs) {
        probe.update();
        if (done()) return true;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return false;
    }

    Map<String, dynamic> natInfo(ServerCall call) => call.getJsonData!['natInfo'] as Map<String, dynamic>;
    void accept(ServerCall call) => call.getCallback!.onSuccessCallback({});

    test('reports once per connection, only after connected', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent);
      probe.enabled = true;
      await pump(probe, () => false, 300);
      expect(sent, isEmpty, reason: 'nothing before RTT connects');
      expect(probe.state, NatReportState.none);

      probe.onRttConnected();
      expect(probe.state, NatReportState.testing);
      expect(await pump(probe, () => sent.length == 1), isTrue, reason: 'the report was not sent');
      expect(sent[0].getService.value, 'rttRegistration');
      expect(sent[0].getOperation.value, 'SET_NAT_INFO');
      expect(natInfo(sent[0])['mapping'], 'unknown');
      expect(natInfo(sent[0])['udp'], true);
      expect(probe.state, NatReportState.sent);

      accept(sent[0]);
      expect(probe.state, NatReportState.accepted);
      await pump(probe, () => false, 300);
      expect(sent.length, 1, reason: 'one report per connection');
    });

    test('not enabled, or no stun section, sends nothing', () async {
      final sent = <ServerCall>[];
      final off = await newProbe(sent);
      off.onRttConnected();
      await pump(off, () => false, 500);
      expect(off.state, NatReportState.none);

      final noStun = await newProbe(sent);
      noStun.setStunSection(null);
      noStun.enabled = true;
      noStun.onRttConnected();
      await pump(noStun, () => false, 500);
      expect(noStun.state, NatReportState.none);
      expect(sent, isEmpty);
    });

    test('a result from an earlier connection is dropped', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent);
      probe.enabled = true;
      probe.onRttConnected();
      probe.onRttDisconnected();
      expect(await pump(probe, () => probe.resultsHandled == 1), isTrue);
      expect(sent, isEmpty);

      probe.onRttConnected();
      probe.onRttDisconnected();
      probe.onRttConnected();
      expect(await pump(probe, () => probe.resultsHandled == 3), isTrue);
      expect(sent.length, 1);
    });

    test('turned off before the result sends nothing', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent);
      probe.enabled = true;
      probe.onRttConnected();
      probe.enabled = false;
      expect(await pump(probe, () => probe.resultsHandled == 1), isTrue);
      expect(sent, isEmpty, reason: 'nothing was reported, so there is nothing to withdraw');
      expect(probe.state, NatReportState.none);
    });

    test('turned off after a report withdraws it, and on again tests again', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent);
      probe.enabled = true;
      probe.onRttConnected();
      expect(await pump(probe, () => sent.length == 1), isTrue);
      accept(sent[0]);

      probe.enabled = false;
      expect(sent.length, 2, reason: 'the withdrawal is sent at once');
      expect(natInfo(sent[1])['mapping'], 'unknown');
      expect(natInfo(sent[1])['udp'], false);
      expect(probe.state, NatReportState.none);
      expect(probe.lastReport, isNull);
      expect(probe.withdrawalState, NatReportState.sent);

      probe.enabled = true;
      expect(probe.state, NatReportState.testing);
      accept(sent[1]);
      expect(probe.withdrawalState, NatReportState.accepted);
      expect(probe.state, NatReportState.testing, reason: "the withdrawal's answer does not settle the new test");
      expect(await pump(probe, () => sent.length == 3), isTrue);
      expect(natInfo(sent[2])['udp'], true);
    });

    test('turned off again before a new report sends no second withdrawal', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent);
      probe.enabled = true;
      probe.onRttConnected();
      expect(await pump(probe, () => sent.length == 1), isTrue);
      accept(sent[0]);
      probe.enabled = false;
      expect(sent.length, 2);
      probe.enabled = true;
      probe.enabled = false;
      expect(await pump(probe, () => probe.resultsHandled == 2), isTrue);
      expect(sent.length, 2);
    });

    test('turned off while disconnected sends nothing', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent);
      probe.enabled = true;
      probe.onRttConnected();
      expect(await pump(probe, () => sent.length == 1), isTrue);
      probe.onRttDisconnected();
      probe.enabled = false;
      expect(sent.length, 1);
    });

    test('a STUN host with only IPv6 addresses reports unknown and says why', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent, '::1');
      probe.enabled = true;
      probe.onRttConnected();
      expect(await pump(probe, () => sent.length == 1), isTrue);
      expect(natInfo(sent[0])['mapping'], 'unknown');
      expect(natInfo(sent[0])['udp'], false);
      expect(probe.lastReport!.detail, contains('IPv6-only'));
    });

    test('an answer for an earlier connection does not change the state', () async {
      final sent = <ServerCall>[];
      final probe = await newProbe(sent);
      probe.enabled = true;
      probe.onRttConnected();
      expect(await pump(probe, () => sent.length == 1), isTrue);
      probe.onRttDisconnected();
      probe.onRttConnected();
      expect(probe.lastReport, isNull);
      accept(sent[0]);
      expect(probe.state, NatReportState.testing);
    });
  });
}
