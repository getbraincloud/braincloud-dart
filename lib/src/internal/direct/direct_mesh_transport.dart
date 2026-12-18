// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '/src/braincloud_client.dart';
import '/src/internal/operation_param.dart';
import '/src/internal/server_call.dart';
import '/src/internal/service_name.dart';
import '/src/internal/service_operation.dart';
import '/src/reason_codes.dart';
import '/src/server_callback.dart';
import 'direct_connector.dart';
import 'direct_packet.dart';
import 'direct_udp.dart';
import 'relay_reliable_channel.dart';
import 'stun_client.dart';

/// Mesh callbacks to RelayComms; RelayComms queues each until the mesh call returns.
abstract class DirectMeshListener {
  /// A system message in the relay's format: CONNECT (this player first, then each peer),
  /// DISCONNECT, MIGRATE_OWNER or END_MATCH.
  void onMeshSystem(String json);

  /// Game data from [netId], framed as from a relay: 2-byte length, RELAY byte, 8-byte header, data.
  void onMeshRelay(int netId, Uint8List packet);

  /// The connection cannot go on.
  void onMeshError(String message);
}

/// One other player, as DIRECT_STATUS reports it.
class DirectPeerStatus {
  static const String PUNCHING = 'punching';
  static const String REACHED = 'reached';
  static const String WAITING = 'waiting';
  static const String CONNECTED = 'connected';
  static const String QUIET = 'quiet';
  static const String LEFT = 'left';
  static const String LOST = 'lost';

  /// Silence before QUIET; LOST at 10s.
  static const int QUIET_AFTER_MS = 2000;

  final String cxId;
  final int netId;
  final String state;

  /// -1 until measured.
  final int roundTripMs;

  /// -1 unless connected.
  final int silentMs;

  const DirectPeerStatus(this.cxId, this.netId, this.state, this.roundTripMs, this.silentMs);
}

class _MeshPeer {
  final String cxId;
  final int netId;
  StunEndpoint? address;
  bool addressFromDatagram = false;
  int addressEpochCount = 0;
  int addressSequence = 0;
  bool connected = false;
  bool lost = false;
  // Sent DISCONNECT rather than going quiet
  bool leftGracefully = false;
  // Only a later epoch (a resume) brings it back
  int epochAtLoss = 0;
  int lostAtMs = 0;
  // Left at the same time as this player
  bool leftWithThisPlayer = false;
  int lastHeardMs = 0;
  int roundTripMs = -1;
  final RelayReliableChannel channel;
  late final bool Function(Uint8List) resend;
  final List<int> controlsSeen = [];
  // Came back from a resume (its or this player's): the owner is announced, not re-elected
  bool resumed;

  _MeshPeer(this.cxId, this.netId, this.channel, this.resumed);
}

class _Control {
  final Uint8List packet;
  final List<_MeshPeer> awaiting = [];
  final int firstSentMs;
  int lastSentMs;
  _Control(this.packet, this.firstSentMs) : lastSentMs = firstSentMs;
}

/// Stands in for the relay server in a direct-connected lobby: one UDP socket shared by all peers,
/// one RelayReliableChannel per peer, and the relay's system messages raised locally. A port of the
/// C# DirectMeshTransport.
class DirectMeshTransport {
  static const int RELAY = 2;
  static const int ACK = 3;
  static const int PING = 20;
  static const int PONG = 21;
  static const int DISCONNECT = 22;
  static const int END_MATCH = 23;
  static const int OWNER = 24;
  static const int CONTROL_ACK = 25;

  /// A connected peer silent this long is lost.
  static const int PEER_TIMEOUT_MS = 10000;

  /// A peer not connected this long after start is dropped.
  static const int CONNECT_TIMEOUT_MS = DirectConnector.CONNECTED_IDLE_MS;

  /// How long a lost peer can resume; its path is kept open meanwhile.
  static const int RESUME_WINDOW_MS = 60000;
  // Too short to be a packet, so peers drop it unread
  static final Uint8List _KEEP_MAPPING = Uint8List.fromList([0]);

  /// Resend interval for unacknowledged END_MATCH and OWNER.
  static const int CONTROL_RESEND_MS = 200;

  /// Stop resending END_MATCH and OWNER after this long.
  static const int CONTROL_GIVE_UP_MS = 5000;

  /// After leaving, listen this long for peers leaving at the same time.
  static const int LEAVE_LINGER_MS = 1000;

  /// After the match ends, repeats of END_MATCH are still acknowledged for this long.
  static const int END_MATCH_LINGER_MS = 1000;

  /// How many copies of DISCONNECT are sent.
  static const int DISCONNECT_COPIES = 3;

  /// Prefix of endMatch's error for a payload too big for one datagram.
  static const String END_MATCH_TOO_BIG = 'the END_MATCH payload is too big: ';

  /// The most packet bytes one datagram can carry.
  static const int MAX_PACKET_LENGTH = DirectPacket.MAX_DATAGRAM_LENGTH - DirectPacket.OVERHEAD;

  static const int _RELAY_HEADER_LENGTH = 9;
  static const int _LENGTH_PREFIX = 2;
  static const int _MAX_RECEIVES_PER_UPDATE = 256;
  static const int _MAX_CONTROLS_SEEN = 32;

