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
/// Dart closes a socket on any send error, where C# keeps it. This rebinds the same port, which keeps
/// the NAT mapping, or a new one if that's taken; a failing address is backed off so it doesn't rebind
/// every frame. [isDead] only when no port can be bound for [REBIND_GIVE_UP_MS].
class DirectUdp {
  /// Most datagrams held between reads; older ones are dropped, as a full OS buffer would.
  static const int MAX_QUEUED = 1024;

  /// Sends to an address skipped after it fails, doubling while it keeps failing.
  static const int BACKOFF_MIN_MS = 50;
  static const int BACKOFF_MAX_MS = 1000;

  /// Rebind retries before the socket is given up as dead: as long as a lost peer can resume.
  static const int REBIND_GIVE_UP_MS = 60000;
  static const int REBIND_RETRY_MAX_MS = 1000;

  final InternetAddress _host;
  RawDatagramSocket _socket;
  int _port;
  final Queue<Datagram> _queue = Queue();
  StreamController<Datagram>? _tap;
  bool _closed = false;
  bool _dead = false;
  bool _rebinding = false;
  final Stopwatch _clock = Stopwatch()..start();
  final Set<StunEndpoint> _failedTo = {};
  // Per address: [skip sends until ms, current backoff ms]
  final Map<StunEndpoint, List<int>> _backoff = {};
  // Sends that returned 0, until their error arrives or doesn't
  final List<StunEndpoint> _unconfirmed = [];

  /// Test hooks: replaces the OS bind, and the give-up time.
  @visibleForTesting
  Future<RawDatagramSocket> Function(InternetAddress host, int port)? bindForTests;
  @visibleForTesting
  int rebindGiveUpMsForTests = 0;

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
        if (_unconfirmed.isNotEmpty) _failed(_unconfirmed.removeAt(0));
      },
    );
  }

  void _failed(StunEndpoint to) {
    _failedTo.add(to);
    final prev = _backoff[to];
    final delay = prev == null ? BACKOFF_MIN_MS : (prev[1] * 2).clamp(BACKOFF_MIN_MS, BACKOFF_MAX_MS);
    _backoff[to] = [_clock.elapsedMilliseconds + delay, delay];
  }

  void _rebind() async {
    _rebinding = true;
    final giveUpMs = rebindGiveUpMsForTests > 0 ? rebindGiveUpMsForTests : REBIND_GIVE_UP_MS;
    final startMs = _clock.elapsedMilliseconds;
    var retryMs = BACKOFF_MIN_MS;
    Object? error;
    while (!_closed) {
      // The same port keeps the NAT mapping; a new one still reaches peers, which follow a moved address
      for (final port in _port == 0 ? [0] : [_port, 0]) {
        try {
          final socket = await (bindForTests ?? RawDatagramSocket.bind)(_host, port);
          if (_closed) {
            socket.close();
            return;
          }
          _socket = socket;
          _port = socket.port;
          ++rebinds;
          _rebinding = false;
          _listen(socket);
          return;
        } catch (e) {
          error = e;
        }
      }
      if (_clock.elapsedMilliseconds - startMs >= giveUpMs) break;
      await Future<void>.delayed(Duration(milliseconds: retryMs));
      retryMs = (retryMs * 2).clamp(BACKOFF_MIN_MS, REBIND_RETRY_MAX_MS);
    }
    _die('could not reopen it: ${error == null ? 'closed' : describeError(error)}');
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

  /// Whether sends to [to] are skipped after recent failures.
  bool isBackingOff(StunEndpoint to) {
    final b = _backoff[to];
    return b != null && _clock.elapsedMilliseconds < b[0];
  }

  /// False when not sent: closed, being rebound, backing off [to], or the send failed (see [sendFailedTo]).
  bool send(Uint8List datagram, StunEndpoint to) {
    if (_closed || _rebinding || isBackingOff(to)) return false;
    int sent;
    try {
      sent = _socket.send(datagram, to.address, to.port);
    } catch (e) {
      lastError = describeError(e);
      return false;
    }
    if (sent > 0) {
      _backoff.remove(to);
      return true;
    }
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
