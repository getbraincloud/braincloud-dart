// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'direct_udp.dart';

/// An address and port; equal when both are.
class StunEndpoint {
  final InternetAddress address;
  final int port;
  const StunEndpoint(this.address, this.port);

  @override
  bool operator ==(Object other) => other is StunEndpoint && other.address == address && other.port == port;

  @override
  int get hashCode => Object.hash(address, port);

  @override
  String toString() =>
      address.type == InternetAddressType.IPv6 ? '[${address.address}]:$port' : '${address.address}:$port';
}

/// One STUN server address's answer, or why there was none.
class StunResult {
  final StunEndpoint server;

  /// The public address the server saw for our socket, or null.
  final StunEndpoint? mapped;
  final String? error;

  /// True when the request could not be sent: no route to the address (e.g. IPv4 on an IPv6-only network).
  final bool noRoute;

  const StunResult(this.server, this.mapped, this.error, [this.noRoute = false]);
}

/// The parsed answer: the mapped address, or the reason there is none.
class StunParse {
  final StunEndpoint? mapped;
  final String? error;
  const StunParse(this.mapped, this.error);
}

/// A minimal STUN (RFC 8489) Binding client. The brainCloud STUN service expects its token, if any,
/// as the first and only attribute.
class StunClient {
  static const int HEADER_LENGTH = 20;
  static const int MAGIC_COOKIE = 0x2112A442;
  static const int BINDING_REQUEST = 0x0001;
  static const int BINDING_SUCCESS = 0x0101;
  static const int ATTR_XOR_MAPPED_ADDRESS = 0x0020;
  static const int ATTR_FINGERPRINT = 0x8028;
  static const int ATTR_TOKEN = 0xBC01;

  /// Every address saw the same public port, so a peer can reach us there.
  static const String MAPPING_EIM = 'eim';

  /// Different ports per address (symmetric NAT): a peer cannot use what STUN reports.
  static const String MAPPING_APDM = 'apdm';

  /// Fewer than two addresses answered, so there was nothing to compare.
  static const String MAPPING_UNKNOWN = 'unknown';

  static final math.Random _random = math.Random.secure();

  /// A Binding request. The token is padded to a multiple of 4; its length field is the unpadded length.
  static Uint8List buildRequest(Uint8List transactionId, Uint8List? token) {
    final body = token == null ? 0 : 4 + ((token.length + 3) & ~3);
    final msg = Uint8List(HEADER_LENGTH + body);
    _writeU16(msg, 0, BINDING_REQUEST);
    _writeU16(msg, 2, body);
    _writeU32(msg, 4, MAGIC_COOKIE);
    msg.setRange(8, 20, transactionId);
    if (token != null) {
      _writeU16(msg, 20, ATTR_TOKEN);
      _writeU16(msg, 22, token.length);
      msg.setRange(24, 24 + token.length, token);
    }
    return msg;
  }

  /// The mapped address in a Binding success response. Checks type, cookie, length, transaction id
  /// and, if present, FINGERPRINT.
  static StunParse parseResponse(Uint8List msg, int length, Uint8List transactionId) {
    if (length < HEADER_LENGTH) return const StunParse(null, 'shorter than a STUN header');
    if (_readU16(msg, 0) != BINDING_SUCCESS) return const StunParse(null, 'not a Binding success response');
    if (_readU32(msg, 4) != MAGIC_COOKIE) return const StunParse(null, 'magic cookie missing');
    if (_readU16(msg, 2) != length - HEADER_LENGTH) {
      return const StunParse(null, 'length field does not match the datagram');
    }
    for (var i = 0; i < 12; ++i) {
      if (msg[8 + i] != transactionId[i]) return const StunParse(null, 'transaction id does not match the request');
    }

    StunEndpoint? mapped;
    var p = HEADER_LENGTH;
    while (p + 4 <= length) {
      final type = _readU16(msg, p);
      final len = _readU16(msg, p + 2);
      final value = p + 4;
      if (value + len > length) return const StunParse(null, 'attribute runs past the end of the message');
      if (type == ATTR_XOR_MAPPED_ADDRESS && len >= 8) {
        final family = msg[value + 1];
        final port = _readU16(msg, value + 2) ^ (MAGIC_COOKIE >> 16);
        final ipLen = family == 0x01 ? 4 : 16;
        if (len < 4 + ipLen) return const StunParse(null, 'XOR-MAPPED-ADDRESS is too short');
        // XORed with the cookie then the transaction id, which follow it in the header
        final ip = Uint8List(ipLen);
        for (var i = 0; i < ipLen; ++i) {
          ip[i] = msg[value + 4 + i] ^ msg[4 + i];
        }
        mapped = StunEndpoint(InternetAddress.fromRawAddress(ip), port);
      } else if (type == ATTR_FINGERPRINT && len == 4) {
        if (_readU32(msg, value) != fingerprint(msg, value - 4)) return const StunParse(null, 'FINGERPRINT does not match');
      }
      p = value + ((len + 3) & ~3);
    }
    return mapped == null ? const StunParse(null, 'no XOR-MAPPED-ADDRESS in the response') : StunParse(mapped, null);
  }

  /// The FINGERPRINT value for the first [length] bytes of a message.
  static int fingerprint(Uint8List msg, int length) => _crc32(msg, length) ^ 0x5354554E;

