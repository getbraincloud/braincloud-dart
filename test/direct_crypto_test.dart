// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// Port of the C# TestDirectCrypto: RFC 8439 / RFC 5869 vectors and the fixed direct-connect
// datagrams every client library must reproduce. No server needed.

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:braincloud/src/internal/direct/chacha20_poly1305.dart';
import 'package:braincloud/src/internal/direct/direct_packet.dart';
import 'package:braincloud/src/internal/relay_comms.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:test/test.dart';

Uint8List H(String hex) =>
    Uint8List.fromList(List.generate(hex.length ~/ 2, (i) => int.parse(hex.substring(2 * i, 2 * i + 2), radix: 16)));

String hexOf(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List seq(int from, int count) => Uint8List.fromList(List.generate(count, (i) => (from + i) & 0xff));

Uint8List randomBytes(math.Random r, int n) => Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));

Uint8List flip(Uint8List b, int i, [int mask = 0x01]) => Uint8List.fromList(b)..[i] ^= mask;

final PAIR_KEY = seq(0, 16);
final EPOCH = seq(0x10, 8);
const KEY_0_TO_1 = '2204a6dd79af04b43d319cab844520fd9406438526448b81e075b7198e9e45c1';
const KEY_1_TO_0 = '4ffdc8cbd25c2fd112b06daae019d3871bab182bbd2d35562ed4304483feb29f';
const KEY_3_TO_7 = '2ccba3754420ea1da0c41b9b6bf6525dc83c3852878cfc6f0f8e9ff8ff791773';
const KEY_0_TO_1_OTHER_EPOCH = 'c13baac947ab539a2a24c90ab1522c86f9112d6e40e35310d193df201d7fff75';
// A PUNCH (type 16) with punch id 1, from net id 0 to net id 1, in EPOCH, sequence 5
const PUNCH_DATAGRAM = 'b100011011121314151617000000000000000519918d80a24f673f459f5f353173c9685a6e6e2e40';
final PUNCH = Uint8List.fromList([16, 0, 0, 0, 1]);
const KEY_HMAC_0_TO_1 = '0c3cf0a6686f46f4848d36128969a1bc1ca024809751e8ba972b2d4f42552732';
const PUNCH_DATAGRAM_HMAC = 'b100011011121314151617000000000000000510000000018b81b3f2d111c7a9e48463375ac28c13';
final PREFIX = Uint8List.fromList([0xA1, 0xB2, 0xC3, 0xD4]);

const LADIES = '4c616469657320616e642047656e746c656d656e206f662074686520636c617373206f66202739393a204966204920636f756c64206f6666657220796f75206f6e6c79206f6e652074697020666f7220746865206675747572652c2073756e73637265656e20776f756c642062652069742e';

const POLY1305_VECTORS = [
  ['0000000000000000000000000000000000000000000000000000000000000000', '00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000', '00000000000000000000000000000000'],
  ['0000000000000000000000000000000036e5f6b5c5e06070f0efca96227a863e', '416e79207375626d697373696f6e20746f20746865204945544620696e74656e6465642062792074686520436f6e7472696275746f7220666f72207075626c69636174696f6e20617320616c6c206f722070617274206f6620616e204945544620496e7465726e65742d4472616674206f722052464320616e6420616e792073746174656d656e74206d6164652077697468696e2074686520636f6e74657874206f6620616e204945544620616374697669747920697320636f6e7369646572656420616e20224945544620436f6e747269627574696f6e222e20537563682073746174656d656e747320696e636c756465206f72616c2073746174656d656e747320696e20494554462073657373696f6e732c2061732077656c6c206173207772697474656e20616e6420656c656374726f6e696320636f6d6d756e69636174696f6e73206d61646520617420616e792074696d65206f7220706c6163652c207768696368206172652061646472657373656420746f', '36e5f6b5c5e06070f0efca96227a863e'],
  ['36e5f6b5c5e06070f0efca96227a863e00000000000000000000000000000000', '416e79207375626d697373696f6e20746f20746865204945544620696e74656e6465642062792074686520436f6e7472696275746f7220666f72207075626c69636174696f6e20617320616c6c206f722070617274206f6620616e204945544620496e7465726e65742d4472616674206f722052464320616e6420616e792073746174656d656e74206d6164652077697468696e2074686520636f6e74657874206f6620616e204945544620616374697669747920697320636f6e7369646572656420616e20224945544620436f6e747269627574696f6e222e20537563682073746174656d656e747320696e636c756465206f72616c2073746174656d656e747320696e20494554462073657373696f6e732c2061732077656c6c206173207772697474656e20616e6420656c656374726f6e696320636f6d6d756e69636174696f6e73206d61646520617420616e792074696d65206f7220706c6163652c207768696368206172652061646472657373656420746f', 'f3477e7cd95417af89a6b8794c310cf0'],
  ['1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0', '2754776173206272696c6c69672c20616e642074686520736c6974687920746f7665730a446964206779726520616e642067696d626c6520696e2074686520776162653a0a416c6c206d696d737920776572652074686520626f726f676f7665732c0a416e6420746865206d6f6d65207261746873206f757467726162652e', '4541669a7eaaee61e708dc7cbcc5eb62'],
  ['0200000000000000000000000000000000000000000000000000000000000000', 'ffffffffffffffffffffffffffffffff', '03000000000000000000000000000000'],
  ['02000000000000000000000000000000ffffffffffffffffffffffffffffffff', '02000000000000000000000000000000', '03000000000000000000000000000000'],
  ['0100000000000000000000000000000000000000000000000000000000000000', 'fffffffffffffffffffffffffffffffff0ffffffffffffffffffffffffffffff11000000000000000000000000000000', '05000000000000000000000000000000'],
  ['0100000000000000000000000000000000000000000000000000000000000000', 'fffffffffffffffffffffffffffffffffbfefefefefefefefefefefefefefefe01010101010101010101010101010101', '00000000000000000000000000000000'],
  ['0200000000000000000000000000000000000000000000000000000000000000', 'fdffffffffffffffffffffffffffffff', 'faffffffffffffffffffffffffffffff'],
  ['0100000000000000040000000000000000000000000000000000000000000000', 'e33594d7505e43b900000000000000003394d7505e4379cd01000000000000000000000000000000000000000000000001000000000000000000000000000000', '14000000000000005500000000000000'],
  ['0100000000000000040000000000000000000000000000000000000000000000', 'e33594d7505e43b900000000000000003394d7505e4379cd010000000000000000000000000000000000000000000000', '13000000000000000000000000000000'],
];

