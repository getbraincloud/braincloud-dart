// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'chacha20_poly1305.dart';

/// Compile with `-DBRAINCLOUD_DIRECT_CONNECT_ENCRYPTION=true` to include chacha20-poly1305.
/// Without it the cipher is tree-shaken out and only hmac-sha256 is offered.
const bool kDirectConnectEncryption = bool.fromEnvironment('BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION');
const bool _kIsWeb = bool.fromEnvironment('dart.library.js_interop');

/// The datagram players send each other when connected directly; byte for byte the C# DirectPacket.
///
/// ```
/// offset  size  field
///      0     1  FORMAT (0xB1): brainCloud direct connect, format 1
///      1     1  sender's net id
///      2     1  receiver's net id
///      3     8  sender's epoch: 4 random bytes for the attempt, then a 4-byte big-endian count
///     11     8  sequence number, big-endian, from 0 within the epoch
///     19     n  packet: encrypted with chacha20-poly1305, unchanged with hmac-sha256
///   19+n    16  authentication tag
/// ```
///
/// Sequence numbers are unsigned 64-bit values held in a Dart int (two's complement on native).
class DirectPacket {
  static const int FORMAT = 0xB1;
  static const int EPOCH_LENGTH = 8;
  static const int HEADER_LENGTH = 19;
  static const int KEY_LENGTH = 32;
  static const int NONCE_LENGTH = 12;
  static const int TAG_LENGTH = 16;
  static const int OVERHEAD = HEADER_LENGTH + TAG_LENGTH;

  /// Largest datagram sent or accepted: fits IPv6's 1,280-byte minimum MTU.
  static const int MAX_DATAGRAM_LENGTH = 1232;

  /// Length of the secret brainCloud gives each pair of players (DIRECT_CONNECT peers[].pairKey).
  static const int PAIR_KEY_LENGTH = 16;

  static const String CIPHER_CHACHA20_POLY1305 = 'chacha20-poly1305';
  static const String CIPHER_HMAC_SHA256 = 'hmac-sha256';

  /// Ciphers this player can use, most preferred first.
  static List<String> get supportedCiphers => List.unmodifiable(
      [CIPHER_CHACHA20_POLY1305, CIPHER_HMAC_SHA256].where(isSupported));

  static bool isSupported(String? cipher) => DirectCipher.forName(cipher) != null;

  static final Uint8List _KEY_SALT = Uint8List.fromList(ascii.encode('brainCloud direct connect'));

  /// HKDF-SHA256(ikm = pair key, salt = "brainCloud direct connect",
  /// info = cipher name, 0, sender, receiver, epoch).
  static Uint8List deriveKey(Uint8List pairKey, String? cipher, int sender, int receiver, Uint8List epoch) =>
      deriveKeyFromExtracted(extractKey(pairKey), cipher, sender, receiver, epoch);

  /// The epoch-independent first step of [deriveKey].
  static Uint8List extractKey(Uint8List pairKey) {
    if (pairKey.length != PAIR_KEY_LENGTH) throw ArgumentError('a pair key must be 16 bytes');
    return Hkdf.extract(_KEY_SALT, pairKey);
  }

  static Uint8List deriveKeyFromExtracted(Uint8List extracted, String? cipher, int sender, int receiver, Uint8List epoch) {
    if (!isSupported(cipher)) throw ArgumentError('unsupported cipher: $cipher');
    if (epoch.length != EPOCH_LENGTH) throw ArgumentError('the epoch must be 8 bytes');
    checkNetId(sender);
    checkNetId(receiver);
    final name = ascii.encode(cipher!);
    final info = Uint8List(name.length + 3 + EPOCH_LENGTH)
      ..setAll(0, name)
      ..[name.length] = 0
      ..[name.length + 1] = sender
      ..[name.length + 2] = receiver
      ..setAll(name.length + 3, epoch);
    return Hkdf.expand(extracted, info, KEY_LENGTH);
  }

