// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:math' as math;
import 'dart:typed_data';

/// AEAD_CHACHA20_POLY1305 (RFC 8439) for direct connect, in plain Dart: the SDK has none.
/// 64-bit int arithmetic, so native only (direct connect is off on the web anyway).
class ChaCha20Poly1305 {
  static const int KEY_LENGTH = 32;
  static const int NONCE_LENGTH = 12;
  static const int TAG_LENGTH = 16;

  /// Encrypts [length] bytes of [plaintext] from [offset], authenticated with [aad].
  /// Returns the ciphertext then the 16-byte tag.
  static Uint8List seal(Uint8List key, Uint8List nonce, Uint8List? aad, Uint8List plaintext, int offset, int length) {
    _checkKeyAndNonce(key, nonce);
    _checkRange(plaintext, offset, length);
    final output = Uint8List(length + TAG_LENGTH);
    ChaCha20.xor(key, nonce, 1, plaintext, offset, output, 0, length);
    output.setRange(length, length + TAG_LENGTH, _computeTag(key, nonce, aad, output, 0, length));
    return output;
  }

  /// Checks the tag ending [length] bytes of [sealed] from [offset], then decrypts the rest.
  /// Null if the tag does not match (wrong data, AAD, key or nonce).
  static Uint8List? open(Uint8List key, Uint8List nonce, Uint8List? aad, Uint8List sealed, int offset, int length) {
    _checkKeyAndNonce(key, nonce);
    if (offset < 0 || length < TAG_LENGTH || length > sealed.length - offset) return null;
    final cipherLength = length - TAG_LENGTH;
    final expected = _computeTag(key, nonce, aad, sealed, offset, cipherLength);

    // Constant-time compare
    var difference = 0;
    for (var i = 0; i < TAG_LENGTH; ++i) {
      difference |= expected[i] ^ sealed[offset + cipherLength + i];
    }
    if (difference != 0) return null;

    final plaintext = Uint8List(cipherLength);
    ChaCha20.xor(key, nonce, 1, sealed, offset, plaintext, 0, cipherLength);
    return plaintext;
  }

  // RFC 8439 2.8: Poly1305 over the AAD and ciphertext, each padded to 16 bytes, then both lengths
  static Uint8List _computeTag(Uint8List key, Uint8List nonce, Uint8List? aad, Uint8List cipher, int offset, int length) {
    // The one-time Poly1305 key is the first half of key stream block 0 (RFC 8439 2.6)
    final block0 = Uint8List(64);
    ChaCha20.block(key, nonce, 0, block0);
    final mac = Poly1305(block0, 0);

    final zeros = Uint8List(16);
    final aadLength = aad?.length ?? 0;
    if (aadLength > 0) mac.update(aad!, 0, aadLength);
    mac.update(zeros, 0, (16 - aadLength % 16) % 16);
    mac.update(cipher, offset, length);
    mac.update(zeros, 0, (16 - length % 16) % 16);

    final lengths = ByteData(16)
      ..setUint32(0, aadLength, Endian.little)
      ..setUint32(8, length, Endian.little);
    mac.update(lengths.buffer.asUint8List(), 0, 16);
    return mac.finish();
  }

  static void _checkKeyAndNonce(Uint8List key, Uint8List nonce) {
    if (key.length != KEY_LENGTH) throw ArgumentError('the key must be 32 bytes');
    if (nonce.length != NONCE_LENGTH) throw ArgumentError('the nonce must be 12 bytes');
  }

  static void _checkRange(Uint8List data, int offset, int length) {
    if (offset < 0 || length < 0 || length > data.length - offset) {
      throw ArgumentError('offset and length must lie within the data');
    }
  }
}

/// The ChaCha20 stream cipher (RFC 8439 2.4), with a 96-bit nonce and 32-bit block counter.
class ChaCha20 {
  static const int _MASK32 = 0xFFFFFFFF;

  /// One 64-byte block of key stream (RFC 8439 2.3).
  static void block(Uint8List key, Uint8List nonce, int counter, Uint8List outBlock) {
    _keyStreamBlock(_initialState(key, nonce, counter), Uint32List(16), outBlock);
  }

  /// XORs [length] bytes of [input] from [inOffset] with the key stream from block [counter],
  /// into [output] from [outOffset]. Encrypts and decrypts alike.
  static void xor(Uint8List key, Uint8List nonce, int counter, Uint8List input, int inOffset, Uint8List output,
      int outOffset, int length) {
    // The 32-bit block counter must not wrap: block 0 is where the Poly1305 key comes from
    if (counter + (length + 63) ~/ 64 > _MASK32 + 1) throw ArgumentError('too long for the block counter');
    final state = _initialState(key, nonce, counter);
    final working = Uint32List(16);
    final blockBytes = Uint8List(64);
    for (var done = 0; done < length; done += 64) {
      _keyStreamBlock(state, working, blockBytes);
      final n = math.min(64, length - done);
      for (var i = 0; i < n; ++i) {
        output[outOffset + done + i] = input[inOffset + done + i] ^ blockBytes[i];
      }
      state[12] = state[12] + 1;
    }
  }

