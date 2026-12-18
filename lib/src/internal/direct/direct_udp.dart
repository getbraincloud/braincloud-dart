// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'stun_client.dart';

/// A direct connect attempt's UDP socket. Dart sockets deliver through a single-subscription stream,
/// and cancelling it closes the socket, so this listens once and queues what arrives for whichever
/// part owns the socket: the connector while punching, then the mesh that takes it over.
///
/// Dart closes a socket on any send error. This rebinds the same port, which keeps
/// the NAT mapping, and is [isDead] when that fails or keeps happening.
class DirectUdp {
  /// Most datagrams held between reads; older ones are dropped, as a full OS buffer would.
  static const int MAX_QUEUED = 1024;

  /// Most rebinds in [REBIND_WINDOW_MS] before the socket is given up as dead.
  static const int MAX_REBINDS = 20;
  static const int REBIND_WINDOW_MS = 10000;

  final InternetAddress _host;
  RawDatagramSocket _socket;
  final int _port;
  final Queue<Datagram> _queue = Queue();
  StreamController<Datagram>? _tap;
  bool _closed = false;
  bool _dead = false;
  bool _rebinding = false;
  final Queue<int> _rebindTimesMs = Queue();
  final Set<StunEndpoint> _failedTo = {};
  // Sends that returned 0, until their error arrives or doesn't
  final List<StunEndpoint> _unconfirmed = [];

  /// The last socket error, without addresses: Dart's SocketException text has the local one.
  String? lastError;
  int? lastErrorCode;

  /// Times the socket was rebound after a failed send.
  int rebinds = 0;

  DirectUdp._(this._host, this._socket) : _port = _socket.port {
    _listen(_socket);
  }

  /// An IPv4 socket on [host] (any address by default) and a free port.
  static Future<DirectUdp> bind([InternetAddress? host]) async {
    final h = host ?? InternetAddress.anyIPv4;
    return DirectUdp._(h, await RawDatagramSocket.bind(h, 0));
  }

  void _listen(RawDatagramSocket socket) {
    socket.listen(
      (event) {
        if (!identical(socket, _socket)) return;
        if (event == RawSocketEvent.read) {
          for (
            Datagram? d = socket.receive();
            d != null;
            d = socket.receive()
          ) {
            _tap?.add(d);
            if (_queue.length >= MAX_QUEUED) _queue.removeFirst();
            _queue.add(d);
          }
        } else if (event == RawSocketEvent.closed && !_closed) {
          _rebind();
        }
      },
      onError: (Object e) {
        if (!identical(socket, _socket)) return;
        // Dart closes the socket after this; sends wait for the rebind
        _rebinding = true;
        lastError = describeError(e);
        lastErrorCode = errorCode(e);
        if (_unconfirmed.isNotEmpty) _failedTo.add(_unconfirmed.removeAt(0));
      },
    );
  }

  void _rebind() async {
    _rebinding = true;
    final now = DateTime.now().millisecondsSinceEpoch;
    while (_rebindTimesMs.isNotEmpty &&
        now - _rebindTimesMs.first > REBIND_WINDOW_MS) {
      _rebindTimesMs.removeFirst();
    }
    if (_rebindTimesMs.length >= MAX_REBINDS) {
      _die(
        'it failed ${_rebindTimesMs.length} times in ${REBIND_WINDOW_MS ~/ 1000} seconds',
      );
      return;
    }
    _rebindTimesMs.add(now);
    try {
      final socket = await RawDatagramSocket.bind(_host, _port);
      if (_closed) {
        socket.close();
        return;
      }
      _socket = socket;
      ++rebinds;
      _rebinding = false;
      _listen(socket);
    } catch (e) {
      _die('could not reopen it: ${describeError(e)}');
    }
  }

  void _die(String why) {
    if (_closed) return;
    lastError = lastError != null ? '$lastError; $why' : why;
    _dead = true;
    close();
  }

  int get port => _port;

  /// Closed, by [close] or because it died.
  bool get isClosed => _closed;

  /// Closed by the network rather than by [close]: the attempt or match can't use it any more.
  bool get isDead => _dead;

  /// Between a failed send and the socket reopening; sends return false meanwhile.
  bool get isRebinding => _rebinding && !_closed;

  InternetAddressType get addressType => _socket.address.type;

  /// Whether a send to [to] failed, as to another network's local address.
  bool sendFailedTo(StunEndpoint to) => _failedTo.contains(to);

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

  /// False when not sent: closed, being rebound, or the send failed (see [sendFailedTo]).
  bool send(Uint8List datagram, StunEndpoint to) {
    if (_closed || _rebinding) return false;
    int sent;
    try {
      sent = _socket.send(datagram, to.address, to.port);
    } catch (e) {
      lastError = describeError(e);
      return false;
    }
    if (sent > 0) return true;
    // 0 is also a full buffer. An error comes in a microtask Dart queued before this one.
    _unconfirmed.add(to);
    scheduleMicrotask(() => _unconfirmed.remove(to));
    return false;
  }

  /// As if a rebind had failed.
  @visibleForTesting
  void killForTests() => _die('killed for a test');

  void close() {
    if (_closed) return;
    _closed = true;
    untap();
    _queue.clear();
    _socket.close();
  }

  /// An error's message and code, without the addresses Dart's SocketException text carries.
  static String describeError(Object e) {
    final OSError? os = e is SocketException
        ? e.osError
        : (e is OSError ? e : null);
    if (os != null)
      return '${os.message.isNotEmpty ? os.message : 'error'} (${os.errorCode})';
    if (e is SocketException) return e.message;
    return e.runtimeType.toString();
  }

  /// The OS error code in an error, if any.
  static int? errorCode(Object e) => e is SocketException
      ? e.osError?.errorCode
      : (e is OSError ? e.errorCode : null);
}