  final BrainCloudClient? _clientRef;
  final DirectLobbyOwner _lobbyOwner;
  final void Function(ServerCall)? _send;
  final DirectMeshListener _listener;
  final DirectUdp _socket;
  final DirectSession _session;
  final String _lobbyId;
  final String? _myCxId;
  final int _myNetId;
  final int _keepAliveMs;
  final String? _version;
  final List<_MeshPeer> _peers = [];
  final Map<int, _MeshPeer> _peersByNetId = {};
  final List<_Control> _controls = [];
  String? _ownerCxId;
  int _nextControlId = 0;
  int _startMs = 0;
  int _lastPingMs = 0;
  int _lastKeepAliveMs = 0;
  int _lingerUntilMs = 0;
  bool _started = false;
  bool _closing = false;
  bool _closed = false;
  bool _keepForResume = false;
  final bool _resumed;
  bool _stoppedSent = false;
  int _lastKeepMappingMs = 0;
  bool _ownerElected = false;
  bool _endMatchSent = false;
  bool _matchEnded = false;
  bool _leaving = false;
  bool _lingerForLeavers = false;
  bool _ownershipConfirmed = true;
  bool _keepAliveRefused = false;
  bool _lastLossGraceful = false;
  String? _pendingEndMatchFrom;
  Object? _pendingEndMatch;

  /// [connection] from DirectConnector.takeConnection. [client] may be null in tests; [send] sends
  /// lobby calls (null uses the client).
  DirectMeshTransport(DirectConnection connection, String? myCxId, this._listener, BrainCloudClient? client,
      [void Function(ServerCall)? send])
      : _clientRef = client,
        _lobbyOwner = connection.lobbyOwner,
        _send = send ?? client?.sendRequest,
        _socket = connection.socket,
        _session = connection.session,
        _lobbyId = connection.lobbyId,
        _ownerCxId = connection.ownerCxId,
        _keepAliveMs = (connection.keepAliveRateSecs < 0 ? 0 : connection.keepAliveRateSecs) * 1000,
        _myCxId = myCxId,
        _myNetId = connection.session.netId,
        _version = client?.brainCloudClientVersion,
        _resumed = connection.resumed {
    final peers = List.of(connection.peers)..sort((a, b) => a.netId.compareTo(b.netId));
    for (final source in peers) {
      final peer = _MeshPeer(
          source.cxId,
          source.netId,
          RelayReliableChannel(loggingEnabled: () => _loggingEnabled, log: _log)..peerToPeer = true,
          connection.resumed)
        // Keep the address's provenance across the handover, so only a later datagram moves it
        ..address = source.address
        ..addressFromDatagram = source.addressFromDatagram
        ..addressEpochCount = source.addressEpochCount
        ..addressSequence = source.addressSequence;
      peer.resend = (packet) => _sendTo(peer, packet);
      _peers.add(peer);
      _peersByNetId[peer.netId] = peer;
      // New epoch, so peers take this player back
      if (connection.resumed) _session.restartSender(peer.netId);
    }
    // The owner may have changed while away
    if (connection.resumed) _ownerElected = true;
  }

  /// How often each peer is pinged, to keep the path open and measure the round trip.
  int pingIntervalMs = 1000;

  /// The longest round trip to a connected peer, in milliseconds, or -1 before any is measured.
  int get roundTripMs {
    var longest = -1;
    for (final peer in _peers) {
      if (peer.connected && !peer.lost && peer.roundTripMs > longest) longest = peer.roundTripMs;
    }
    return longest;
  }

  String? get ownerCxId => _ownerCxId;
  bool get isClosed => _closed;
  String get lobbyId => _lobbyId;

  /// Test hook: drops a datagram to a net id when it returns true.
  @visibleForTesting
  bool Function(int netId, Uint8List packet)? dropForTests;

  /// Test hook: keep-mapping interval in place of KEEP_MAPPING_MS.
  @visibleForTesting
  int keepMappingMsForTests = 0;

  bool get _isOwner => _ownerCxId == _myCxId;

  // brainCloud's lobby owner, which changes only when a member leaves the lobby
  bool get _isLobbyOwner => _lobbyOwner.cxId == _myCxId;

  bool get _loggingEnabled => _clientRef?.loggingEnabled ?? false;

  /// Last log line, even with logging off. Never has addresses.
  String? lastNote;

  void _log(String message) {
    lastNote = message;
    if (_loggingEnabled) _clientRef!.log('Direct mesh: $message');
  }

  /// Per-peer state for DIRECT_STATUS.
  List<DirectPeerStatus> peerStatuses(int nowMs) => [
        for (final peer in _peers)
          DirectPeerStatus(
              peer.cxId,
              peer.netId,
              peer.lost
                  ? (peer.leftGracefully ? DirectPeerStatus.LEFT : DirectPeerStatus.LOST)
                  : !peer.connected
                      ? DirectPeerStatus.WAITING
                      : (nowMs - peer.lastHeardMs > DirectPeerStatus.QUIET_AFTER_MS
                          ? DirectPeerStatus.QUIET
                          : DirectPeerStatus.CONNECTED),
              peer.roundTripMs,
              peer.connected && !peer.lost ? nowMs - peer.lastHeardMs : -1)
      ];