  /// Probes every server from one socket, so the ports they report tell a punchable NAT from a
  /// symmetric one. Takes up to [attempts] doublings of [firstTimeoutMs].
  static Future<List<StunResult>> probe(DirectUdp socket, List<StunEndpoint> servers, Uint8List? token,
      {int attempts = 3, int firstTimeoutMs = 400}) async {
    final pending = <String, _Pending>{};
    final results = <StunEndpoint, StunResult>{};
    final sendErrors = <StunEndpoint, String>{};
    final noRoute = <StunEndpoint>{};
    Completer<void>? allIn;

    void onDatagram(Datagram d) {
      if (d.data.length < HEADER_LENGTH) return;
      final sent = pending[_key(d.data, 8)];
      if (sent == null) return;
      final parsed = parseResponse(d.data, d.data.length, sent.transactionId);
      results[sent.server] = StunResult(sent.server, parsed.mapped, parsed.error);
      final waiting = allIn;
      if (results.length >= servers.length && waiting != null && !waiting.isCompleted) waiting.complete();
    }

    final sub = socket.tap().listen(onDatagram);
    try {
      var timeout = firstTimeoutMs;
      for (var attempt = 0; attempt < attempts && results.length < servers.length && !socket.isClosed; ++attempt) {
        var sentThisAttempt = 0;
        for (final server in servers) {
          if (results.containsKey(server)) continue;
          final tx = Uint8List.fromList(List.generate(12, (_) => _random.nextInt(256)));
          pending[_key(tx, 0)] = _Pending(server, tx);
          final error = await _send(socket, buildRequest(tx, token), server);
          if (error == null) {
            sendErrors.remove(server);
            noRoute.remove(server);
            ++sentThisAttempt;
          } else if (error.failed) {
            // Retrying would close the socket again
            results[server] = StunResult(server, null, 'could not send to it: ${error.message}', error.noRoute);
          } else {
            sendErrors[server] = error.message;
            if (error.noRoute) noRoute.add(server);
          }
        }
        if (sentThisAttempt == 0) {
          // Let a rebind after a failed send finish before the next attempt
          await Future<void>.delayed(const Duration(milliseconds: 10));
          continue;
        }

        final waiting = allIn = Completer<void>();
        if (results.length < servers.length) {
          await Future.any([waiting.future, Future<void>.delayed(Duration(milliseconds: timeout))]);
        }
        timeout *= 2;
      }
    } finally {
      await sub.cancel();
      socket.untap();
    }

    return [
      for (final server in servers)
        results[server] ??
            (sendErrors.containsKey(server)
                ? StunResult(server, null, 'could not send to it: ${sendErrors[server]}', noRoute.contains(server))
                : StunResult(server, null, 'no reply after $attempts attempts'))
    ];
  }

  /// The NAT mapping the results show: eim, apdm, or unknown with fewer than two answers.
  static String classifyMapping(List<StunResult> results) {
    StunEndpoint? first;
    var answered = 0;
    var allSame = true;
    for (final result in results) {
      final mapped = result.mapped;
      if (mapped == null) continue;
      ++answered;
      if (first == null) {
        first = mapped;
      } else if (first != mapped) {
        allSame = false;
      }
    }
    if (answered < 2) return MAPPING_UNKNOWN;
    return allSame ? MAPPING_EIM : MAPPING_APDM;
  }

  // Why a send failed (null when sent), and whether it was for want of a route
  // [failed]: the OS refused it, so it would again
  static Future<({String message, bool noRoute, bool failed})?> _send(
      DirectUdp socket, Uint8List msg, StunEndpoint to) async {
    if (socket.addressType != to.address.type) {
      return (message: 'AddressFamilyNotSupported', noRoute: true, failed: true);
    }
    // After another server's failed send
    for (var i = 0; i < 20 && socket.isRebinding; ++i) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    if (socket.send(msg, to)) return null;
    // The error, if any, arrives in a microtask
    await Future<void>.delayed(Duration.zero);
    if (socket.sendFailedTo(to)) {
      return (message: socket.lastError ?? 'send failed', noRoute: _isNoRoute(socket.lastErrorCode), failed: true);
    }
    return (message: socket.isClosed ? 'the socket is closed' : 'not sent', noRoute: false, failed: false);
  }

  // ENETUNREACH, EHOSTUNREACH and EAFNOSUPPORT on Linux/Android, Apple and Windows
  static bool _isNoRoute(int? errno) => const {101, 113, 97, 51, 65, 47, 10051, 10065, 10047}.contains(errno);

  static String _key(Uint8List b, int offset) {
    final s = StringBuffer();
    for (var i = 0; i < 12; ++i) {
      s.write(b[offset + i].toRadixString(16).padLeft(2, '0'));
    }
    return s.toString();
  }

  static int _readU16(Uint8List b, int o) => (b[o] << 8) | b[o + 1];
  static int _readU32(Uint8List b, int o) => (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
  static void _writeU16(Uint8List b, int o, int v) {
    b[o] = v >> 8;
    b[o + 1] = v;
  }

  static void _writeU32(Uint8List b, int o, int v) {
    b[o] = v >> 24;
    b[o + 1] = v >> 16;
    b[o + 2] = v >> 8;
    b[o + 3] = v;
  }

  static int _crc32(Uint8List data, int length) {
    var crc = 0xFFFFFFFF;
    for (var i = 0; i < length; ++i) {
      crc ^= data[i];
      for (var k = 0; k < 8; ++k) {
        crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
      }
    }
    return ~crc & 0xFFFFFFFF;
  }
}

class _Pending {
  final StunEndpoint server;
  final Uint8List transactionId;
  _Pending(this.server, this.transactionId);
}