  static Uint32List _initialState(Uint8List key, Uint8List nonce, int counter) {
    final s = Uint32List(16);
    // "expand 32-byte k"
    s[0] = 0x61707865;
    s[1] = 0x3320646e;
    s[2] = 0x79622d32;
    s[3] = 0x6b206574;
    for (var i = 0; i < 8; ++i) {
      s[4 + i] = readU32LE(key, 4 * i);
    }
    s[12] = counter;
    for (var i = 0; i < 3; ++i) {
      s[13 + i] = readU32LE(nonce, 4 * i);
    }
    return s;
  }

  static void _keyStreamBlock(Uint32List state, Uint32List x, Uint8List outBlock) {
    x.setAll(0, state);
    for (var round = 0; round < 10; ++round) {
      // Columns, then diagonals
      _quarterRound(x, 0, 4, 8, 12);
      _quarterRound(x, 1, 5, 9, 13);
      _quarterRound(x, 2, 6, 10, 14);
      _quarterRound(x, 3, 7, 11, 15);
      _quarterRound(x, 0, 5, 10, 15);
      _quarterRound(x, 1, 6, 11, 12);
      _quarterRound(x, 2, 7, 8, 13);
      _quarterRound(x, 3, 4, 9, 14);
    }
    for (var i = 0; i < 16; ++i) {
      final v = (x[i] + state[i]) & _MASK32;
      outBlock[4 * i] = v;
      outBlock[4 * i + 1] = v >> 8;
      outBlock[4 * i + 2] = v >> 16;
      outBlock[4 * i + 3] = v >> 24;
    }
  }

  // Uint32List stores truncate, so the additions wrap as in C#
  static void _quarterRound(Uint32List x, int a, int b, int c, int d) {
    x[a] = x[a] + x[b];
    x[d] = _rotl(x[d] ^ x[a], 16);
    x[c] = x[c] + x[d];
    x[b] = _rotl(x[b] ^ x[c], 12);
    x[a] = x[a] + x[b];
    x[d] = _rotl(x[d] ^ x[a], 8);
    x[c] = x[c] + x[d];
    x[b] = _rotl(x[b] ^ x[c], 7);
  }

  static int _rotl(int v, int n) => ((v << n) | (v >> (32 - n))) & _MASK32;

  static int readU32LE(Uint8List b, int o) => b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
}

/// Incremental Poly1305 (RFC 8439 2.5), in five 26-bit limbs so every product fits in 64 bits.
class Poly1305 {
  static const int _MASK26 = 0x3ffffff;
  static const int _MASK32 = 0xFFFFFFFF;

  final int _r0, _r1, _r2, _r3, _r4;
  final int _s1, _s2, _s3, _s4;
  final int _pad0, _pad1, _pad2, _pad3;
  int _h0 = 0, _h1 = 0, _h2 = 0, _h3 = 0, _h4 = 0;
  final Uint8List _buffer = Uint8List(16);
  int _buffered = 0;
  bool _finished = false;

  /// [key] holds the 32-byte one-time key from [offset]: r, then s. r is clamped (RFC 8439 2.5).
  Poly1305(Uint8List key, int offset)
      : _r0 = ChaCha20.readU32LE(key, offset + 0) & 0x3ffffff,
        _r1 = (ChaCha20.readU32LE(key, offset + 3) >> 2) & 0x3ffff03,
        _r2 = (ChaCha20.readU32LE(key, offset + 6) >> 4) & 0x3ffc0ff,
        _r3 = (ChaCha20.readU32LE(key, offset + 9) >> 6) & 0x3f03fff,
        _r4 = (ChaCha20.readU32LE(key, offset + 12) >> 8) & 0x00fffff,
        _s1 = ((ChaCha20.readU32LE(key, offset + 3) >> 2) & 0x3ffff03) * 5,
        _s2 = ((ChaCha20.readU32LE(key, offset + 6) >> 4) & 0x3ffc0ff) * 5,
        _s3 = ((ChaCha20.readU32LE(key, offset + 9) >> 6) & 0x3f03fff) * 5,
        _s4 = ((ChaCha20.readU32LE(key, offset + 12) >> 8) & 0x00fffff) * 5,
        _pad0 = ChaCha20.readU32LE(key, offset + 16),
        _pad1 = ChaCha20.readU32LE(key, offset + 20),
        _pad2 = ChaCha20.readU32LE(key, offset + 24),
        _pad3 = ChaCha20.readU32LE(key, offset + 28);

  void update(Uint8List data, int offset, int length) {
    if (_finished) throw StateError('Poly1305 already finished');
    var i = 0;
    if (_buffered > 0) {
      final take = math.min(16 - _buffered, length);
      _buffer.setRange(_buffered, _buffered + take, data, offset);
      _buffered += take;
      i = take;
      if (_buffered < 16) return;
      _processBlock(_buffer, 0, 1 << 24);
      _buffered = 0;
    }
    for (; i + 16 <= length; i += 16) {
      _processBlock(data, offset + i, 1 << 24);
    }
    if (i < length) {
      _buffer.setRange(0, length - i, data, offset + i);
      _buffered = length - i;
    }
  }