  /// Raises this player's CONNECT and pings every peer, so each connects as soon as it hears from this player.
  void start(int nowMs) {
    if (_started) return;
    _started = true;
    _startMs = nowMs;
    // A stale backlog would replay old moves and push the fresh channels ahead
    if (_resumed) _socket.clear();
    _lastPingMs = nowMs;
    _log('lobby $_lobbyId: net id $_myNetId, ${_peers.length} peer(s)');

    final connect = <String, dynamic>{
      OperationParam.relaySystemOp.value: ServiceOperation.relayConnect.value,
      OperationParam.relaySystemCxId.value: _myCxId,
      OperationParam.relaySystemOwnerCxId.value: _ownerCxId,
      OperationParam.relaySystemNetId.value: _myNetId,
      if (_version != null) OperationParam.relaySystemVersion.value: _version,
    };
    _addProfileId(connect, OperationParam.relaySystemProfileId.value, _myCxId);
    _addProfileId(connect, OperationParam.relaySystemOwnerId.value, _ownerCxId);
    _listener.onMeshSystem(jsonEncode(connect));

    _ping(nowMs);
    if (_keepAliveMs > 0 && (_isOwner || _isLobbyOwner)) _keepAlive(nowMs);
  }

  // ---- sending ----

  /// Sends one copy, with its own packet id, to each connected peer in [playerMask], and echoes it
  /// to this player if its own bit is set, as the relay does. Unconnected peers are skipped.
  void sendRelay(Uint8List data, int playerMask, bool reliable, bool ordered, int channel, int nowMs) {
    if (_closing) return;
    var flags = 0;
    if (reliable) flags |= 0x8000;
    if (ordered) flags |= 0x4000;
    flags |= (channel << 12) & 0x3000;
    final mask = encodePlayerMask(playerMask);
    final stream = (flags << 48) | mask;

    for (final peer in _peers) {
      if (((playerMask >> peer.netId) & 1) == 0 || !peer.connected || peer.lost) continue;
      final packetId = peer.channel.nextPacketId(stream);
      final packet = _relayPacket(flags | packetId, mask, data);
      _sendTo(peer, packet);
      if (reliable) {
        // Keyed by the header as sent (net id stamped), which the peer's ACK echoes
        peer.channel.trackReliable(_headerKey(packet), packet, channel, packetId, nowMs);
      }
    }

    if (((playerMask >> _myNetId) & 1) != 0) {
      _listener.onMeshRelay(_myNetId, _withLengthPrefix(_relayPacket(flags, mask, data)));
    }
  }

  /// A player mask for the relay header: net id n goes to bit 47 - n, leaving the low byte for the sender.
  static int encodePlayerMask(int playerMask) {
    var mask = 0;
    for (var i = 0; i < 40; ++i) {
      mask |= ((playerMask >> (40 - i - 1)) & 1) << i;
    }
    return (mask << 8) & 0x0000FFFFFFFFFF00;
  }

  static int _headerKey(Uint8List packet) => ByteData.sublistView(packet, 1, 9).getUint64(0);

  // RELAY byte, 8-byte header with this player's net id in the mask's low byte, then the data
  Uint8List _relayPacket(int flagsAndId, int mask, Uint8List data) {
    final packet = Uint8List(_RELAY_HEADER_LENGTH + data.length);
    packet[0] = RELAY;
    packet[1] = flagsAndId >> 8;
    packet[2] = flagsAndId;
    final stamped = (mask & 0x0000FFFFFFFFFF00) | _myNetId;
    for (var i = 0; i < 6; ++i) {
      packet[3 + i] = stamped >> (40 - 8 * i);
    }
    packet.setRange(_RELAY_HEADER_LENGTH, packet.length, data);
    return packet;
  }

  /// Owner only: sends END_MATCH to every peer until acknowledged, tells brainCloud the match
  /// stopped, and raises END_MATCH locally. Returns an error message, or null.
  String? endMatch(Map<String, dynamic>? payload, int nowMs) {
    if (_closing || _leaving) return 'the connection is closing';
    // Once: a second call in the same frame would raise END_MATCH again
    if (_endMatchSent || _matchEnded) return null;
    if (!_isOwner) return 'only the owner may end the match';
    final body = payload ?? <String, dynamic>{};
    final json = utf8.encode(jsonEncode(body));
    if (3 + json.length > MAX_PACKET_LENGTH) {
      return '$END_MATCH_TOO_BIG${json.length} bytes, at most ${MAX_PACKET_LENGTH - 3}';
    }
    // Unconnected peers too, as the relay ends it for everyone
    _sendControl(END_MATCH, Uint8List.fromList(json), nowMs, true);
    _endMatchSent = true;
    // Not if this player may be the one cut off
    if (_ownershipConfirmed && (!_everyPeerLost() || _lastLossGraceful)) _roomStopped();
    _raiseEndMatch(body, nowMs, false);
    return null;
  }

  // Returns a lobby that outlives its match to setup; brainCloud accepts it once, from any member
  void _roomStopped() {
    if (_keepAliveMs <= 0 || _stoppedSent) return;
    _stoppedSent = true;
    _postLobby(ServiceOperation.roomStopped, 'telling brainCloud the match stopped failed: ');
  }