Uint8List epochOf(Uint8List datagram) => Uint8List.fromList(datagram.sublist(3, 3 + DirectPacket.EPOCH_LENGTH));

Uint8List pairKeyFor(int a, int b) => Uint8List.fromList(PAIR_KEY)..[15] ^= 16 * math.min<int>(a, b) + math.max<int>(a, b) - 1;

DirectSession session(String cipher, int me, List<int> peers) =>
    DirectSession(cipher, me, {for (final p in peers) p: pairKeyFor(me, p)});

DirectSender freshSender(String cipher, Uint8List key, int sender, int receiver) =>
    DirectSession(cipher, sender, {receiver: key}).senderFor(receiver);

Uint8List fullSizePacket() {
  final packet = Uint8List(9 + 1024)..setAll(0, [2, 0xd1, 0x23, 0x40, 0, 0, 0, 0, 0]);
  for (var i = 0; i < 1024; ++i) {
    packet[9 + i] = i & 0xff;
  }
  return packet;
}

/// The cipher-independent tests, run once per cipher.
void cipherIndependentTests(String CIPHER) {
  Uint8List keyFor(int s, int r) => DirectPacket.deriveKey(PAIR_KEY, CIPHER, s, r, EPOCH);
  Uint8List sealedPunch() => DirectPacket.seal(CIPHER, keyFor(0, 1), 0, 1, EPOCH, 5, PUNCH, 0, PUNCH.length);
  Uint8List sealIn(int count, List<DirectSender> out) {
    final s = DirectSender(PAIR_KEY, CIPHER, 0, 1, DirectPacket.makeEpoch(PREFIX, count));
    out.add(s);
    return s.seal(PUNCH, 0, PUNCH.length);
  }

  test('DeriveKey refuses an unknown cipher or bad input', () {
    expect(() => DirectPacket.deriveKey(PAIR_KEY, 'aes-128-gcm', 0, 1, EPOCH), throwsArgumentError);
    expect(() => DirectPacket.deriveKey(seq(0, 4), CIPHER, 0, 1, EPOCH), throwsArgumentError);
    expect(() => DirectPacket.deriveKey(seq(0, 17), CIPHER, 0, 1, EPOCH), throwsArgumentError);
    expect(() => DirectPacket.deriveKey(PAIR_KEY, CIPHER, 0, 1, seq(0, 7)), throwsArgumentError);
    expect(() => DirectPacket.deriveKey(PAIR_KEY, CIPHER, 0, 256, EPOCH), throwsRangeError);
  });

  test('a null cipher name is refused cleanly everywhere', () {
    expect(() => DirectPacket.deriveKey(PAIR_KEY, null, 0, 1, EPOCH), throwsArgumentError);
    expect(() => DirectSession(null, 0, {1: PAIR_KEY}), throwsArgumentError);
    expect(() => DirectPacket.seal(null, H(KEY_0_TO_1), 0, 1, EPOCH, 0, PUNCH, 0, PUNCH.length), throwsArgumentError);
    final d = sealedPunch();
    expect(() => DirectPacket.open(null, H(KEY_0_TO_1), 0, 1, d, d.length), throwsArgumentError);
  });

  test('Open reads the header and the packet from a bigger receive buffer', () {
    final d = sealedPunch();
    expect(d.length, PUNCH.length + DirectPacket.OVERHEAD);
    expect(DirectPacket.OVERHEAD, 35);
    final buffer = randomBytes(math.Random(15734), 1500)..setAll(0, d);
    final h = DirectPacket.tryReadHeader(buffer, d.length)!;
    expect(h.sender, 0);
    expect(h.receiver, 1);
    expect(h.epoch, EPOCH);
    expect(h.sequence, 5);
    expect(DirectPacket.open(CIPHER, keyFor(0, 1), 0, 1, buffer, d.length), PUNCH);
  });

  test('Open refuses other ids, the other direction\'s key and any change', () {
    final d = sealedPunch();
    expect(DirectPacket.open(CIPHER, keyFor(0, 1), 0, 1, d, d.length), PUNCH);
    expect(DirectPacket.open(CIPHER, keyFor(0, 1), 0, 2, d, d.length), isNull, reason: 'addressed to someone else');
    expect(DirectPacket.open(CIPHER, keyFor(0, 1), 3, 1, d, d.length), isNull, reason: 'from someone else');
    expect(DirectPacket.open(CIPHER, keyFor(1, 0), 0, 1, d, d.length), isNull);
    for (var i = 1; i < d.length; ++i) {
      final c = flip(d, i);
      expect(DirectPacket.open(CIPHER, keyFor(0, 1), 0, 1, c, c.length), isNull, reason: 'byte $i');
    }
  });

  test('TryReadHeader refuses other datagrams and bad lengths', () {
    final d = sealedPunch();
    expect(DirectPacket.tryReadHeader(d, d.length), isNotNull);
    final stun = Uint8List.fromList(d)..[0] = 0x01;
    expect(DirectPacket.tryReadHeader(stun, stun.length), isNull, reason: 'another format');
    expect(DirectPacket.tryReadHeader(d, DirectPacket.OVERHEAD - 1), isNull, reason: 'too short');
    expect(DirectPacket.tryReadHeader(d, d.length + 1), isNull, reason: 'longer than the buffer');
    expect(DirectPacket.tryReadHeader(null, 0), isNull);
    expect(DirectPacket.open(CIPHER, keyFor(0, 1), 0, 1, d, d.length + 1), isNull);
    expect(DirectPacket.open(CIPHER, keyFor(0, 1), 0, 1, stun, stun.length), isNull);
    expect(DirectPacket.open(CIPHER, keyFor(0, 1), 0, 1, d, DirectPacket.OVERHEAD - 1), isNull);
  });

  test('Seal: sequence is big-endian in the header', () {
    final d = DirectPacket.seal(CIPHER, keyFor(0, 1), 0, 1, EPOCH, 0x0102030405060708, Uint8List(0), 0, 0);
    expect(hexOf(d.sublist(0, DirectPacket.HEADER_LENGTH)), 'b10001' '1011121314151617' '0102030405060708');
  });

  test('Sender counts up from zero, and the receiver takes each once', () {
    final sender = DirectSender(PAIR_KEY, CIPHER, 0, 1, EPOCH);
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final first = sender.seal(PUNCH, 0, PUNCH.length);
    expect(hexOf(first), isNot(PUNCH_DATAGRAM));
    final second = sender.seal(PUNCH, 0, PUNCH.length);
    expect(sender.nextSequence, 2);
    expect(receiver.open(second, second.length), PUNCH, reason: 'out of order is fine');
    expect(receiver.open(first, first.length), PUNCH);
    expect(receiver.open(first, first.length), isNull);
    expect(receiver.open(second, second.length), isNull);
  });

  test('Session: each new sender has its own epoch', () {
    final s = session(CIPHER, 0, [1, 2]);
    final a = s.senderFor(1);
    expect(identical(s.senderFor(1), a), isTrue);
    final fromB = s.restartSender(1).seal(PUNCH, 0, PUNCH.length);
    final fromOther = s.senderFor(2).seal(PUNCH, 0, PUNCH.length);
    final fromC = s.restartSender(1).seal(PUNCH, 0, PUNCH.length);
    expect(DirectPacket.samePrefix(epochOf(fromB), epochOf(fromC)), isTrue);
    expect(DirectPacket.epochCount(epochOf(fromC)), greaterThan(DirectPacket.epochCount(epochOf(fromB))));
    expect(DirectPacket.epochCount(epochOf(fromOther)), isNot(DirectPacket.epochCount(epochOf(fromB))));
    expect(hexOf(fromB.sublist(DirectPacket.HEADER_LENGTH)), isNot(hexOf(fromC.sublist(DirectPacket.HEADER_LENGTH))));
  });

  test('Session: a restarted sender refuses to seal', () {
    final s = session(CIPHER, 0, [1]);
    final old = s.senderFor(1)..seal(PUNCH, 0, PUNCH.length);
    final replacement = s.restartSender(1);
    expect(() => old.seal(PUNCH, 0, PUNCH.length), throwsStateError);
    expect(identical(s.senderFor(1), replacement), isTrue);
    expect(() => replacement.seal(PUNCH, 0, PUNCH.length), returnsNormally);
  });

  test('Session has one receiver per peer', () {
    final s = session(CIPHER, 1, [0, 2]);
    expect(identical(s.receiverFor(0), s.receiverFor(0)), isTrue);
    expect(identical(s.receiverFor(2), s.receiverFor(0)), isFalse);
    final peer = session(CIPHER, 0, [1]);
    final first = peer.senderFor(1).seal(PUNCH, 0, PUNCH.length);
    expect(s.receiverFor(0).open(first, first.length), PUNCH);
    expect(s.receiverFor(0).open(first, first.length), isNull);
    final restarted = peer.restartSender(1).seal(PUNCH, 0, PUNCH.length);
    expect(s.receiverFor(0).open(restarted, restarted.length), PUNCH);
    expect(s.receiverFor(0).open(first, first.length), isNull);
  });

  test('Session: no member can pass itself off as another', () {
    final ab = seq(0x40, 16), ac = seq(0x50, 16), bc = seq(0x60, 16);
    final a = DirectSession(CIPHER, 0, {1: ab, 2: ac});
    final b = DirectSession(CIPHER, 1, {0: ab, 2: bc});
    final c = DirectSession(CIPHER, 2, {0: ac, 1: bc});
    final aToB = a.senderFor(1).seal(PUNCH, 0, PUNCH.length);
    expect(b.receiverFor(0).open(aToB, aToB.length), PUNCH);
    final cToB = c.senderFor(1).seal(PUNCH, 0, PUNCH.length);
    expect(b.receiverFor(2).open(cToB, cToB.length), PUNCH);

    final forgedEpoch = DirectPacket.makeEpoch(
        Uint8List.fromList(epochOf(aToB).sublist(0, 4)), DirectPacket.epochCount(epochOf(aToB)) + 1000);
    for (final key in [ac, bc]) {
      final forged = DirectSender(key, CIPHER, 0, 1, forgedEpoch).seal(PUNCH, 0, PUNCH.length);
      expect(b.receiverFor(0).open(forged, forged.length), isNull);
      expect(DirectReceiver(key, CIPHER, 0, 1).open(aToB, aToB.length), isNull);
    }
    final next = a.senderFor(1).seal(PUNCH, 0, PUNCH.length);
    expect(b.receiverFor(0).open(next, next.length), PUNCH);
    final withTheirKey = DirectSender(ab, CIPHER, 0, 1, forgedEpoch).seal(PUNCH, 0, PUNCH.length);
    expect(b.receiverFor(0).open(withTheirKey, withTheirKey.length), PUNCH);
  });

  test('Session: prefix is random per attempt', () {
    final a = epochOf(freshSender(CIPHER, PAIR_KEY, 0, 1).seal(PUNCH, 0, PUNCH.length));
    final b = epochOf(freshSender(CIPHER, PAIR_KEY, 0, 1).seal(PUNCH, 0, PUNCH.length));
    expect(DirectPacket.samePrefix(a, b), isFalse);
    expect(DirectPacket.epochCount(a), 1);
    expect(DirectPacket.makeEpoch(PREFIX, 0x01020304), [0xA1, 0xB2, 0xC3, 0xD4, 1, 2, 3, 4]);
  });

  test('Session refuses what is not an attempt', () {
    expect(() => DirectSession(CIPHER, 0, {1: Uint8List(15)}), throwsArgumentError);
    expect(() => DirectSession('aes-256-gcm', 0, {1: PAIR_KEY}), throwsArgumentError);
    expect(() => DirectSession(CIPHER, 256, {1: PAIR_KEY}), throwsRangeError);
    expect(() => DirectSession(CIPHER, 0, {256: PAIR_KEY}), throwsRangeError);
    expect(() => DirectSession(CIPHER, 0, {}), throwsArgumentError);
    expect(() => DirectSession(CIPHER, 0, null), throwsArgumentError);
    expect(() => DirectSession(CIPHER, 0, {0: PAIR_KEY}), throwsArgumentError);
    expect(() => DirectSession(CIPHER, 0, {1: PAIR_KEY, 2: Uint8List.fromList(PAIR_KEY)}), throwsArgumentError);
    final s = session(CIPHER, 0, [1, 3]);
    expect(s.isPeer(1) && s.isPeer(3), isTrue);
    expect(s.isPeer(2) || s.isPeer(0), isFalse);
    expect(() => s.receiverFor(2), throwsArgumentError);
    expect(() => s.senderFor(2), throwsArgumentError);
    expect(() => s.restartSender(2), throwsArgumentError);
    expect(() => s.receiverFor(0), throwsArgumentError);
    expect(DirectPacket.isSupported(DirectPacket.CIPHER_HMAC_SHA256), isTrue);
    expect(DirectPacket.isSupported('aes-256-gcm'), isFalse);
    expect(DirectPacket.isSupported(null), isFalse);
  });

  test('Receiver follows a new epoch and never goes back', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final before = DirectSender(PAIR_KEY, CIPHER, 0, 1, DirectPacket.makeEpoch(PREFIX, 1));
    final old1 = before.seal(PUNCH, 0, PUNCH.length), old2 = before.seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(old1, old1.length), PUNCH);
    final new1 = DirectSender(PAIR_KEY, CIPHER, 0, 1, DirectPacket.makeEpoch(PREFIX, 2)).seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(new1, new1.length), PUNCH);
    expect(receiver.open(old1, old1.length), isNull);
    expect(receiver.open(old2, old2.length), isNull);
    expect(receiver.open(new1, new1.length), isNull);
  });

  test('Receiver never goes back, even to an epoch it never saw', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final s = <DirectSender>[];
    final e1 = sealIn(1, s), e2a = sealIn(2, s), e3a = sealIn(3, s);
    final e2b = s[1].seal(PUNCH, 0, PUNCH.length), e3b = s[2].seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(e1, e1.length), PUNCH);
    expect(receiver.open(e3a, e3a.length), PUNCH);
    expect(receiver.open(e2a, e2a.length), isNull);
    expect(receiver.open(e2b, e2b.length), isNull);
    expect(receiver.open(e3b, e3b.length), PUNCH);
  });

  test('Receiver keeps the prefix it first accepted', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final s = <DirectSender>[];
    final first = sealIn(5, s);
    expect(receiver.open(first, first.length), PUNCH);
    final other = DirectSender(PAIR_KEY, CIPHER, 0, 1, DirectPacket.makeEpoch(Uint8List.fromList([1, 2, 3, 4]), 99))
        .seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(other, other.length), isNull);
    final next = s[0].seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(next, next.length), PUNCH);
  });

  test('Receiver: a forged datagram does not take the sequence of the genuine one', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final s = <DirectSender>[];
    final first = sealIn(1, s);
    expect(receiver.open(first, first.length), PUNCH);
    final genuine = s[0].seal(PUNCH, 0, PUNCH.length);
    final forged = flip(genuine, DirectPacket.HEADER_LENGTH);
    expect(receiver.open(forged, forged.length), isNull);
    expect(receiver.open(genuine, genuine.length), PUNCH);
  });

  test('Receiver refuses a forged higher count', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final s = <DirectSender>[];
    final first = sealIn(1, s);
    expect(receiver.open(first, first.length), PUNCH);
    final genuine = s[0].seal(PUNCH, 0, PUNCH.length);
    final forged = Uint8List.fromList(genuine)..[3 + DirectPacket.EPOCH_LENGTH - 1] = 2;
    expect(receiver.open(forged, forged.length), isNull);
    expect(receiver.open(genuine, genuine.length), PUNCH);
    final restart = sealIn(2, s);
    expect(receiver.open(restart, restart.length), PUNCH);
  });

  test('Receiver: a new epoch starts a fresh window', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final s = <DirectSender>[];
    final a0 = sealIn(1, s), a1 = s[0].seal(PUNCH, 0, PUNCH.length), a2 = s[0].seal(PUNCH, 0, PUNCH.length);
    for (final d in [a0, a1, a2]) {
      expect(receiver.open(d, d.length), PUNCH);
    }
    final b0 = sealIn(2, s), b1 = s[1].seal(PUNCH, 0, PUNCH.length), b2 = s[1].seal(PUNCH, 0, PUNCH.length);
    for (final d in [b1, b0, b2]) {
      expect(receiver.open(d, d.length), PUNCH);
    }
    for (final d in [b0, b1, b2]) {
      expect(receiver.open(d, d.length), isNull);
    }
  });

  test('Receiver takes each datagram once, however often it arrives', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final sender = DirectSender(PAIR_KEY, CIPHER, 0, 1, EPOCH);
    final datagrams = List.generate(64, (_) => sender.seal(PUNCH, 0, PUNCH.length));
    var accepted = 0;
    for (var i = 0; i < 64 * 8; ++i) {
      final d = datagrams[(i * 37) % 64];
      if (receiver.open(d, d.length) != null) ++accepted;
    }
    expect(accepted, 64);
  });

  test('the longest datagram is the maximum', () {
    final most = DirectPacket.MAX_DATAGRAM_LENGTH - DirectPacket.OVERHEAD;
    final key = keyFor(0, 1);
    final longest = DirectPacket.seal(CIPHER, key, 0, 1, EPOCH, 0, Uint8List(most), 0, most);
    expect(longest.length, DirectPacket.MAX_DATAGRAM_LENGTH);
    expect(DirectPacket.open(CIPHER, key, 0, 1, longest, longest.length), Uint8List(most));
    expect(() => DirectPacket.seal(CIPHER, key, 0, 1, EPOCH, 0, Uint8List(most + 1), 0, most + 1), throwsArgumentError);
    final tooLong = Uint8List(DirectPacket.MAX_DATAGRAM_LENGTH + 1)..setAll(0, longest);
    expect(DirectPacket.tryReadHeader(tooLong, tooLong.length), isNull);
    expect(DirectPacket.tryReadHeader(tooLong, longest.length), isNotNull);
  });

  test('Sender never repeats a sequence', () {
    final sender = freshSender(CIPHER, PAIR_KEY, 0, 1);
    final seen = <int>{};
    for (var i = 0; i < 2000; ++i) {
      final d = sender.seal(PUNCH, 0, PUNCH.length);
      expect(seen.add(DirectPacket.tryReadHeader(d, d.length)!.sequence), isTrue);
    }
  });

  test('Receiver refuses other peers and forgeries', () {
    final receiver = DirectReceiver(PAIR_KEY, CIPHER, 0, 1);
    final toSomeoneElse = freshSender(CIPHER, PAIR_KEY, 0, 2).seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(toSomeoneElse, toSomeoneElse.length), isNull);
    final ownPacket = freshSender(CIPHER, PAIR_KEY, 1, 0).seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(ownPacket, ownPacket.length), isNull);
    final otherKey = freshSender(CIPHER, seq(1, 16), 0, 1).seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(otherKey, otherKey.length), isNull);
    final real = DirectSender(PAIR_KEY, CIPHER, 0, 1, EPOCH);
    final r1 = real.seal(PUNCH, 0, PUNCH.length), r2 = real.seal(PUNCH, 0, PUNCH.length);
    expect(receiver.open(r1, r1.length), PUNCH);
    final forged = flip(r2, 3, 0xFF);
    expect(receiver.open(forged, forged.length), isNull);
    expect(receiver.open(r2, r2.length), PUNCH);
  });
}