  /// The datagram carrying [length] bytes of [packet] from [offset].
  static Uint8List seal(String? cipher, Uint8List key, int sender, int receiver, Uint8List epoch, int sequence,
      Uint8List packet, int offset, int length) {
    checkNetId(sender);
    checkNetId(receiver);
    if (epoch.length != EPOCH_LENGTH) throw ArgumentError('the epoch must be 8 bytes');
    if (length > MAX_DATAGRAM_LENGTH - OVERHEAD) throw ArgumentError('too long for one datagram: $length bytes');
    final header = Uint8List(HEADER_LENGTH)
      ..[0] = FORMAT
      ..[1] = sender
      ..[2] = receiver
      ..setAll(3, epoch);
    for (var i = 0; i < 8; ++i) {
      header[11 + i] = (sequence >> (56 - 8 * i)) & 0xff;
    }
    final sealedPacket = _implementation(cipher).seal(key, _nonceFor(header), header, packet, offset, length);
    return Uint8List(HEADER_LENGTH + sealedPacket.length)
      ..setAll(0, header)
      ..setAll(HEADER_LENGTH, sealedPacket);
  }

  /// The header of a received datagram's first [length] bytes; null if not this format.
  static DirectHeader? tryReadHeader(Uint8List? datagram, int length) {
    if (datagram == null ||
        length < OVERHEAD ||
        length > MAX_DATAGRAM_LENGTH ||
        length > datagram.length ||
        datagram[0] != FORMAT) {
      return null;
    }
    var sequence = 0;
    for (var i = 0; i < 8; ++i) {
      sequence = (sequence << 8) | datagram[11 + i];
    }
    return DirectHeader(datagram[1], datagram[2], Uint8List.fromList(datagram.sublist(3, 3 + EPOCH_LENGTH)), sequence);
  }

  /// The packet in a received datagram, or null if it is not from [expectedSender] to
  /// [expectedReceiver] or does not open. Take the expected ids from the key, never the header.
  static Uint8List? open(String? cipher, Uint8List key, int expectedSender, int expectedReceiver, Uint8List? datagram, int length) {
    final copy = copyReceived(datagram, length);
    return copy == null ? null : openCopy(cipher, key, expectedSender, expectedReceiver, copy);
  }

  /// A copy of a received datagram's first [length] bytes, or null for a bad length.
  static Uint8List? copyReceived(Uint8List? datagram, int length) {
    if (datagram == null || length < OVERHEAD || length > MAX_DATAGRAM_LENGTH || length > datagram.length) return null;
    return Uint8List.fromList(datagram.sublist(0, length));
  }

  /// [open], for a datagram already copied with [copyReceived].
  static Uint8List? openCopy(String? cipher, Uint8List key, int expectedSender, int expectedReceiver, Uint8List datagram) {
    final h = tryReadHeader(datagram, datagram.length);
    if (h == null) return null;
    if (h.sender != expectedSender || h.receiver != expectedReceiver) return null;
    final header = Uint8List.sublistView(datagram, 0, HEADER_LENGTH);
    return _implementation(cipher)
        .open(key, _nonceFor(header), header, datagram, HEADER_LENGTH, datagram.length - HEADER_LENGTH);
  }

  // The datagram does not name its cipher: the whole attempt uses the one the server chose.
  static DirectAead _implementation(String? cipher) {
    final aead = DirectCipher.forName(cipher);
    if (aead == null) throw ArgumentError('unsupported cipher: $cipher');
    return aead;
  }

  static final math.Random _random = math.Random.secure();

  /// A new random epoch prefix, per attempt, so sessions cannot be linked.
  static Uint8List randomPrefix() => Uint8List.fromList(List.generate(4, (_) => _random.nextInt(256)));

  static Uint8List makeEpoch(Uint8List prefix, int count) => Uint8List(EPOCH_LENGTH)
    ..setRange(0, 4, prefix)
    ..[4] = count >> 24
    ..[5] = count >> 16
    ..[6] = count >> 8
    ..[7] = count;