  /// Tells every peer this player is leaving; close follows.
  void sendDisconnect() {
    // Not after END_MATCH: a DISCONNECT overtaking a lost END_MATCH would make peers elect a new owner
    if (_closing || _endMatchSent || _matchEnded) return;
    _leaving = true;
    for (final peer in _peers) {
      if (!peer.lost) _sendDisconnect(peer);
    }
    // Already the last one playing: report now, ahead of any LeaveLobby
    if (_started && _everyPeerLost()) _stopIfLastToLeave();
  }

  void _sendDisconnect(_MeshPeer peer) {
    for (var i = 0; i < DISCONNECT_COPIES; ++i) {
      _sendTo(peer, Uint8List.fromList([DISCONNECT]));
    }
  }

  void _ping(int nowMs) {
    final time = nowMs & 0xFFFFFFFF;
    final packet = Uint8List.fromList([PING, time >> 24, time >> 16, time >> 8, time]);
    for (final peer in _peers) {
      // Unconnected peers too: it tells them this player has connected, and keeps the path open
      if (!peer.lost) _sendTo(peer, packet);
    }
  }

  void _sendControl(int type, Uint8List body, int nowMs, [bool toUnconnected = false]) {
    final id = _nextControlId = (_nextControlId + 1) & 0xFFFF;
    final packet = Uint8List(3 + body.length)
      ..[0] = type
      ..[1] = id >> 8
      ..[2] = id
      ..setRange(3, 3 + body.length, body);
    final control = _Control(packet, nowMs);
    for (final peer in _peers) {
      if (peer.lost || (!peer.connected && !toUnconnected)) continue;
      control.awaiting.add(peer);
      _sendTo(peer, packet);
    }
    if (control.awaiting.isNotEmpty) _controls.add(control);
  }

  void _processControls(int nowMs) {
    for (var i = _controls.length - 1; i >= 0; --i) {
      final control = _controls[i];
      control.awaiting.removeWhere((p) => p.lost);
      if (control.awaiting.isEmpty || nowMs - control.firstSentMs > CONTROL_GIVE_UP_MS) {
        if (control.awaiting.isNotEmpty) {
          _log('gave up waiting for ${control.awaiting.length} peer(s) to acknowledge packet type ${control.packet[0]}');
        }
        _controls.removeAt(i);
        continue;
      }
      if (nowMs - control.lastSentMs < CONTROL_RESEND_MS) continue;
      control.lastSentMs = nowMs;
      for (final peer in control.awaiting) {
        _sendTo(peer, control.packet);
      }
    }
  }

  bool _sendTo(_MeshPeer peer, Uint8List packet) {
    final address = peer.address;
    if (_closed || address == null || packet.length > MAX_PACKET_LENGTH) return false;
    final Uint8List datagram;
    try {
      datagram = _session.senderFor(peer.netId).seal(packet, 0, packet.length);
    } on StateError {
      return false;
    }
    if (dropForTests != null && dropForTests!(peer.netId, packet)) return true;
    // A failed send is lost as UDP is anyway; a peer that stays unreachable times out
    return _socket.send(datagram, address);
  }

  void _keepAlive(int nowMs) {
    _lastKeepAliveMs = nowMs;
    _postLobby(ServiceOperation.roomKeepAlive, 'keeping the lobby alive failed: ', (reasonCode) {
      // The match was stopped, the lobby is gone, or this player left: further ones would be refused, and billed
      if (reasonCode == ReasonCodes.invalidRequest ||
          reasonCode == ReasonCodes.lobbyNotFound ||
          reasonCode == ReasonCodes.lobbyMemberNotFound) {
        _keepAliveRefused = true;
      }
    });
  }

  void _postLobby(ServiceOperation operation, String failureLog, [void Function(int)? onFailure]) {
    final send = _send;
    if (send == null) return;
    final callback = ServerCallback((_) {}, (status, reasonCode, error) {
      _log('$failureLog$status $reasonCode $error');
      onFailure?.call(reasonCode);
    });
    send(ServerCall(ServiceName.lobby, operation, {OperationParam.lobbyIdentifier.value: _lobbyId}, callback));
  }

  // ---- update ----

  /// Called every frame until close.
  void update(int nowMs) {
    if (!_started || _closing) return;
    _receive(nowMs);
    if (_closing) return;
    if (_socket.isDead) {
      for (final peer in List.of(_peers)) {
        _lose(peer, 'the UDP socket failed (${_socket.lastError})', false, nowMs);
      }
    }

    for (final peer in List.of(_peers)) {
      if (peer.lost) continue;
      if (peer.connected && nowMs - peer.lastHeardMs > PEER_TIMEOUT_MS) {
        _lose(peer, 'nothing heard for ${PEER_TIMEOUT_MS ~/ 1000} seconds', false, nowMs);
      } else if (!peer.connected && nowMs - _startMs > CONNECT_TIMEOUT_MS) {
        _lose(peer, 'it never connected', false, nowMs);
      } else if (peer.connected && !peer.channel.processResends(nowMs, peer.resend)) {
        _lose(peer,
            'a reliable packet went unacknowledged for ${RelayReliableChannel.RELIABLE_GIVE_UP_MS ~/ 1000} seconds',
            false, nowMs);
      }
    }

    if (nowMs - _lastPingMs >= pingIntervalMs) {
      _lastPingMs = nowMs;
      _ping(nowMs);
    }
    _processControls(nowMs);
    _keepLostMappings(nowMs);
    // brainCloud's lobby owner sends them too. None after leaving or stopping: refused, and billed.
    if (_keepAliveMs > 0 &&
        (_isOwner || _isLobbyOwner) &&
        !_matchEnded &&
        !_keepAliveRefused &&
        !_leaving &&
        !_stoppedSent &&
        nowMs - _lastKeepAliveMs >= _keepAliveMs) {
      _keepAlive(nowMs);
    }
  }