void fullSizeTest(String cipher, String sha, String tag) {
  test('a full-size $cipher datagram matches the fixed values', () {
    final packet = fullSizePacket();
    expect(packet.length - 9, RelayComms.MAX_PACKET_SIZE);
    final key = DirectPacket.deriveKey(PAIR_KEY, cipher, 0, 1, EPOCH);
    final d = DirectPacket.seal(cipher, key, 0, 1, EPOCH, 0x0102030405060708, packet, 0, packet.length);
    expect(d.length, 1068);
    expect(hexOf(crypto.sha256.convert(d).bytes), sha);
    expect(hexOf(d.sublist(d.length - DirectPacket.TAG_LENGTH)), tag);
    expect(DirectPacket.open(cipher, key, 0, 1, d, d.length), packet);
  });
}

void main() {
  final original = DirectCipher.chaCha20Poly1305Implementation;
  tearDown(() => DirectCipher.chaCha20Poly1305Implementation = original);

  test('without the define, the build has no encryption by default', () {
    expect(original == null, !kDirectConnectEncryption);
  });

  group('ChaCha20 and Poly1305 (RFC 8439)', () {
    test('ChaCha20 block function 2.3.2', () {
      final block = Uint8List(64);
      ChaCha20.block(seq(0, 32), H('000000090000004a00000000'), 1, block);
      expect(hexOf(block),
          '10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4ed2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e');
    });

    test('ChaCha20 encryption 2.4.2', () {
      final p = H(LADIES);
      final out = Uint8List(p.length);
      ChaCha20.xor(seq(0, 32), H('000000000000004a00000000'), 1, p, 0, out, 0, p.length);
      expect(hexOf(out),
          '6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0bf91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d807ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab77937365af90bbf74a35be6b40b8eedf2785e42874d');
    });

    test('Poly1305 2.5.2', () {
      final mac = Poly1305(H('85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b'), 0);
      final m = Uint8List.fromList(ascii.encode('Cryptographic Forum Research Group'));
      mac.update(m, 0, m.length);
      expect(hexOf(mac.finish()), 'a8061dc1305136c6c22b8baf0c0127a9');
    });

    for (var n = 0; n < POLY1305_VECTORS.length; ++n) {
      test('Poly1305 appendix A.3 vector #${n + 1}', () {
        final v = POLY1305_VECTORS[n];
        final text = H(v[1]);
        final whole = Poly1305(H(v[0]), 0)..update(text, 0, text.length);
        expect(hexOf(whole.finish()), v[2]);
        final pieces = Poly1305(H(v[0]), 0);
        for (var i = 0, step = 1; i < text.length; i += step, step = step % 23 + 7) {
          pieces.update(text, i, math.min(step, text.length - i));
        }
        expect(hexOf(pieces.finish()), v[2], reason: 'in pieces');
      });
    }

    test('AEAD seal 2.8.2', () {
      final p = H(LADIES);
      final s = ChaCha20Poly1305.seal(H('808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f'),
          H('070000004041424344454647'), H('50515253c0c1c2c3c4c5c6c7'), p, 0, p.length);
      expect(hexOf(s),
          'd31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116'
          '1ae10b594f09e26a7e902ecbd0600691');
    });

    test('AEAD open appendix A.5', () {
      final received = H(
          '64a0861575861af460f062c79be643bd5e805cfd345cf389f108670ac76c8cb24c6cfc18755d43eea09ee94e382d26b0bdb7b73c321b0100d4f03b7f355894cf332f830e710b97ce98c8a84abd0b948114ad176e008d33bd60f982b1ff37c8559797a06ef4f0ef61c186324e2b3506383606907b6a7c02b0f9f6157b53c867e4b9166c767b804d46a59b5216cde7a4e99040c5a40433225ee282a1b0a06c523eaf4534d7f83fa1155b0047718cbc546a0d072b04b3564eea1b422273f548271a0bb2316053fa76991955ebd63159434ecebb4e466dae5a1073a6727627097a1049e617d91d361094fa68f0ff77987130305beaba2eda04df997b714d6c6f2c29a6ad5cb4022b02709b'
          'eead9d67890cbb22392336fea1851f38');
      final p = ChaCha20Poly1305.open(H('1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0'),
          H('000000000102030405060708'), H('f33388860000000000004e91'), received, 0, received.length);
      expect(p, isNotNull);
      expect(ascii.decode(p!.sublist(0, 35)), 'Internet-Drafts are draft documents');
    });

    test('AEAD: any changed byte is refused', () {
      final key = seq(1, 32), nonce = seq(100, 12), aad = seq(200, 7), p = seq(50, 40);
      final s = ChaCha20Poly1305.seal(key, nonce, aad, p, 0, p.length);
      for (var i = 0; i < s.length; ++i) {
        final c = flip(s, i);
        expect(ChaCha20Poly1305.open(key, nonce, aad, c, 0, c.length), isNull, reason: 'byte $i');
      }
      expect(ChaCha20Poly1305.open(key, nonce, flip(aad, 0, 0x80), s, 0, s.length), isNull);
      expect(ChaCha20Poly1305.open(key, seq(101, 12), aad, s, 0, s.length), isNull);
      expect(ChaCha20Poly1305.open(key, nonce, aad, s, 0, 15), isNull);
    });

    test('AEAD round trip, every length up to a few blocks', () {
      final r = math.Random(7);
      for (var length = 0; length <= 200; ++length) {
        final key = randomBytes(r, 32), nonce = randomBytes(r, 12), aad = randomBytes(r, length % 19);
        final p = randomBytes(r, length);
        final s = ChaCha20Poly1305.seal(key, nonce, aad, p, 0, length);
        expect(s.length, length + 16);
        expect(ChaCha20Poly1305.open(key, nonce, aad, s, 0, s.length), p, reason: 'length $length');
      }
    });

    test('Poly1305 finishing twice is refused', () {
      final mac = Poly1305(seq(0, 32), 0)..finish();
      expect(() => mac.finish(), throwsStateError);
      expect(() => mac.update(Uint8List(1), 0, 1), throwsStateError);
    });

    test('ChaCha20 refuses to wrap the block counter', () {
      final data = Uint8List(128);
      expect(() => ChaCha20.xor(seq(0, 32), Uint8List(12), 0xFFFFFFFF, data, 0, data, 0, 128), throwsArgumentError);
      expect(() => ChaCha20.xor(seq(0, 32), Uint8List(12), 0xFFFFFFFF, data, 0, data, 0, 64), returnsNormally);
    });

    test('AEAD seal from an offset', () {
      final key = seq(1, 32), nonce = seq(100, 12), p = seq(50, 40);
      final buffer = Uint8List(60)..setAll(13, p);
      expect(ChaCha20Poly1305.seal(key, nonce, null, buffer, 13, 40), ChaCha20Poly1305.seal(key, nonce, null, p, 0, 40));
      expect(() => ChaCha20Poly1305.seal(key, nonce, null, buffer, 30, 40), throwsArgumentError);
    });
  });

  group('SHA-256 HMAC and HKDF', () {
    test('HKDF RFC 5869 test cases 1 to 3', () {
      expect(hexOf(Hkdf.derive(H('000102030405060708090a0b0c'), H('0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b'), H('f0f1f2f3f4f5f6f7f8f9'), 42)),
          '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
      expect(hexOf(Hkdf.derive(seq(0x60, 80), seq(0x00, 80), seq(0xb0, 80), 82)),
          'b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87');
      expect(hexOf(Hkdf.derive(Uint8List(0), H('0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b'), Uint8List(0), 42)),
          '8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8');
    });
  });

  group('chacha20-poly1305 datagram', () {
    setUp(() => DirectCipher.chaCha20Poly1305Implementation = ManagedChaCha20Poly1305());
    const c = DirectPacket.CIPHER_CHACHA20_POLY1305;

    test('DeriveKey: one key per direction and epoch, fixed values', () {
      expect(hexOf(DirectPacket.deriveKey(PAIR_KEY, c, 0, 1, EPOCH)), KEY_0_TO_1);
      expect(hexOf(DirectPacket.deriveKey(PAIR_KEY, c, 1, 0, EPOCH)), KEY_1_TO_0);
      expect(hexOf(DirectPacket.deriveKey(PAIR_KEY, c, 3, 7, EPOCH)), KEY_3_TO_7);
      expect(hexOf(DirectPacket.deriveKey(PAIR_KEY, c, 0, 1, seq(0x20, 8))), KEY_0_TO_1_OTHER_EPOCH);
    });

    test('Seal: fixed datagram', () {
      final d = DirectPacket.seal(c, H(KEY_0_TO_1), 0, 1, EPOCH, 5, PUNCH, 0, PUNCH.length);
      expect(hexOf(d), PUNCH_DATAGRAM);
      expect(d.length, PUNCH.length + DirectPacket.OVERHEAD);
    });

    test('Seal from an offset', () {
      final buffer = Uint8List(20)..setAll(9, PUNCH);
      expect(hexOf(DirectPacket.seal(c, H(KEY_0_TO_1), 0, 1, EPOCH, 5, buffer, 9, PUNCH.length)), PUNCH_DATAGRAM);
    });

    test('supported ciphers, most preferred first', () {
      expect(DirectPacket.supportedCiphers, [c, DirectPacket.CIPHER_HMAC_SHA256]);
    });

    test('every seal and open uses the installed implementation', () {
      final counting = _CountingAead();
      DirectCipher.chaCha20Poly1305Implementation = counting;
      final d = session(c, 0, [1]).senderFor(1).seal(PUNCH, 0, PUNCH.length);
      expect(session(c, 1, [0]).receiverFor(0).open(d, d.length), PUNCH);
      expect(counting.seals, 1);
      expect(counting.opens, 1);
      expect(hexOf(DirectPacket.seal(c, H(KEY_0_TO_1), 0, 1, EPOCH, 5, PUNCH, 0, PUNCH.length)), PUNCH_DATAGRAM);
    });

    fullSizeTest(c, '6e7704334254948a33fc33d70fce8ff6e9f6da23bbe812ee28b0d05012b5e1dc', 'af8efa21e96fc8e5d60c9bf5d1974461');
    cipherIndependentTests(c);
  });

  group('hmac-sha256 datagram', () {
    const c = DirectPacket.CIPHER_HMAC_SHA256;

    test('key and datagram match the fixed values', () {
      expect(hexOf(DirectPacket.deriveKey(PAIR_KEY, c, 0, 1, EPOCH)), KEY_HMAC_0_TO_1);
      final d = DirectPacket.seal(c, H(KEY_HMAC_0_TO_1), 0, 1, EPOCH, 5, PUNCH, 0, PUNCH.length);
      expect(hexOf(d), PUNCH_DATAGRAM_HMAC);
      expect(d.sublist(DirectPacket.HEADER_LENGTH, DirectPacket.HEADER_LENGTH + PUNCH.length), PUNCH);
      expect(DirectPacket.open(c, H(KEY_HMAC_0_TO_1), 0, 1, d, d.length), PUNCH);
    });

    test('with no encryption, only authentication is supported and nothing encrypts', () {
      DirectCipher.chaCha20Poly1305Implementation = null;
      const cc = DirectPacket.CIPHER_CHACHA20_POLY1305;
      expect(DirectPacket.supportedCiphers, [c]);
      expect(DirectPacket.isSupported(cc), isFalse);
      expect(() => DirectSession(cc, 0, {1: PAIR_KEY}), throwsArgumentError);
      expect(() => DirectPacket.seal(cc, H(KEY_0_TO_1), 0, 1, EPOCH, 5, PUNCH, 0, PUNCH.length), throwsArgumentError);
      final pd = H(PUNCH_DATAGRAM);
      expect(() => DirectPacket.open(cc, H(KEY_0_TO_1), 0, 1, pd, pd.length), throwsArgumentError);
      final d = DirectSession(c, 0, {1: PAIR_KEY}).senderFor(1).seal(PUNCH, 0, PUNCH.length);
      expect(DirectSession(c, 1, {0: PAIR_KEY}).receiverFor(0).open(d, d.length), PUNCH);
    });

    fullSizeTest(c, '92f1d6b388acb8089b2bc4875aae5d1e805a59a85311f88d4c2fc11acefccae9', 'e6be093c0d74a1aa68484a5b009c2279');

    test('every changed byte is refused', () {
      DirectCipher.chaCha20Poly1305Implementation = ManagedChaCha20Poly1305();
      final d = H(PUNCH_DATAGRAM_HMAC);
      for (var i = 0; i < d.length; ++i) {
        final changed = flip(d, i);
        expect(DirectPacket.open(c, H(KEY_HMAC_0_TO_1), 0, 1, changed, changed.length), isNull, reason: 'byte $i');
      }
      expect(DirectPacket.open(c, H(KEY_0_TO_1), 0, 1, d, d.length), isNull);
      expect(DirectPacket.open(DirectPacket.CIPHER_CHACHA20_POLY1305, H(KEY_HMAC_0_TO_1), 0, 1, d, d.length), isNull);
    });

    test('seal from an offset in a larger buffer', () {
      final buffer = Uint8List(20)..setAll(9, PUNCH);
      expect(hexOf(DirectPacket.seal(c, H(KEY_HMAC_0_TO_1), 0, 1, EPOCH, 5, buffer, 9, PUNCH.length)), PUNCH_DATAGRAM_HMAC);
    });

    test('open from a larger receive buffer', () {
      final d = H(PUNCH_DATAGRAM_HMAC);
      final buffer = randomBytes(math.Random(15734), 1500)..setAll(0, d);
      expect(DirectPacket.open(c, H(KEY_HMAC_0_TO_1), 0, 1, buffer, d.length), PUNCH);
    });

    test('the implementation reads only its range of a larger buffer', () {
      final hmac = HmacSha256Authentication();
      final key = H(KEY_HMAC_0_TO_1), header = seq(0x30, DirectPacket.HEADER_LENGTH);
      final sealed = hmac.seal(key, null, header, PUNCH, 0, PUNCH.length);
      final buffer = randomBytes(math.Random(15734), 100)..setAll(7, sealed);
      expect(hmac.open(key, null, header, buffer, 7, sealed.length), PUNCH);
      expect(hmac.open(key, null, header, buffer, 7, sealed.length - 1), isNull);
      expect(hmac.open(key, null, header, buffer, 95, sealed.length), isNull);
    });

    test('the tag covers every header byte', () {
      final key = H(KEY_HMAC_0_TO_1);
      final d = DirectPacket.seal(c, key, 0, 1, EPOCH, 7, PUNCH, 0, PUNCH.length);
      expect(DirectPacket.open(c, key, 0, 1, d, d.length), PUNCH);
      for (var i = 3; i < DirectPacket.HEADER_LENGTH; ++i) {
        final changed = flip(d, i);
        expect(DirectPacket.open(c, key, 0, 1, changed, changed.length), isNull, reason: 'header byte $i');
      }
    });

    cipherIndependentTests(c);
  });

  group('replay window', () {
    test('drops repeats and the too old', () {
      final w = ReplayWindow();
      expect(w.isNew(0), isTrue);
      w.accept(0);
      expect(w.isNew(0), isFalse);
      w.accept(10);
      expect(w.isNew(5), isTrue);
      w.accept(5);
      expect(w.isNew(5), isFalse);
      expect(w.isNew(10), isFalse);
      expect(w.isNew(11), isTrue);
      w.accept(100);
      expect(w.isNew(100 - ReplayWindow.SIZE), isFalse);
      expect(w.isNew(100 - ReplayWindow.SIZE + 1), isTrue);
      expect(w.isNew(10), isFalse);
    });

    for (final jump in [63, 64, 65, 128]) {
      test('jumps ahead by $jump', () {
        final w = ReplayWindow()
          ..accept(0)
          ..accept(5)
          ..accept(5 + jump);
        for (var s = 6; s < 5 + jump; ++s) {
          expect(w.isNew(s), (5 + jump) - s < ReplayWindow.SIZE, reason: 'sequence $s');
        }
        expect(w.isNew(5), isFalse);
        expect(w.isNew(5 + jump), isFalse);
      });
    }

    test('starts anywhere, even near the top', () {
      final w = ReplayWindow()..accept(1000);
      expect(w.isNew(999), isTrue);
      w.accept(999);
      expect(w.isNew(999), isFalse);
      // -1 is 2^64 - 1 as an unsigned 64-bit sequence
      final top = ReplayWindow()..accept(-2);
      expect(top.isNew(-1), isTrue);
      top.accept(-1);
      expect(top.isNew(-2), isFalse);
      expect(top.isNew(-64), isTrue);
    });
  });
}

class _CountingAead implements DirectAead {
  int seals = 0, opens = 0;
  final _inner = ManagedChaCha20Poly1305();

  @override
  Uint8List seal(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List plaintext, int offset, int length) {
    ++seals;
    return _inner.seal(key, nonce, aad, plaintext, offset, length);
  }

  @override
  Uint8List? open(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List sealed, int offset, int length) {
    ++opens;
    return _inner.open(key, nonce, aad, sealed, offset, length);
  }
}