  static bool samePrefix(Uint8List a, Uint8List b) => a[0] == b[0] && a[1] == b[1] && a[2] == b[2] && a[3] == b[3];

  static int epochCount(Uint8List epoch) => (epoch[4] << 24) | (epoch[5] << 16) | (epoch[6] << 8) | epoch[7];

  /// a > b, comparing sequence numbers as unsigned 64-bit.
  static bool sequenceAfter(int a, int b) => (a ^ _signBit) > (b ^ _signBit);
  static final int _signBit = 1 << 63;

  static Uint8List _nonceFor(Uint8List header) => Uint8List(NONCE_LENGTH)..setRange(4, 12, header, 11);

  static void checkNetId(int netId) {
    if (netId < 0 || netId > 255) throw RangeError('net id $netId');
  }
}

/// A datagram's header fields.
class DirectHeader {
  final int sender;
  final int receiver;
  final Uint8List epoch;

  /// Unsigned 64-bit, stored in a Dart int.
  final int sequence;
  const DirectHeader(this.sender, this.receiver, this.epoch, this.sequence);
}

/// SHA-256 HMAC and HKDF (RFC 5869).
class Hkdf {
  static Uint8List hmac(List<int> key, List<int> data) =>
      Uint8List.fromList(crypto.Hmac(crypto.sha256, key).convert(data).bytes);

  static Uint8List derive(Uint8List salt, Uint8List ikm, Uint8List info, int length) =>
      expand(extract(salt, ikm), info, length);

  static Uint8List extract(Uint8List salt, Uint8List ikm) => hmac(salt.isEmpty ? Uint8List(32) : salt, ikm);

  static Uint8List expand(Uint8List prk, Uint8List info, int length) {
    if (length < 0 || length > 255 * 32) throw ArgumentError('bad HKDF length');
    final out = Uint8List(length);
    var t = Uint8List(0);
    for (var i = 1, done = 0; done < length; ++i) {
      t = hmac(prk, [...t, ...info, i]);
      final n = math.min(32, length - done);
      out.setRange(done, done + n, t);
      done += n;
    }
    return out;
  }
}

/// A cipher as direct connect uses it: 32-byte key, 12-byte nonce, header as associated data,
/// 16-byte tag after the packet.
abstract class DirectAead {
  Uint8List seal(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List plaintext, int offset, int length);

  /// The packet from [length] bytes of [sealed] at [offset], or null if the tag does not match.
  Uint8List? open(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List sealed, int offset, int length);
}

/// hmac-sha256: the packet in the clear, then the first 16 bytes of HMAC-SHA256(header ‖ packet).
class HmacSha256Authentication implements DirectAead {
  @override
  Uint8List seal(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List plaintext, int offset, int length) {
    if (offset < 0 || length < 0 || length > plaintext.length - offset) throw ArgumentError('bad packet range');
    final message = _macInput(aad, plaintext, offset, length);
    return Uint8List(length + DirectPacket.TAG_LENGTH)
      ..setRange(0, length, message, aad.length)
      ..setRange(length, length + DirectPacket.TAG_LENGTH, _mac(key, message));
  }

  @override
  Uint8List? open(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List sealed, int offset, int length) {
    if (offset < 0 || length < DirectPacket.TAG_LENGTH || length > sealed.length - offset) return null;
    final packetLength = length - DirectPacket.TAG_LENGTH;
    // Check and return the same copy
    final message = _macInput(aad, sealed, offset, packetLength);
    final expected = _mac(key, message);
    var difference = 0;
    for (var i = 0; i < DirectPacket.TAG_LENGTH; ++i) {
      difference |= expected[i] ^ sealed[offset + packetLength + i];
    }
    if (difference != 0) return null;
    return Uint8List.fromList(message.sublist(aad.length));
  }