  // Routers can drop an idle UDP mapping in ~30s: keep the path to lost peers open while they can resume
  void _keepLostMappings(int nowMs) {
    final interval = keepMappingMsForTests > 0 ? keepMappingMsForTests : DirectConnector.KEEP_MAPPING_MS;
    if (_matchEnded || nowMs - _lastKeepMappingMs < interval) return;
    _lastKeepMappingMs = nowMs;
    for (final peer in _peers) {
      if (peer.lost && peer.connected && nowMs - peer.lostAtMs < RESUME_WINDOW_MS) {
        sendKeepMapping(_socket, peer.address);
      }
    }
  }

  static void sendKeepMapping(DirectUdp socket, StunEndpoint? to) {
    if (to != null) socket.send(_KEEP_MAPPING, to);
  }

  bool _everyPeerLost() => _peers.every((p) => p.lost);

  /// Retries peers lost to silence (not ones that left) in a new epoch. False if there's none or the match ended.
  bool resume(int nowMs) {
    if (!_started || _closing || _endMatchSent || _matchEnded || _socket.isDead) return false;
    var any = false;
    for (final peer in _peers) {
      // A quiet peer may already have dropped this player: drop it too, then retry
      if (!peer.lost && peer.connected && nowMs - peer.lastHeardMs > DirectPeerStatus.QUIET_AFTER_MS) {
        _lose(peer, 'resuming after ${nowMs - peer.lastHeardMs} ms of silence', false, nowMs);
      }
      if (!peer.lost || peer.leftGracefully || peer.address == null) continue;
      _session.restartSender(peer.netId);
      _resume(peer);
      any = true;
    }
    if (!any) return false;
    // Fresh connect window; re-agree the owner as peers return
    _startMs = nowMs;
    _ownerElected = true;
    _ping(nowMs);
    return true;
  }

  /// True if updateClosing must still run to finish delivering END_MATCH; otherwise the socket is closed.
  bool close(int nowMs, [bool keepForResume = false]) {
    _keepForResume = keepForResume;
    if (_closed) return false;
    // The last player leaving reports the room stopped, but only if the last peer said it was leaving
    if (!_closing && _started) {
      if (_everyPeerLost()) {
        _stopIfLastToLeave();
      } else if (_leaving && _keepAliveMs > 0 && !_stoppedSent) {
        // Others may be leaving now: listen briefly so the last reports
        _lingerForLeavers = true;
        if (nowMs + LEAVE_LINGER_MS - _lingerUntilMs > 0) _lingerUntilMs = nowMs + LEAVE_LINGER_MS;
      }
    }
    _closing = true;
    if (_controls.isEmpty && nowMs - _lingerUntilMs >= 0) {
      _closeSocket();
      return false;
    }
    return true;
  }

  /// After close returns true: resends END_MATCH until acknowledged. False once closed.
  bool updateClosing(int nowMs) {
    if (_closed) return false;
    _receive(nowMs);
    _processControls(nowMs);
    if (_controls.isEmpty && nowMs - _lingerUntilMs >= 0) {
      _closeSocket();
      return false;
    }
    return true;
  }

  /// Closes the socket at once, whatever is still being delivered.
  void closeNow() {
    _closing = true;
    _keepForResume = false;
    _closeSocket();
  }

  /// Left mid-match with close(keepForResume): socket, keys and peers for a resumed mesh.
  DirectConnection? resumeTicket;

  void _closeSocket() {
    if (_closed) return;
    _closed = true;
    _controls.clear();
    // Not once ROOM_STOPPED is sent: the server has ended the match
    if (_keepForResume && _started && !_matchEnded && !_endMatchSent && !_stoppedSent) {
      final peers = [
        for (final peer in _peers)
          DirectPeer(peer.cxId, peer.netId)
            ..address = peer.address
            ..restoreAddressProvenance(peer.addressFromDatagram, peer.addressEpochCount, peer.addressSequence)
      ];
      // An owner that leaves hands over to whoever the others elect, so it returns as a player
      final owner = _isOwner ? (_successorCxId() ?? _ownerCxId) : _ownerCxId;
      resumeTicket = DirectConnection(_lobbyId, _socket, _session, owner, peers, _keepAliveMs ~/ 1000)..resumed = true;
      _log('kept for resuming the match');
      return;
    }
    _session.clear();
    _socket.close();
  }

  // ---- receiving ----

  void _receive(int nowMs) {
    for (var i = 0; i < _MAX_RECEIVES_PER_UPDATE && !_closed; ++i) {
      final d = _socket.receive();
      if (d == null) return;
      _handle(d.data, StunEndpoint(d.address, d.port), nowMs);
    }
  }