  /// The 16-byte tag. The object cannot be used after this.
  Uint8List finish() {
    if (_finished) throw StateError('Poly1305 already finished');
    _finished = true;
    if (_buffered > 0) {
      // A short last block gets a 1 byte after it, and no high bit
      _buffer[_buffered] = 1;
      _buffer.fillRange(_buffered + 1, 16, 0);
      _processBlock(_buffer, 0, 0);
    }

    var h0 = _h0, h1 = _h1, h2 = _h2, h3 = _h3, h4 = _h4;
    int c;
    // Carry fully
    c = h1 >> 26; h1 &= _MASK26; h2 += c;
    c = h2 >> 26; h2 &= _MASK26; h3 += c;
    c = h3 >> 26; h3 &= _MASK26; h4 += c;
    c = h4 >> 26; h4 &= _MASK26; h0 += c * 5;
    c = h0 >> 26; h0 &= _MASK26; h1 += c;

    // g = h + 5 - 2^130; use it in place of h when it is not negative, i.e. h >= 2^130 - 5
    var g0 = h0 + 5; c = g0 >> 26; g0 &= _MASK26;
    var g1 = h1 + c; c = g1 >> 26; g1 &= _MASK26;
    var g2 = h2 + c; c = g2 >> 26; g2 &= _MASK26;
    var g3 = h3 + c; c = g3 >> 26; g3 &= _MASK26;
    final g4 = h4 + c - (1 << 26);

    final useH = g4 >> 63; // all ones when g4 went negative (arithmetic shift)
    final useG = ~useH;
    h0 = (h0 & useH) | (g0 & useG);
    h1 = (h1 & useH) | (g1 & useG);
    h2 = (h2 & useH) | (g2 & useG);
    h3 = (h3 & useH) | (g3 & useG);
    h4 = (h4 & useH) | (g4 & useG);

    // Back to four 32-bit words, then add s modulo 2^128
    var w0 = (h0 | (h1 << 26)) & _MASK32;
    var w1 = ((h1 >> 6) | (h2 << 20)) & _MASK32;
    var w2 = ((h2 >> 12) | (h3 << 14)) & _MASK32;
    var w3 = ((h3 >> 18) | (h4 << 8)) & _MASK32;

    var f = w0 + _pad0; w0 = f & _MASK32;
    f = w1 + _pad1 + (f >> 32); w1 = f & _MASK32;
    f = w2 + _pad2 + (f >> 32); w2 = f & _MASK32;
    f = w3 + _pad3 + (f >> 32); w3 = f & _MASK32;

    final tag = ByteData(16)
      ..setUint32(0, w0, Endian.little)
      ..setUint32(4, w1, Endian.little)
      ..setUint32(8, w2, Endian.little)
      ..setUint32(12, w3, Endian.little);
    return tag.buffer.asUint8List();
  }

  void _processBlock(Uint8List m, int o, int hibit) {
    var h0 = _h0 + (ChaCha20.readU32LE(m, o + 0) & _MASK26);
    var h1 = _h1 + ((ChaCha20.readU32LE(m, o + 3) >> 2) & _MASK26);
    var h2 = _h2 + ((ChaCha20.readU32LE(m, o + 6) >> 4) & _MASK26);
    var h3 = _h3 + ((ChaCha20.readU32LE(m, o + 9) >> 6) & _MASK26);
    var h4 = _h4 + ((ChaCha20.readU32LE(m, o + 12) >> 8) | hibit);

    // h *= r, modulo 2^130 - 5 (the s values fold the high part back in, times 5)
    final d0 = h0 * _r0 + h1 * _s4 + h2 * _s3 + h3 * _s2 + h4 * _s1;
    var d1 = h0 * _r1 + h1 * _r0 + h2 * _s4 + h3 * _s3 + h4 * _s2;
    var d2 = h0 * _r2 + h1 * _r1 + h2 * _r0 + h3 * _s4 + h4 * _s3;
    var d3 = h0 * _r3 + h1 * _r2 + h2 * _r1 + h3 * _r0 + h4 * _s4;
    var d4 = h0 * _r4 + h1 * _r3 + h2 * _r2 + h3 * _r1 + h4 * _r0;

    int c;
    c = d0 >> 26; h0 = d0 & _MASK26; d1 += c;
    c = d1 >> 26; h1 = d1 & _MASK26; d2 += c;
    c = d2 >> 26; h2 = d2 & _MASK26; d3 += c;
    c = d3 >> 26; h3 = d3 & _MASK26; d4 += c;
    c = d4 >> 26; h4 = d4 & _MASK26;
    h0 += c * 5;
    c = h0 >> 26; h0 &= _MASK26; h1 += c;

    _h0 = h0; _h1 = h1; _h2 = h2; _h3 = h3; _h4 = h4;
  }
}