  static Uint8List _macInput(Uint8List aad, Uint8List packet, int offset, int length) =>
      Uint8List(aad.length + length)
        ..setAll(0, aad)
        ..setRange(aad.length, aad.length + length, packet, offset);

  static Uint8List _mac(Uint8List key, Uint8List message) {
    if (key.length != DirectPacket.KEY_LENGTH) throw ArgumentError('the key must be 32 bytes');
    return Hkdf.hmac(key, message);
  }
}

/// ChaCha20-Poly1305 as implemented in this library.
class ManagedChaCha20Poly1305 implements DirectAead {
  @override
  Uint8List seal(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List plaintext, int offset, int length) =>
      ChaCha20Poly1305.seal(key, nonce!, aad, plaintext, offset, length);

  @override
  Uint8List? open(Uint8List key, Uint8List? nonce, Uint8List aad, Uint8List sealed, int offset, int length) =>
      ChaCha20Poly1305.open(key, nonce!, aad, sealed, offset, length);
}

/// Which implementation protects direct traffic with each cipher. hmac-sha256 is always available;
/// chacha20-poly1305 only with [kDirectConnectEncryption], or when the game installs one
/// (e.g. an OS-backed cipher in Flutter) through [chaCha20Poly1305Implementation].
class DirectCipher {
  static final DirectAead _hmacSha256 = HmacSha256Authentication();
  static String? _chaCha20Poly1305Missing;
  static bool _missingNoteTaken = false;
  static DirectAead? _chaCha20Poly1305 = _defaultChaCha20Poly1305();

  static DirectAead? _defaultChaCha20Poly1305() {
    if (!kDirectConnectEncryption) {
      _chaCha20Poly1305Missing = 'BRAINCLOUD_DIRECT_CONNECT_ENCRYPTION is not defined';
      return null;
    }
    // The managed cipher needs 64-bit ints, and the web has no direct connect anyway
    if (_kIsWeb) {
      _chaCha20Poly1305Missing = 'direct connect is not available on the web';
      return null;
    }
    return ManagedChaCha20Poly1305();
  }

  /// Why there is no chacha20-poly1305 by default, or null when there is one.
  static String? get chaCha20Poly1305Missing => _chaCha20Poly1305Missing;

  /// Why there is no chacha20-poly1305, the first time it is asked while there is none.
  static String? takeChaCha20Poly1305MissingNote() {
    if (_chaCha20Poly1305 != null || _chaCha20Poly1305Missing == null || _missingNoteTaken) return null;
    _missingNoteTaken = true;
    return _chaCha20Poly1305Missing;
  }

  static DirectAead? forName(String? cipher) {
    if (cipher == DirectPacket.CIPHER_CHACHA20_POLY1305) return _chaCha20Poly1305;
    if (cipher == DirectPacket.CIPHER_HMAC_SHA256) return _hmacSha256;
    return null;
  }

  /// Replaces the ChaCha20-Poly1305 implementation (null removes it). Set it at startup.
  static DirectAead? get chaCha20Poly1305Implementation => _chaCha20Poly1305;
  static set chaCha20Poly1305Implementation(DirectAead? value) => _chaCha20Poly1305 = value;
}

/// What this player sends to one peer in one epoch: the key and a rising sequence number.
class DirectSender {
  final String _cipher;
  final int _sender;
  final int receiver;
  final Uint8List _epoch;
  final Uint8List _key;
  int _next = 0;
  bool _retired = false;

  /// For [DirectSession] and tests only: reusing an epoch with the same pair key reuses nonces.
  DirectSender(Uint8List pairKey, String cipher, int sender, this.receiver, Uint8List epoch)
      : _cipher = cipher,
        _sender = sender,
        _epoch = Uint8List.fromList(epoch),
        _key = DirectPacket.deriveKey(pairKey, cipher, sender, receiver, epoch);

  /// The sequence number the next datagram will carry.
  int get nextSequence => _next;