  void _handle(Uint8List datagram, StunEndpoint from, int nowMs) {
    // Oversized or too short for a packet: dropped before any key is used
    if (datagram.length > DirectPacket.MAX_DATAGRAM_LENGTH || datagram.length <= DirectPacket.OVERHEAD) return;
    final header = DirectPacket.tryReadHeader(datagram, datagram.length);
    if (header == null || header.receiver != _myNetId) return;
    final peer = _peersByNetId[header.sender];
    if (peer == null) return;
    final epochCount = DirectPacket.epochCount(header.epoch);
    // Lost peers come back only from a later epoch, not a delayed datagram
    if (peer.lost && (_closing || _matchEnded || epochCount <= peer.epochAtLoss)) return;
    final packet = _session.receiverFor(header.sender).open(datagram, datagram.length);
    if (packet == null || packet.isEmpty) return;

    // Only a packet of a known type and the right length changes anything
    final type = packet[0];
    if (!_wellFormed(type, packet.length)) return;

    // Later epoch from a connected peer: it resumed before it was lost here
    final restarted = !peer.lost &&
        peer.connected &&
        !_closing &&
        !_matchEnded &&
        peer.addressFromDatagram &&
        epochCount > peer.addressEpochCount;
    if (peer.lost || restarted) {
      if (type == DISCONNECT) return;
      _resume(peer);
    }

    // Authentic and not a repeat: send to this address from now on, unless a later datagram came from elsewhere
    _moveAddress(peer, from, header.epoch, header.sequence);
    peer.lastHeardMs = nowMs;

    if (_closing || _matchEnded) {
      // Only finishing END_MATCH: acknowledgements of it, and repeats of one received
      if (type == CONTROL_ACK) {
        _onControlAck(peer, packet);
      } else if (type == END_MATCH) {
        _acknowledge(peer, packet);
      } else if (type == DISCONNECT && _lingerForLeavers && !_stoppedSent) {
        _onLeftTogether(peer, nowMs);
      }
      return;
    }

    switch (type) {
      case DirectConnector.PUNCH:
        // The peer's punches may still be arriving: answer as the attempt did
        packet[0] = DirectConnector.PUNCH_ACK;
        _sendTo(peer, packet);
        return;
      case DirectConnector.PUNCH_ACK:
        return;
      case DISCONNECT:
        _lose(peer, peer.connected ? 'it left' : 'it left before connecting', true, nowMs);
        return;
    }

    // Anything else means it has taken the connection over too
    if (!peer.connected) _connect(peer, nowMs);

    switch (type) {
      case RELAY:
        _onRelay(peer, packet, nowMs);
        break;
      case ACK:
        peer.channel.acknowledge(_headerKey(packet));
        break;
      case PING:
        packet[0] = PONG;
        _sendTo(peer, packet);
        break;
      case PONG:
        final sent = (packet[1] << 24) | (packet[2] << 16) | (packet[3] << 8) | packet[4];
        final roundTrip = ((nowMs & 0xFFFFFFFF) - sent) & 0xFFFFFFFF;
        if (roundTrip <= PEER_TIMEOUT_MS) peer.roundTripMs = roundTrip;
        break;
      case END_MATCH:
        _onEndMatch(peer, packet);
        break;
      case OWNER:
        _onOwner(peer, packet);
        break;
      case CONTROL_ACK:
        _onControlAck(peer, packet);
        break;
    }
  }

  // Whether an opened packet has a known type and that type's length
  static bool _wellFormed(int type, int length) {
    switch (type) {
      case DirectConnector.PUNCH:
      case DirectConnector.PUNCH_ACK:
      case PING:
      case PONG:
        return length == 5;
      case RELAY:
        return length >= _RELAY_HEADER_LENGTH;
      case ACK:
        return length == _RELAY_HEADER_LENGTH;
      case DISCONNECT:
        return length == 1;
      case END_MATCH:
        return length >= 3;
      case OWNER:
        return length == 4;
      case CONTROL_ACK:
        return length == 3;
      default:
        // Unknown type, e.g. from a newer version: ignored
        return false;
    }
  }

  // Moves an address only for a datagram later (by epoch, then sequence) than the current address's
  static void _moveAddress(_MeshPeer peer, StunEndpoint from, Uint8List epoch, int sequence) {
    final count = DirectPacket.epochCount(epoch);
    if (peer.addressFromDatagram &&
        (count < peer.addressEpochCount ||
            (count == peer.addressEpochCount && !DirectPacket.sequenceAfter(sequence, peer.addressSequence)))) {
      return;
    }
    peer.address = from;
    peer.addressFromDatagram = true;
    peer.addressEpochCount = count;
    peer.addressSequence = sequence;
  }

  /// Test hook: where this player sends to [netId].
  @visibleForTesting
  StunEndpoint? peerAddressForTests(int netId) => _peersByNetId[netId]?.address;

  // Fresh channel and control ids; _connect raises CONNECT again
  void _resume(_MeshPeer peer) {
    _log('net id ${peer.netId} resumed');
    peer.lost = false;
    peer.connected = false;
    peer.leftGracefully = false;
    peer.leftWithThisPlayer = false;
    peer.roundTripMs = -1;
    peer.controlsSeen.clear();
    peer.channel.reset();
    peer.resumed = true;
  }

