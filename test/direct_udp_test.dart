// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// DirectUdp after a failed send: Dart closes the socket, where C# keeps it. No server.

import 'dart:io';
import 'dart:typed_data';

import 'package:braincloud/src/internal/direct/direct_udp.dart';
import 'package:braincloud/src/internal/direct/stun_client.dart';
import 'package:test/test.dart';

final LOOPBACK = InternetAddress.loopbackIPv4;

// A broadcast from a socket without broadcastEnabled: refused by the OS everywhere
final UNSENDABLE = StunEndpoint(InternetAddress('255.255.255.255'), 9);

Future<void> sleep(int ms) => Future<void>.delayed(Duration(milliseconds: ms));

Future<void> settle(DirectUdp udp) async {
  await sleep(5);
  for (var i = 0; i < 200 && udp.isRebinding; ++i) {
    await sleep(5);
  }
}

void main() {
  test('a failed send reopens the socket on the same port, which still sends and receives', () async {
    final udp = await DirectUdp.bind();
    final peer = await RawDatagramSocket.bind(LOOPBACK, 0);
    addTearDown(() {
      udp.close();
      peer.close();
    });
    final port = udp.port;

    expect(udp.send(Uint8List(4), UNSENDABLE), isFalse);
    await settle(udp);
    expect(udp.rebinds, 1);
    expect(udp.isDead || udp.isClosed, isFalse);
    expect(udp.port, port, reason: 'the same port keeps the NAT mapping');
    expect(udp.sendFailedTo(UNSENDABLE), isTrue);
    expect(udp.lastError, isNotNull);
    expect(udp.lastError, isNot(contains('address')));
    expect(udp.lastError, isNot(contains('$port')));

    expect(udp.send(Uint8List.fromList([1, 2, 3]), StunEndpoint(LOOPBACK, peer.port)), isTrue);
    peer.send([4, 5], LOOPBACK, port);
    await sleep(50);
    expect(peer.receive()?.data, [1, 2, 3]);
    expect(udp.receive()?.data, [4, 5]);
    expect(udp.sendFailedTo(StunEndpoint(LOOPBACK, peer.port)), isFalse);
  });

  test('a STUN tap carries on across a rebind', () async {
    final udp = await DirectUdp.bind();
    final peer = await RawDatagramSocket.bind(LOOPBACK, 0);
    addTearDown(() {
      udp.close();
      peer.close();
    });
    final tapped = <int>[];
    udp.tap().listen((d) => tapped.add(d.data.length));
    udp.send(Uint8List(4), UNSENDABLE);
    await settle(udp);
    peer.send([1, 2, 3], LOOPBACK, udp.port);
    await sleep(50);
    expect(tapped, [3]);
  });

  test('sending every frame to a failing address backs off instead of killing the socket', () async {
    final udp = await DirectUdp.bind();
    final peer = await RawDatagramSocket.bind(LOOPBACK, 0);
    addTearDown(() {
      udp.close();
      peer.close();
    });
    // As a Wi-Fi drop mid-match: 16 ms frames for 1.5 s
    for (var i = 0; i < 94; ++i) {
      udp.send(Uint8List(4), UNSENDABLE);
      await sleep(16);
    }
    await settle(udp);
    expect(udp.isDead || udp.isClosed, isFalse);
    expect(udp.rebinds, lessThanOrEqualTo(8), reason: 'backed off 50 ms doubling to 1 s');
    expect(udp.isBackingOff(UNSENDABLE), isTrue);
    expect(udp.send(Uint8List.fromList([7]), StunEndpoint(LOOPBACK, peer.port)), isTrue,
        reason: 'other addresses are not held back');
    await sleep(50);
    expect(peer.receive()?.data, [7]);
  });

  test('when its port is taken, it reopens on a new one', () async {
    final udp = await DirectUdp.bind();
    final peer = await RawDatagramSocket.bind(LOOPBACK, 0);
    addTearDown(() {
      udp.close();
      peer.close();
    });
    final port = udp.port;
    udp.bindForTests = (h, p) =>
        p != 0 ? Future.error(const SocketException('in use', osError: OSError('in use', 48))) : RawDatagramSocket.bind(h, p);
    udp.send(Uint8List(4), UNSENDABLE);
    await settle(udp);
    expect(udp.isDead, isFalse);
    expect(udp.rebinds, 1);
    expect(udp.port, isNot(port));
    expect(udp.send(Uint8List.fromList([1]), StunEndpoint(LOOPBACK, peer.port)), isTrue);
    await sleep(50);
    expect(peer.receive()?.port, udp.port);
  });

  test('a socket that cannot be reopened at all is given up as dead', () async {
    final udp = await DirectUdp.bind();
    addTearDown(udp.close);
    udp.rebindGiveUpMsForTests = 200;
    udp.bindForTests = (h, p) => Future.error(const SocketException('no', osError: OSError('down', 50)));
    udp.send(Uint8List(4), UNSENDABLE);
    for (var i = 0; i < 100 && !udp.isDead; ++i) {
      await sleep(10);
    }
    expect(udp.isDead, isTrue);
    expect(udp.isClosed, isTrue);
    expect(udp.lastError, contains('could not reopen it: down (50)'));
    expect(udp.send(Uint8List(4), StunEndpoint(LOOPBACK, 9)), isFalse);
  });

  test('close is not rebound and is not dead', () async {
    final udp = await DirectUdp.bind();
    udp.close();
    await sleep(20);
    expect(udp.isClosed, isTrue);
    expect(udp.isDead, isFalse);
    expect(udp.rebinds, 0);
  });

  test("an error's description has no address, unlike Dart's text", () {
    final e = SocketException('Send failed',
        osError: const OSError('No route to host', 65), address: InternetAddress('192.168.7.9'), port: 50123);
    expect(e.toString(), contains('192.168.7.9'));
    expect(DirectUdp.describeError(e), 'No route to host (65)');
    expect(DirectUdp.errorCode(e), 65);
    expect(DirectUdp.describeError(StateError('192.168.7.9')), 'StateError');
  });
}