  /// The datagram carrying [length] bytes of [packet] from [offset]. Throws once retired.
  Uint8List seal(Uint8List packet, int offset, int length) {
    if (_retired) throw StateError('this sender was replaced by a newer one');
    // A sequence number used twice would reuse a nonce; -1 is 2^64 - 1
    if (_next == -1) throw StateError('sequence numbers used up; start a new sender');
    final sequence = _next++;
    return DirectPacket.seal(_cipher, _key, _sender, receiver, _epoch, sequence, packet, offset, length);
  }

  /// Stops this sender for good, and overwrites its key.
  void retire() {
    _retired = true;
    _key.fillRange(0, _key.length, 0);
  }
}

/// What this player receives from one peer: only datagrams from that peer that open, each
/// sequence once, moving only forward through the peer's epochs.
class DirectReceiver {
  final Uint8List _extracted;
  final String _cipher;
  final int _sender;
  final int _receiver;
  Uint8List? _epoch;
  Uint8List? _key;
  ReplayWindow? _window;
  bool _wiped = false;

  /// [sender] is the peer's net id, [receiver] this player's.
  DirectReceiver(Uint8List pairKey, String cipher, int sender, int receiver)
      : _extracted = DirectPacket.extractKey(pairKey),
        _cipher = cipher,
        _sender = sender,
        _receiver = receiver {
    // Fails now, not on the first datagram, for a bad cipher or id
    DirectPacket.deriveKeyFromExtracted(_extracted, cipher, sender, receiver, Uint8List(DirectPacket.EPOCH_LENGTH));
  }

  /// The packet in a received datagram, or null to drop it.
  Uint8List? open(Uint8List datagram, int length) {
    // Copy first, so the epoch and sequence recorded are the ones the tag covered
    final copy = DirectPacket.copyReceived(datagram, length);
    if (copy == null) return null;
    final h = DirectPacket.tryReadHeader(copy, copy.length);
    if (h == null || h.sender != _sender || h.receiver != _receiver) return null;
    if (_wiped) return null;

    final current = _epoch;
    if (current != null) {
      if (!DirectPacket.samePrefix(h.epoch, current)) return null;
      final count = DirectPacket.epochCount(h.epoch), currentCount = DirectPacket.epochCount(current);
      if (count < currentCount) return null;
      if (count == currentCount) {
        if (!_window!.isNew(h.sequence)) return null;
        final packet = DirectPacket.openCopy(_cipher, _key!, _sender, _receiver, copy);
        if (packet != null) _window!.accept(h.sequence);
        return packet;
      }
    }

    // First or later epoch: move to it only if a datagram decrypts with its key
    final key = DirectPacket.deriveKeyFromExtracted(_extracted, _cipher, _sender, _receiver, h.epoch);
    final opened = DirectPacket.openCopy(_cipher, key, _sender, _receiver, copy);
    if (opened == null) return null;
    _epoch = h.epoch;
    _key = key;
    _window = ReplayWindow()..accept(h.sequence);
    return opened;
  }

  /// Overwrites this receiver's keys; it opens nothing afterwards.
  void wipe() {
    _wiped = true;
    _extracted.fillRange(0, _extracted.length, 0);
    _key?.fillRange(0, _key!.length, 0);
  }
}

/// This player's side of one direct connect attempt: cipher, net ids and pair keys from
/// DIRECT_CONNECT, one receiver per peer, and the current sender to each.
class DirectSession {
  final String _cipher;
  final int netId;
  final Uint8List _prefix;
  int _count = 0;
  final Map<int, Uint8List> _pairKeys = {};
  final Map<int, DirectSender> _senders = {};
  final Map<int, DirectReceiver> _receivers = {};