  void _connect(_MeshPeer peer, int nowMs) {
    peer.connected = true;
    peer.lastHeardMs = nowMs;
    _log('net id ${peer.netId} connected');
    final connect = <String, dynamic>{
      OperationParam.relaySystemOp.value: ServiceOperation.relayConnect.value,
      OperationParam.relaySystemCxId.value: peer.cxId,
      OperationParam.relaySystemOwnerCxId.value: _ownerCxId,
      OperationParam.relaySystemNetId.value: peer.netId,
    };
    _addProfileId(connect, OperationParam.relaySystemProfileId.value, peer.cxId);
    _addProfileId(connect, OperationParam.relaySystemOwnerId.value, _ownerCxId);
    _listener.onMeshSystem(jsonEncode(connect));

    // The elected owner is the lowest connected net id; re-electing here keeps every player on the same one.
    // A returning player doesn't take ownership back: the owner announces itself instead.
    if (peer.resumed) {
      if (_isOwner) _sendControl(OWNER, Uint8List.fromList([_myNetId]), nowMs);
    } else if (_ownerElected && _electedCxId() != _ownerCxId) {
      _electOwner(nowMs);
    }
  }

  void _onRelay(_MeshPeer peer, Uint8List packet, int nowMs) {
    // The low byte of the mask names the sender, and must be the peer whose key opened it
    if (packet[8] != peer.netId) return;
    // Only what is addressed to this player, as the relay delivers
    var mask = 0;
    for (var i = 3; i < _RELAY_HEADER_LENGTH; ++i) {
      mask = (mask << 8) | packet[i];
    }
    if (((mask >> (47 - _myNetId)) & 1) == 0) return;

    final flags = (packet[1] << 8) | packet[2];
    if ((flags & 0x8000) != 0) {
      // Always, even for a repeat: an earlier ACK may have been lost
      final ack = Uint8List.fromList(packet.sublist(0, _RELAY_HEADER_LENGTH))..[0] = ACK;
      _sendTo(peer, ack);
    }
    if (peer.channel.receive(_withLengthPrefix(packet), _listener.onMeshRelay) == ReceiveOutcome.tooManyOutOfOrder) {
      // Tell it, so it stops sending to this player
      _sendDisconnect(peer);
      _lose(peer, 'too many packets arrived out of order', false, nowMs);
    }
  }

  void _onEndMatch(_MeshPeer peer, Uint8List packet) {
    if (!_acknowledge(peer, packet)) return;
    Object? payload;
    try {
      payload = jsonDecode(utf8.decode(packet.sublist(3)));
    } catch (_) {
      // As the relay: a bad payload still ends the match, with empty data
      payload = <String, dynamic>{};
    }
    if (peer.cxId != _ownerCxId) {
      // Only the owner may end the match. But the successor may have lost the owner before this
      // player did: hold its END_MATCH until this player elects it.
      if (peer.cxId == _successorCxId()) {
        _log('holding END_MATCH from net id ${peer.netId} until it is the owner here too');
        _pendingEndMatchFrom = peer.cxId;
        _pendingEndMatch = payload;
      } else {
        _log('ignored END_MATCH from net id ${peer.netId}, which is not the owner');
      }
      return;
    }
    _raiseEndMatch(payload, peer.lastHeardMs, true);
  }

  // [fromPeer]: received from the owner, not raised by this player
  void _raiseEndMatch(Object? payload, int nowMs, bool fromPeer) {
    _matchEnded = true;
    // brainCloud's lobby owner reports it too, in case brainCloud no longer counts the ending owner a member
    if (fromPeer && _isLobbyOwner) _roomStopped();
    // Keep acknowledging repeats for a while, in case an acknowledgement was lost
    _lingerUntilMs = nowMs + END_MATCH_LINGER_MS;
    _listener.onMeshSystem(jsonEncode({
      OperationParam.relaySystemOp.value: ServiceOperation.relayEndMatch.value,
      OperationParam.relaySystemData.value: payload,
    }));
  }

  void _onOwner(_MeshPeer peer, Uint8List packet) {
    if (!_acknowledge(peer, packet)) return;
    // A peer may only name itself, and only as this player's own election would pick it once the owner is lost
    if (packet[3] != peer.netId) return;
    final owner = _peerFor(_ownerCxId);
    if (peer.resumed && _resumedOwnerClaim(owner, peer)) {
      // Once per resume: ownership may have moved while apart
      peer.resumed = false;
      _setOwner(peer.cxId);
      return;
    }
    if (owner == null || !owner.lost || _electedCxId() != peer.cxId) {
      _log('ignored OWNER from net id ${peer.netId}');
      return;
    }
    _setOwner(peer.cxId);
  }

  // After a resume, a peer's claim wins if this player's owner isn't reachable, or both sides kept
  // an owner while apart and the claimant has the lower net id
  bool _resumedOwnerClaim(_MeshPeer? owner, _MeshPeer claimant) {
    if (owner == claimant) return true;
    if (_isOwner) return claimant.netId < _myNetId;
    if (owner == null || owner.lost || !owner.connected) return true;
    return claimant.netId < owner.netId;
  }

  void _onControlAck(_MeshPeer peer, Uint8List packet) {
    for (final control in _controls) {
      if (control.packet[1] == packet[1] && control.packet[2] == packet[2]) control.awaiting.remove(peer);
    }
  }

