// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'stun_client.dart';

/// A direct connect attempt's UDP socket. Dart sockets deliver through a single-subscription stream,
/// and cancelling it closes the socket, so this listens once and queues what arrives for whichever
/// part owns the socket: the connector while punching, then the mesh that takes it over.
class DirectUdp {
  /// Most datagrams held between reads; older ones are dropped, as a full OS buffer would.
  static const int MAX_QUEUED = 1024;

  final RawDatagramSocket _socket;
  final Queue<Datagram> _queue = Queue();
  StreamController<Datagram>? _tap;
  bool _closed = false;

  DirectUdp._(this._socket) {
    _socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      for (Datagram? d = _socket.receive(); d != null; d = _socket.receive()) {
        _tap?.add(d);
        if (_queue.length >= MAX_QUEUED) _queue.removeFirst();
        _queue.add(d);
      }
    }, onError: (_) {
      // e.g. an ICMP "unreachable" for an earlier send; the socket stays usable
    });
  }

  /// An IPv4 socket on any address and a free port.
  static Future<DirectUdp> bind() async => DirectUdp._(await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0));

  int get port => _socket.port;
  bool get isClosed => _closed;

  /// The socket, for a STUN probe made from it.
  RawDatagramSocket get socket => _socket;

  /// A copy of every datagram from now until [untap], for a STUN probe made from this socket.
  Stream<Datagram> tap() {
    _tap?.close();
    final tap = StreamController<Datagram>(sync: true);
    _tap = tap;
    return tap.stream;
  }

  void untap() {
    _tap?.close();
    _tap = null;
  }

  /// The next datagram received, or null.
  Datagram? receive() => _queue.isEmpty ? null : _queue.removeFirst();

  /// Drops everything received so far.
  void clear() => _queue.clear();

  /// False when the send failed, as to an address this network cannot route to.
  bool send(Uint8List datagram, StunEndpoint to) {
    if (_closed) return false;
    try {
      return _socket.send(datagram, to.address, to.port) > 0;
    } catch (_) {
      return false;
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    untap();
    _queue.clear();
    _socket.close();
  }
}