  /// [pairKeys] maps each peer's net id to its 16-byte pairKey from DIRECT_CONNECT.
  /// [prefix] is for tests only.
  DirectSession(String? cipher, this.netId, Map<int, Uint8List>? pairKeys, [Uint8List? prefix])
      : _cipher = cipher ?? '',
        _prefix = Uint8List.fromList(prefix ?? DirectPacket.randomPrefix()) {
    if (!DirectPacket.isSupported(cipher)) throw ArgumentError('unsupported cipher: $cipher');
    DirectPacket.checkNetId(netId);
    if (pairKeys == null || pairKeys.isEmpty) throw ArgumentError('an attempt needs at least one peer');
    pairKeys.forEach((peer, key) {
      DirectPacket.checkNetId(peer);
      if (peer == netId) throw ArgumentError('this player is not its own peer: net id $netId');
      DirectPacket.extractKey(key); // checks the key now
      for (final other in _pairKeys.values) {
        // A key given for two peers would be shared beyond a pair
        if (_sameBytes(other, key)) throw ArgumentError('two peers were given the same pair key');
      }
      _pairKeys[peer] = Uint8List.fromList(key);
    });
  }

  /// Overwrites the pair keys and all keys derived from them, and forgets every peer.
  void clear() {
    for (final key in _pairKeys.values) {
      key.fillRange(0, key.length, 0);
    }
    for (final s in _senders.values) {
      s.retire();
    }
    for (final r in _receivers.values) {
      r.wipe();
    }
    _pairKeys.clear();
    _senders.clear();
    _receivers.clear();
  }

  bool isPeer(int peerNetId) => _pairKeys.containsKey(peerNetId);

  /// The receiver for [peerNetId], the same one for the whole attempt. Throws if not a peer.
  DirectReceiver receiverFor(int peerNetId) =>
      _receivers.putIfAbsent(peerNetId, () => DirectReceiver(_pairKey(peerNetId), _cipher, peerNetId, netId));

  /// The current sender to [peerNetId], made on first use. Throws if not a peer.
  DirectSender senderFor(int peerNetId) => _senders.putIfAbsent(peerNetId, () => _newSender(peerNetId));

  /// A new sender to [peerNetId] in a new epoch, e.g. after a rebuilt socket. Retires the old one.
  DirectSender restartSender(int peerNetId) {
    final replacement = _newSender(peerNetId);
    _senders[peerNetId]?.retire();
    _senders[peerNetId] = replacement;
    return replacement;
  }

  DirectSender _newSender(int peerNetId) {
    final key = _pairKey(peerNetId);
    if (_count == 0xFFFFFFFF) throw StateError('epochs used up for this attempt');
    ++_count;
    return DirectSender(key, _cipher, netId, peerNetId, DirectPacket.makeEpoch(_prefix, _count));
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; ++i) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Uint8List _pairKey(int peerNetId) {
    final key = _pairKeys[peerNetId];
    if (key == null) throw ArgumentError('net id $peerNetId is not a peer in this attempt');
    return key;
  }
}

/// Replay protection for one epoch from one peer, as in DTLS: the highest sequence seen plus a
/// bit for each of the 63 before it. Sequences are unsigned 64-bit in a Dart int.
class ReplayWindow {
  static const int SIZE = 64;

  int _highest = 0;
  int _seen = 0; // bit i: _highest - i has been received
  bool _any = false;

  static bool _above(int a, int b) => DirectPacket.sequenceAfter(a, b);

  // a - b for a >= b (unsigned) is within the window
  static bool _within(int difference) => difference >= 0 && difference < SIZE;

  bool isNew(int sequence) {
    if (!_any || _above(sequence, _highest)) return true;
    final behind = _highest - sequence;
    if (!_within(behind)) return false;
    return (_seen & (1 << behind)) == 0;
  }

  void accept(int sequence) {
    if (!_any) {
      _any = true;
      _highest = sequence;
      _seen = 1;
      return;
    }
    if (_above(sequence, _highest)) {
      final ahead = sequence - _highest;
      _seen = _within(ahead) ? _seen << ahead : 0;
      _seen |= 1;
      _highest = sequence;
      return;
    }
    final behind = _highest - sequence;
    if (_within(behind)) _seen |= 1 << behind;
  }
}