  // Acknowledges a control packet; true the first time it is seen, false for a repeat
  bool _acknowledge(_MeshPeer peer, Uint8List packet) {
    _sendTo(peer, Uint8List.fromList([CONTROL_ACK, packet[1], packet[2]]));
    final id = (packet[1] << 8) | packet[2];
    if (peer.controlsSeen.contains(id)) return false;
    peer.controlsSeen.add(id);
    if (peer.controlsSeen.length > _MAX_CONTROLS_SEEN) peer.controlsSeen.removeAt(0);
    return true;
  }

  // ---- peers and owner ----

  // Reports the match stopped once every peer is gone and the last said it was leaving.
  // Of players leaving together, only the lowest net id reports it.
  void _stopIfLastToLeave() {
    if (!_everyPeerLost() || !_lastLossGraceful) return;
    for (final peer in _peers) {
      if (peer.leftWithThisPlayer && peer.netId < _myNetId) return;
    }
    _roomStopped();
  }

  // A peer's DISCONNECT while this player, having left too, waits for peers leaving with it
  void _onLeftTogether(_MeshPeer peer, int nowMs) {
    peer.lost = true;
    peer.leftGracefully = true;
    peer.epochAtLoss = peer.addressEpochCount;
    peer.leftWithThisPlayer = true;
    _lastLossGraceful = true;
    if (!_everyPeerLost()) return;
    _stopIfLastToLeave();
    _lingerUntilMs = nowMs;
  }

  // [graceful]: the peer said it was leaving, rather than going quiet
  void _lose(_MeshPeer peer, String reason, bool graceful, int nowMs) {
    if (peer.lost) return;
    peer.lost = true;
    peer.leftGracefully = graceful;
    peer.epochAtLoss = peer.addressEpochCount;
    peer.lostAtMs = nowMs;
    if (graceful && _leaving) peer.leftWithThisPlayer = true;
    _lastLossGraceful = graceful;
    _log('lost net id ${peer.netId}: $reason');
    peer.channel.reset();
    if (peer.connected) {
      final disconnect = <String, dynamic>{
        OperationParam.relaySystemOp.value: ServiceOperation.relayDisconnect.value,
        OperationParam.relaySystemCxId.value: peer.cxId,
      };
      _addProfileId(disconnect, OperationParam.relaySystemProfileId.value, peer.cxId);
      _listener.onMeshSystem(jsonEncode(disconnect));
    }
    if (peer.cxId == _ownerCxId) {
      // Certain if the owner left; if it went quiet, this player's own path may have failed
      _ownershipConfirmed = graceful;
      _electOwner(nowMs);
    }
  }

  // Elects the connected member with the lowest net id; every player computes the same result
  void _electOwner(int nowMs) {
    _ownerElected = true;
    _setOwner(_electedCxId());
    if (_pendingEndMatchFrom != null) {
      // The successor ended the match before this player lost the old owner
      final from = _pendingEndMatchFrom, payload = _pendingEndMatch;
      _pendingEndMatchFrom = null;
      _pendingEndMatch = null;
      if (from == _ownerCxId) {
        _raiseEndMatch(payload, nowMs, true);
        return;
      }
    }
    if (_isOwner) {
      _sendControl(OWNER, Uint8List.fromList([_myNetId]), nowMs);
      // Starts on the next update
      if (_keepAliveMs > 0) _lastKeepAliveMs = nowMs - _keepAliveMs;
    }
  }

  String? _electedCxId() => _lowestCxId(null);

  // Who _electedCxId would pick if the current owner were lost now
  String? _successorCxId() => _lowestCxId(_ownerCxId);

  String? _lowestCxId(String? except) {
    var lowest = _myCxId == except ? 1 << 30 : _myNetId;
    String? owner = _myCxId == except ? null : _myCxId;
    for (final peer in _peers) {
      // A peer that has not taken the connection over yet cannot act as owner
      if (peer.connected && !peer.lost && peer.netId < lowest && peer.cxId != except) {
        lowest = peer.netId;
        owner = peer.cxId;
      }
    }
    return owner;
  }

  _MeshPeer? _peerFor(String? cxId) {
    for (final peer in _peers) {
      if (peer.cxId == cxId) return peer;
    }
    return null;
  }

  // The profile id inside an RTT connection id (appId:profileId:connection), as the relay adds it
  static void _addProfileId(Map<String, dynamic> message, String key, String? cxId) {
    final parts = cxId?.split(':') ?? const [];
    if (parts.length == 3) message[key] = parts[1];
  }

  void _setOwner(String? cxId) {
    if (cxId == _ownerCxId) return;
    _ownerCxId = cxId;
    _log('the owner is now $cxId');
    final migrate = <String, dynamic>{
      OperationParam.relaySystemOp.value: ServiceOperation.relayMigrateOwner.value,
      OperationParam.relaySystemCxId.value: cxId,
    };
    _addProfileId(migrate, OperationParam.relaySystemProfileId.value, cxId);
    _listener.onMeshSystem(jsonEncode(migrate));
  }

  static Uint8List _withLengthPrefix(Uint8List packet) {
    final length = _LENGTH_PREFIX + packet.length;
    return Uint8List(length)
      ..[0] = length >> 8
      ..[1] = length
      ..setRange(_LENGTH_PREFIX, length, packet);
  }
}
