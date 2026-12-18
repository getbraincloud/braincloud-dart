// Copyright 2026 bitHeads, Inc. All Rights Reserved.
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '/src/internal/braincloud_websocket.dart';
import '/src/internal/direct/direct_connector.dart';
import '/src/internal/direct/direct_mesh_transport.dart';
import '/src/internal/server_call.dart';
import '/src/braincloud_client.dart';
import '/src/braincloud_relay.dart';
import '/src/reason_codes.dart';
import '/src/server_callback.dart';

// monotonic; midnight, DST and device clock changes can't skew it
final Stopwatch _clock = Stopwatch()..start();

/// ******************************************************************************************
/// ******************************************************************************************
/// **    This is the main version of relay comms.                                          **
/// **    When building for Web the alternate version will be uses instead of this one.     **
/// **    Any changes made here must be also done int the web version.                      **
/// ******************************************************************************************
/// ******************************************************************************************

const bool kIsWeb = bool.fromEnvironment('dart.library.js_util');

class RelayComms implements DirectMeshListener {
  final BrainCloudClient _clientRef;

  // Direct connect: the running mesh, one still delivering END_MATCH, and a left match kept to resume
  DirectMeshTransport? _mesh;
  DirectMeshTransport? _closingMesh;
  DirectConnection? _resumeTicket;
  int _resumeTicketAtMs = 0;
  int _resumeKeepMappingMs = 0;

  /// How long a left direct match stays resumable.
  static const int DIRECT_RESUME_WINDOW_MS = DirectMeshTransport.RESUME_WINDOW_MS;

  /// Test hook: replaces DirectConnector as the source for connect(direct).
  @visibleForTesting
  DirectConnection? Function(String lobbyId)? takeDirectConnectionForTests;

  /// Test hook: receives a direct connection's lobby calls instead of the client.
  @visibleForTesting
  void Function(ServerCall)? lobbyCallsForTests;

  /// Test hook: connect without logging in.
  @visibleForTesting
  bool assumeAuthenticatedForTests = false;

  /// Test hook: overrides this player's RTT connection id.
  @visibleForTesting
  String? cxIdForTests;

  /// Test hooks: resume window and keep-mapping interval in place of the defaults.
  @visibleForTesting
  int resumeWindowMsForTests = 0;
  @visibleForTesting
  int keepMappingMsForTests = 0;
  @visibleForTesting
  int keepMappingsSentForTests = 0;

  /// The running direct mesh, or null.
  DirectMeshTransport? get mesh => _mesh;

  /// Lobby of a resumable left match, or null.
  String? get resumableDirectLobbyId => _resumeTicket?.lobbyId;

  String? get _myCxId => cxIdForTests ?? _clientRef.rttConnectionID;

  /// How this client is connecting or connected; invalid when neither.
  RelayConnectionType get connectionType => _connectionType;

  /// Retries peers lost to silence with this match's keys. False outside a running direct match.
  bool resumeDirect() => _mesh?.resume(_clock.elapsedMilliseconds) ?? false;

  // DIRECT_STATUS to the system callback; off by default
  bool _directStatusEnabled = false;
  String? _lastDirectStatusKey;
  int _lastDirectStatusCheckMs = 0;
  int _lastDirectStatusFireMs = 0;
  // Change check interval, and refresh while timers move
  static const int _DIRECT_STATUS_CHECK_MS = 100;
  static const int _DIRECT_STATUS_REFRESH_MS = 1000;

  static const String STAGE_NONE = "None";
  static const String STAGE_GATHERING = "Gathering";
  static const String STAGE_PUNCHING = "Punching";
  static const String STAGE_REACHED = "Reached";
  static const String STAGE_FAILED = "Failed";
  static const String STAGE_CONNECTED = "Connected";

  bool get directStatusEnabled => _directStatusEnabled;
  set directStatusEnabled(bool value) {
    _directStatusEnabled = value;
    _lastDirectStatusKey = null;
  }

  static String _capitalized(String name) => name.isEmpty ? name : name[0].toUpperCase() + name.substring(1);

  /// The DIRECT_STATUS message as it would be sent now. Never has addresses.
  Map<String, dynamic> buildDirectConnectStatus() {
    final probe = _clientRef.rttComms.directConnectProbe;
    final report = probe.lastReport;
    final nowMs = _clock.elapsedMilliseconds;
    String stage;
    String? lobbyId, lastEvent;
    var msLeft = -1;
    final peers = <DirectPeerStatus>[];
    final mesh = _mesh;
    if (mesh != null) {
      stage = STAGE_CONNECTED;
      lobbyId = mesh.lobbyId;
      lastEvent = mesh.lastNote;
      peers.addAll(mesh.peerStatuses(nowMs));
    } else {
      final connector = _clientRef.rttComms.directConnector;
      stage = connector.state == DirectAttemptState.connected ? STAGE_REACHED : _capitalized(connector.state.name);
      lobbyId = connector.lobbyId;
      lastEvent = connector.lastNote;
      msLeft = connector.msLeft;
      for (final peer in connector.peers) {
        peers.add(DirectPeerStatus(peer.cxId, peer.netId, peer.reached ? DirectPeerStatus.REACHED : DirectPeerStatus.PUNCHING,
            peer.reached ? peer.roundTripMs : -1, -1));
      }
      peers.sort((a, b) => a.netId.compareTo(b.netId));
    }
    return {
      "op": "DIRECT_STATUS",
      "enabled": probe.enabled,
      "networkTest": _capitalized(probe.state.name),
      if (report != null) "natMapping": report.mapping,
      "udp": report?.udp ?? false,
      "stage": stage,
      if (lobbyId != null) "lobbyId": lobbyId,
      "msLeft": msLeft,
      if (lastEvent != null) "lastEvent": lastEvent,
      "peers": [
        for (final peer in peers)
          {
            // profileId from the cxId, as other system messages carry it
            if (peer.cxId.split(':').length == 3) "profileId": peer.cxId.split(':')[1],
            "cxId": peer.cxId,
            "netId": peer.netId,
            "state": peer.state,
            "rttMs": peer.roundTripMs,
            "silentMs": peer.silentMs,
          }
      ],
    };
  }

  // DIRECT_STATUS on change, or each second while timers move; opted-in games only
  void _updateDirectConnectStatus() {
    if (_registeredSystemCallback == null || !_directStatusEnabled) return;
    final now = _clock.elapsedMilliseconds;
    if (_lastDirectStatusKey != null && now - _lastDirectStatusCheckMs < _DIRECT_STATUS_CHECK_MS) return;
    _lastDirectStatusCheckMs = now;

    final status = buildDirectConnectStatus();
    final key = [
      status["enabled"], status["networkTest"], status["natMapping"], status["udp"], status["stage"],
      status["lobbyId"], status["lastEvent"],
      for (final peer in status["peers"] as List) "${peer["netId"]}:${peer["state"]}",
    ].join('|');
    final stage = status["stage"];
    final timed = stage == STAGE_GATHERING || stage == STAGE_PUNCHING || stage == STAGE_CONNECTED;
    if (key == _lastDirectStatusKey && !(timed && now - _lastDirectStatusFireMs >= _DIRECT_STATUS_REFRESH_MS)) return;
    _lastDirectStatusKey = key;
    _lastDirectStatusFireMs = now;
    _queueSystemEvent(jsonEncode(status));
  }

  static const MAX_PLAYERS = 40;
  static const INVALID_NET_ID = 40;

  static const int CL2RS_CONNECT = 0;
  static const int CL2RS_DISCONNECT = 1;
  static const int CL2RS_RELAY = 2;
  static const int CL2RS_ACK = 3;
  static const int CL2RS_PING = 4;
  static const int CL2RS_RSMG_ACK = 5;
  static const int CL2RS_ENDMATCH = 6;

  static const int RS2CL_RSMG = 0;
  static const int RS2CL_DISCONNECT = 1;
  static const int RS2CL_RELAY = 2;
  static const int RS2CL_ACK = 3;
  static const int RS2CL_PONG = 4;

  static const int MAX_RSMG_HISTORY = 50;

  late RelayConnectOptions _connectOptions;
  RelayConnectionType _connectionType = RelayConnectionType.invalid;

  List<_Event> _events = [];
  bool _isConnected = false;
  int _pingIntervalMs = 1000; // one second
  Duration _lastRecvTime = Duration.zero;

  static const int _MAX_PACKET_ID_HISTORY = 60 * 10;
  // ^^ So we last 10 seconds at 60 fps
  static const int _MAX_RELIABLE_RESEND_INTERVAL = 500;
  static const int _MAX_PACKET_ID = 0xFFF;
  // static const int MAX_CHANNELS = 4;
  static const double _PACKET_LOWER_THRESHOLD = _MAX_PACKET_ID * 25 / 100;
  static const double _PACKET_HIGHER_THRESHOLD = _MAX_PACKET_ID * 75 / 100;
  static const int SIZE_OF_LENGTH_PREFIX_BYTE_ARRAY = 2;
  static const int SIZE_OF_ACKID_MESSAGE = 11;
  static const int CONNECT_RESEND_INTERVAL_MS = 2000;

  static const int MAX_PACKET_SIZE = 1024;
  static const int TIMEOUT_SECONDS = 10;

  String _ownerCxId = "";
  Map<String, int> _cxIdToNetId = {};
  Map<int, String> _netIdToCxId = {};

  // start
  // different connection types
  // WebSocket
  BrainCloudWebSocket? _webSocket;

  // TCP
  Socket? _tcpClient = null;
  Uint8List _tcpReadBuffer = Uint8List(MAX_PACKET_SIZE);
  int _tcpBufferWriteIndex = 0;

  // List<int> _tcpReadBuffer = [];
  // Uint8List get tcpReadBuffer => Uint8List.fromList(_tcpReadBuffer);
  Uint8List get tcpReadBuffer =>
      Uint8List.sublistView(_tcpReadBuffer, 0, _tcpBufferWriteIndex);

  // ASync TCP Reads
  int _tcpBytesRead = 0; // the ones already processed
  int get tcpBytesRead => _tcpBytesRead;
  int _tcpBytesToRead = 0; // the number to finish reading
  int get tcpBytesToRead => _tcpBytesToRead;
  Uint8List _tcpHeaderReadBuffer = Uint8List(SIZE_OF_LENGTH_PREFIX_BYTE_ARRAY);
  Uint8List get tcpHeaderReadBuffer => _tcpHeaderReadBuffer;

  // ASync TCP Writes
  dynamic fLock;
  Queue<Uint8List> fToSend = Queue<Uint8List>();

  // UDP
  RawDatagramSocket? _udpClient;
  StreamSubscription<RawSocketEvent>? _udpClientStream;
  InternetAddress? _relayHostAddress;

  // Packet history
  List<int> _rsmgHistory = [];
  Uint8List get rsmgHistory => Uint8List.fromList(_rsmgHistory);
  Map<int, int> _sendPacketId = {};
  Map<int, int> _recvPacketId = {};
  Map<int, int> get recvPacketId => _recvPacketId;
  Map<int, _UDPPacket> _reliables = {};
  Map<int, List<_UDPPacket>> _orderedReliablePackets = {};
  Map<int, List<_UDPPacket>> get orderedReliablePackets =>
      _orderedReliablePackets;
  Map<int, Map<int, int>> _trackedPacketIds = {};
  // end

  bool _resendConnectRequest = false;
  bool _endMatchRequested = false;
  Duration _lastConnectResendTime = _clock.elapsed;
  Duration get lastConnectResendTime => _lastConnectResendTime;
  static const int CONTROL_BYTE_HEADER_LENGTH = 1;
  static const int SIZE_OF_RELIABLE_FLAGS = 2;

  static const int RELIABLE_BIT = 0x8000;
  static const int ORDERED_BIT = 0x4000;

  int _lastPingTime = _clock.elapsedMilliseconds;
  Uint8List DISCONNECT_ARR = Uint8List.fromList([CL2RS_DISCONNECT]);
  Uint8List CONNECT_ARR = Uint8List.fromList([CL2RS_CONNECT]);
  Uint8List ENDMATCH_ARR = Uint8List.fromList([CL2RS_ENDMATCH]);

  // success callbacks
  SuccessCallback? _connectedSuccessCallback;
  FailureCallback? _connectionFailureCallback;

  RelayCallback? _registeredRelayCallback;
  RelaySystemCallback? _registeredSystemCallback;

  /// Last Synced Ping
  late int _ping;
  int get getPing => _ping;

  RelayComms(this._clientRef);

  void connect(
      RelayConnectionType inConnectionType,
      RelayConnectOptions inOptions,
      SuccessCallback? inSuccess,
      FailureCallback? inFailure) async {
    // Ignored while a direct match is connected, as in C#: replacing it would drop it without a resume ticket
    if (_isConnected && _mesh != null) {
      _clientRef.log("Relay: connect ignored: already connected directly to lobby ${_mesh!.lobbyId}");
      return;
    }
    // Connecting again to a lobby whose direct connection is open: it carries on with the new callbacks
    if (inConnectionType == RelayConnectionType.direct &&
        _connectionType == RelayConnectionType.direct &&
        _mesh?.lobbyId == inOptions.lobbyId) {
      _connectOptions = inOptions;
      _connectedSuccessCallback = inSuccess;
      _connectionFailureCallback = inFailure;
      return;
    }
    // Connecting again replaces a direct connection: peers are told it is leaving
    final oldMesh = _mesh;
    if (oldMesh != null) {
      oldMesh.sendDisconnect();
      oldMesh.closeNow();
      _mesh = null;
      _isConnected = false;
      _events.clear();
    }
    // First close any old connection, if any.
    if (_isConnected && _connectionType != RelayConnectionType.invalid) {
      _clientRef.log("RELAY Closing old ${_connectionType.name} connection");
      switch (_connectionType) {
        case RelayConnectionType.tcp:
          _tcpClient?.close();
          break;
        case RelayConnectionType.udp:
          _udpClient?.close();
          break;
        case RelayConnectionType.websocket:
          _webSocket?.close();
          break;
        default:
      }
    }
    _connectionType = inConnectionType;
    _ping = 999;
    _endMatchRequested = false;
    _resendConnectRequest = false;
    _connectOptions = inOptions;
    _connectedSuccessCallback = inSuccess;
    _connectionFailureCallback = inFailure;
    _sendPacketId.clear();
    _recvPacketId.clear();
    _reliables.clear();
    _rsmgHistory.clear();
    _trackedPacketIds.clear();
    _orderedReliablePackets.clear();
    _udpClientStream = null;
    _udpClient = null;
    _tcpClient = null;
    _relayHostAddress = null;

    if (!_clientRef.isAuthenticated() && !assumeAuthenticatedForTests) {
      _connectionType = RelayConnectionType.invalid;
      _clientRef.log("The user is not currently authenticated - cannot connect to Relay Server.");

      _connectionFailureCallback?.call(900, ReasonCodes.noSession, {"error": "Invalid Session - Must be authenticated before connecting to Relay Server."});

      return;
    }

    if (_connectionType == RelayConnectionType.direct) {
      _connectDirect();
      return;
    }

    bool sslEnabled = _connectOptions.ssl;
    String host = _connectOptions.host;
    int port = _connectOptions.port;
    
    if (_connectionType == RelayConnectionType.udp) {
      _relayHostAddress = InternetAddress(host);
    }

    if (_isConnected != RelayConnectionType.invalid) {
      _clientRef.log(
          "RELAY Establishing new connection of type ${_connectionType.name} to $host:$port");
    }

    switch (_connectionType) {
      case RelayConnectionType.websocket:
        {
          _connectWebSocket(host, port, sslEnabled);
        }
        break;
      case RelayConnectionType.tcp:
        {
          _connectTCPAsync(host, port);
        }
        break;
      case RelayConnectionType.udp:
        {
          _connectUdpAsync(host, port);
        }
        break;
      default:
        break;
    }
  }

  // Takes over the socket, keys and peers of the lobby's direct connect attempt; no server
  void _connectDirect() {
    final lobbyId = _connectOptions.lobbyId;
    var connection = takeDirectConnectionForTests != null
        ? takeDirectConnectionForTests!(lobbyId)
        : _clientRef.rttComms.directConnector.takeConnection(lobbyId);
    if (connection == null && _resumeTicket?.lobbyId == lobbyId) {
      // Resume a left match: own socket and keys, no new attempt
      connection = _resumeTicket;
      _resumeTicket = null;
    } else {
      _discardResumeTicket();
    }
    if (connection == null) {
      _connectionType = RelayConnectionType.invalid;
      _queueErrorEvent("Relay: no direct connection for lobby ${lobbyId.isEmpty ? "(none)" : lobbyId}"
          ": the lobby's direct connect attempt did not succeed, its ROOM_READY has not arrived, or the connection was already used");
      return;
    }
    final mesh = DirectMeshTransport(connection, _myCxId, this, _clientRef, lobbyCallsForTests)
      ..pingIntervalMs = _pingIntervalMs;
    _mesh = mesh;
    _lastRecvTime = _clock.elapsed;
    mesh.start(_clock.elapsedMilliseconds);
  }

  void _keepResumeTicket(DirectMeshTransport mesh) {
    final ticket = mesh.resumeTicket;
    if (ticket == null) return;
    _discardResumeTicket();
    _resumeTicket = ticket;
    _resumeTicketAtMs = _clock.elapsedMilliseconds;
    _resumeKeepMappingMs = _resumeTicketAtMs;
  }

  // Drops a kept match: socket and keys
  void _discardResumeTicket() {
    final ticket = _resumeTicket;
    if (ticket == null) return;
    ticket.socket.close();
    ticket.session.clear();
    _resumeTicket = null;
  }

  // Keeps the kept socket's router mapping open while resumable
  void _keepResumeMappings() {
    final ticket = _resumeTicket!;
    final now = _clock.elapsedMilliseconds;
    final interval = keepMappingMsForTests > 0 ? keepMappingMsForTests : DirectConnector.KEEP_MAPPING_MS;
    if (now - _resumeKeepMappingMs < interval) return;
    _resumeKeepMappingMs = now;
    for (final peer in ticket.peers) {
      DirectMeshTransport.sendKeepMapping(ticket.socket, peer.address);
      ++keepMappingsSentForTests;
    }
  }

  void disconnect() {
    if (_isConnected) {
      final mesh = _mesh;
      if (mesh != null) {
        mesh.sendDisconnect();
      } else {
        _send(_buildDisconnectRequest());
      }
      _disconnect();
    }
  }

  /// Closes every direct socket now, including a match kept to resume or one still delivering END_MATCH.
  void dispose() {
    _mesh?.closeNow();
    _mesh = null;
    _closingMesh?.closeNow();
    _closingMesh = null;
    _discardResumeTicket();
  }

  void endMatch(Map<String, dynamic> json) {
    if (!_isConnected) return;
    final mesh = _mesh;
    if (mesh != null) {
      // The mesh raises END_MATCH locally too, as the relay echoes it
      final refusal = mesh.endMatch(json, _clock.elapsedMilliseconds);
      if (refusal != null && refusal.startsWith(DirectMeshTransport.END_MATCH_TOO_BIG)) {
        // Not sent: as with an oversized send, end the connection and tell the game
        mesh.sendDisconnect();
        _disconnect();
        _queueErrorEvent("Relay: EndMatch not sent: $refusal");
        return;
      }
      // Otherwise ignored, as the relay ignores END_MATCH from a non-owner
      if (refusal != null) _clientRef.log("Relay: EndMatch ignored: $refusal");
    } else {
      _send(_buildEndMatchRequest(json));
    }
    _endMatchRequested = true;
  }

  // ---- DirectMeshListener ----

  @override
  void onMeshSystem(String json) => _events.add(_Event(type: _EventType.meshSystem, message: json));

  @override
  void onMeshRelay(int netId, Uint8List packet) =>
      _events.add(_Event(type: _EventType.meshRelay, netId: netId, data: packet));

  @override
  void onMeshError(String message) => _queueSocketErrorEvent(message);

  bool get isConnected => _isConnected;

  void registerRelayCallback(RelayCallback inCallback) {
    this._registeredRelayCallback = inCallback;
  }

  void deregisterRelayCallback() {
    this._registeredRelayCallback = null;
  }

  void registerSystemCallback(RelaySystemCallback inCallback) {
    this._registeredSystemCallback = inCallback;
    // Resend the current DIRECT_STATUS next update
    _lastDirectStatusKey = null;
  }

  void deregisterSystemCallback() {
    this._registeredSystemCallback = null;
  }

  void queueError(String error) {
    _queueErrorEvent(error);
  }

  int reverseBits8(int value) {
    int num = value & 0xFF;
    int reversed = 0;
    for (int i = 0; i < 8; i++) {
      reversed = (reversed << 1) | (num & 1); // Shift left and add the least significant bit
      num >>= 1; // Shift the input number to the right
    }
    return reversed;
  }

  // Dummy fubction to make inrterfe parity with Web version.
  List<int> splitToBytes40(int number) {
    var value = number & 0x0000FFFFFFFFFF;
    List<int> bytes = [];
    for (var i = 0; i < 6; i++) {
      bytes.add(reverseBits8(value >> (i * 8)) & 0xFF); // Extract each byte
    }
    return bytes; // Big-endian order
  }

  int bytesToInt40(List<int> bytes) {
    if (bytes.length < 6) {
      throw new Exception("Byte array must have at lease 6 elements.");
    }
    var number = 0;
    for (var i = 0; i < bytes.length; i++) {
      number += (reverseBits8(bytes[i]) << (i * 8));
    }
    return number;
  }

  void send(Uint8List inData, int inPlayerMask, bool inReliable, bool inOrdered,
      int inChannel) {
    if (!_isConnected) return;
    if (inData.length > MAX_PACKET_SIZE) {
      disconnect();
      _queueErrorEvent(
          "Relay Error: Packet is too big  ${inData.length} > max $MAX_PACKET_SIZE");
      return;
    }

    final mesh = _mesh;
    if (mesh != null) {
      mesh.sendRelay(inData, inPlayerMask, inReliable, inOrdered, inChannel, _clock.elapsedMilliseconds);
      return;
    }

    // Control Byte
    Uint8List controlByteHeader = Uint8List.fromList([CL2RS_RELAY]);

    // Reliable header
    int rh = 0;
    if (inReliable) rh |= RELIABLE_BIT;
    if (inOrdered) rh |= ORDERED_BIT;
    rh |= ((inChannel << 12) & 0x3000);

    // Store inverted player mask
    int playerMask = 0;
    for (int i = 0, len = MAX_PLAYERS; i < len; ++i) {
      playerMask |= ((inPlayerMask >> (MAX_PLAYERS - i - 1)) & 1) << i;
    }
    playerMask = (playerMask << 8) & 0x0000FFFFFFFFFF00;

    // AckId without packet id
    int ackIdWithoutPacketId = ((rh << 48) & 0xFFFF000000000000) | playerMask;

    // Packet Id
    int packetId = 0;
    if (_sendPacketId.containsKey(ackIdWithoutPacketId)) {
      packetId = _sendPacketId[ackIdWithoutPacketId]!;
    }
    _sendPacketId[ackIdWithoutPacketId] = (packetId + 1) & _MAX_PACKET_ID;

    // Add packet id to the header, then encode
    rh |= packetId;

    int playerMask0 = ((playerMask >> 32) & 0xFFFF);
    int playerMask1 = ((playerMask >> 16) & 0xFFFF);
    int playerMask2 = ((playerMask) & 0xFFFF);

    int header0, header1, header2, header3, header4, header5, header6, header7;

    header0 = (rh >> 8);
    header1 = (rh >> 0);
    header2 = (playerMask0 >> 8) & 0xFF;
    header3 = playerMask0 & 0xFF;
    header4 = (playerMask1 >> 8) & 0xFF;
    header5 = playerMask1 & 0xFF;
    header6 = (playerMask2 >> 8) & 0xFF;
    header7 = playerMask2 & 0xFF;

    Uint8List ackIdData = Uint8List.fromList([
      header0,
      header1,
      header2,
      header3,
      header4,
      header5,
      header6,
      header7
    ]);

    // Rest of data
    Uint8List header = _concatenateByteArrays(controlByteHeader, ackIdData);
    Uint8List packetData = _concatenateByteArrays(header, inData);

    _send(packetData);

    // UDP, store reliable in send map
    if (inReliable && _connectionType == RelayConnectionType.udp) {
      _UDPPacket packet = _UDPPacket(packetData, inChannel, packetId, 0);

      int ackId = ackIdData.buffer.asByteData().getUint64(0);
      _reliables[ackId] = packet;
    }
  }

  void setPingInterval(int inIntervalSec) {
    this._pingIntervalMs = inIntervalSec * 1000;
    _mesh?.pingIntervalMs = _pingIntervalMs;
  }

  String? getOwnerProfileId() {
    List<String> splits = _ownerCxId.split(":");
    if (splits.length != 3) return null;
    return splits[1];
  }

  String? getProfileIdForNetId(int netId) {
    if (_netIdToCxId.containsKey(netId)) {
      String? cxId = _netIdToCxId[netId];
      if (cxId != null) {
        List<String> splits = cxId.split(':');
        if (splits.length != 3) {
          return null;
        }
        return splits[1];
      }
    }
    return null;
  }

  int getNetIdForProfileId(String profileId) {
    int result = INVALID_NET_ID;
    _cxIdToNetId.forEach((key, value) {
      List<String> splits = key.split(':');
      if (splits.length == 3 && profileId == splits[1]) {
        result = value;
      }
    });
    return result;
  }

  String getOwnerCxId() => _ownerCxId;

  String? getCxIdForNetId(int netId) => _netIdToCxId[netId];

  int getNetIdForCxId(String cxId) => _cxIdToNetId[cxId] ?? INVALID_NET_ID;

  /// Callbacks responded to on the main thread
  update() {
    _updateDirectConnectStatus();
    final nowMs = _clock.elapsedMilliseconds;
    // A direct connection that has ended, still delivering END_MATCH
    final closing = _closingMesh;
    if (closing != null && !closing.updateClosing(nowMs)) {
      _keepResumeTicket(closing);
      _closingMesh = null;
    }
    final window = resumeWindowMsForTests > 0 ? resumeWindowMsForTests : DIRECT_RESUME_WINDOW_MS;
    if (_resumeTicket != null && (nowMs - _resumeTicketAtMs > window || _resumeTicket!.socket.isDead)) {
      _discardResumeTicket();
    }
    if (_resumeTicket != null) _keepResumeMappings();

    // The mesh reads its socket and runs its own peers, pings and resends
    final mesh = _mesh;
    if (mesh != null) {
      mesh.update(nowMs);
      final roundTripMs = mesh.roundTripMs;
      if (roundTripMs >= 0) _ping = roundTripMs;
    }

    // ** Resend connect request **
    // A UDP client needs to resend that until a confirmation is received that they are connected.
    // A subsequent connection request will just be ignored if already connected.
    // Re-transmission doesn't need to be high frequency. A suitable interval could be 500ms.
    if (_connectionType == RelayConnectionType.udp && _resendConnectRequest) {
      if (((_clock.elapsed - _lastConnectResendTime)).inMilliseconds >
          CONNECT_RESEND_INTERVAL_MS) {
        _lastConnectResendTime = _clock.elapsed;
        _send(_buildConnectionRequest());
      }
    }

    Duration nowMS = _clock.elapsed;
    if (_isConnected) {
      // Ping; the mesh pings its peers itself
      if (_mesh == null && nowMS.inMilliseconds - _lastPingTime >= _pingIntervalMs) {
        _sendPing();
      }

      // Process reliable resends
      if (_connectionType == RelayConnectionType.udp) {
        for (final packet in _reliables.values.toList()) {
          if ((nowMS - packet.timeSinceFirstSend).inSeconds >
              TIMEOUT_SECONDS) {
            disconnect();
            _queueErrorEvent("Relay disconnected, too many packet lost");
            break;
          }
          if ((nowMS - packet.lastTimeSent).inMilliseconds >
              packet.timeInterval) {
            packet.updateTimeIntervalSent();
            _send(packet.rawData);
          }
        }
      }
    }

    // Check if we timeout
    if (_connectionType == RelayConnectionType.udp &&
        _udpClient != null &&
        (nowMS - _lastRecvTime).inSeconds > TIMEOUT_SECONDS) {
      _disconnect();
      _queueErrorEvent(
          "Relay Socket Timeout ${(nowMS - _lastRecvTime).inSeconds} sec since last packet.");
    }

    // Perform event callbacks
    for (int i = 0;
        i < 10 && _events.length > 0;
        ++i) // Events can trigger other events, we want to consume as fast as possible. Add loop cap in case get stuck
    {
      List<_Event> eventsCopy = [];
      eventsCopy = _events;
      _events = [];

      for (int j = 0; j < eventsCopy.length; ++j) {
        _Event evt = eventsCopy[j];
        switch (evt.type) {
          case _EventType.socketData:
            _lastRecvTime = _clock.elapsed;
            if (evt.data != null) _onRecv(evt.data!);
            break;
          case _EventType.socketError:
            disconnect();
            _queueErrorEvent(evt.message);
            break;
          case _EventType.socketConnected:
            {
              _lastRecvTime = _clock.elapsed;
              _send(_buildConnectionRequest());

              if (_connectionType == RelayConnectionType.udp) {
                _resendConnectRequest = true;
                _lastConnectResendTime = _clock.elapsed;
              }
              break;
            }
          case _EventType.connectSuccess:
            if (_connectedSuccessCallback != null) {
              var callback = _connectedSuccessCallback; // prevent multiple call back
              _connectedSuccessCallback = null; // prevent multiple call back
              callback!(jsonDecode(evt.message));
            }
            break;
          case _EventType.connectFailure:
            //When End Match is requested, then the server will close the connection
            if (_connectionFailureCallback != null && !_endMatchRequested) {
              eventsCopy.clear();
              _events.clear();

              var callback = _connectionFailureCallback;
              _connectionFailureCallback = null;

              callback!(200, ReasonCodes.rsEndmatchRequested,
                  _buildRSRequestError(evt.message));
            }
            break;
          case _EventType.system:
            if (_registeredSystemCallback != null) {
              _registeredSystemCallback!(jsonDecode(evt.message));
            }
            break;
          case _EventType.meshSystem:
            _onSystemMessage(evt.message);
            break;
          case _EventType.meshRelay:
            // Without the length prefix, RELAY byte and header, as the relay's packets are delivered
            _queueRelayEvent(evt.netId!, evt.data!.sublist(SIZE_OF_ACKID_MESSAGE));
            break;
          case _EventType.relay:
            if (_registeredRelayCallback != null) {
              // Callback data without headers
              // if (evt.data != null && evt.data!.length > 10) {
              // Uint8List data = evt.data!.sublist(SIZE_OF_ACKID_MESSAGE);
              if (_registeredRelayCallback != null)
                _registeredRelayCallback!(evt.netId!, evt.data!);
            }
            // }
            break;
        }
      }
    }
  }

  /// ==============================================
  /// Helpers ...
  /// ============================
  ///

  void _sendPing() {
    _lastPingTime = _clock.elapsedMilliseconds;
    Uint8List data = Uint8List.fromList(
        [CL2RS_PING, (_lastPingTime >> 8) & 0xFF, _lastPingTime & 0xFF]);
    _send(data);
  }

  void _disconnect() {
    _clientRef.log("RELAY Closing connection of type ${_connectionType.name}");

    _isConnected = false;
    _connectedSuccessCallback = null;
    // _connectedObj = null;
    _resendConnectRequest = false;

    _connectionType = RelayConnectionType.invalid;

    _cxIdToNetId.clear();
    _netIdToCxId.clear();
    _ownerCxId = "";

    if (!_endMatchRequested) {
      if (_webSocket != null) _webSocket?.close();
      _webSocket = null;

      if (_tcpClient != null) {
        _tcpClient?.close();
        fToSend.clear();
      }
      _tcpClient = null;

      if (_udpClient != null) _udpClient?.close();
      _udpClient = null;
    }

    final mesh = _mesh;
    if (mesh != null) {
      // If the match just ended, update finishes delivering END_MATCH; mid-match, keep what a resume needs
      _closingMesh?.closeNow();
      _closingMesh = null;
      _mesh = null;
      if (mesh.close(_clock.elapsedMilliseconds, true)) {
        _closingMesh = mesh;
      } else {
        _keepResumeTicket(mesh);
      }
    }

    // cleanup UDP stuff
    _sendPacketId.clear();
    _recvPacketId.clear();
    _reliables.clear();
    _orderedReliablePackets.clear();
  }

  void _onRecv(Uint8List in_packet) {
    // in_data does still have the size prefix here.
    if (in_packet.length < 3) // Any packet is at least 3 bytes
    {
      _queueErrorEvent(
          "Relay Recv Error: packet cannot be smaller than 3 bytes");
      return;
    }

    // Read control byte
    int controlByte = in_packet[SIZE_OF_LENGTH_PREFIX_BYTE_ARRAY];

    // Take action depending on the control byte
    if (controlByte == RS2CL_RSMG) {
      if (in_packet.length < 5) {
        _queueErrorEvent(
            "Relay Recv Error: Packet is smaller than header's size");
        return;
      }
      _clientRef.log(
          "RELAY System RECV:  ${in_packet.length}  bytes, msg: ${String.fromCharCodes(in_packet.sublist(5))} on ${_connectionType.name}");
      _onRSMG(in_packet.sublist(3));
    } else if (controlByte == RS2CL_DISCONNECT) {
      disconnect();
      _queueErrorEvent("Relay: Disconnected by server");
    } else if (controlByte == RS2CL_PONG) {
      _onPong();
    } else if (controlByte == RS2CL_ACK) {
      if (in_packet.length < SIZE_OF_ACKID_MESSAGE) {
        _queueErrorEvent(
            "ack packet cannot be smaller than $SIZE_OF_ACKID_MESSAGE bytes");
        return;
      }
      if (_connectionType == RelayConnectionType.udp) {
        _onUdpAcknowledge(in_packet.sublist(3));
      }
    } else if (controlByte == RS2CL_RELAY) {
      if (in_packet.length < SIZE_OF_ACKID_MESSAGE) {
        _queueErrorEvent(
            "Relay packets cannot be smaller than $SIZE_OF_ACKID_MESSAGE bytes");
        return;
      }
      _clientRef
          .log("RELAY RECV:  ${in_packet.length}  bytes, msg: $in_packet}");
      _onRelay(in_packet.sublist(3));
    } else {
      // Invalid packet, throw error
      disconnect();
      _queueErrorEvent("Relay Recv Error: Unknown control byte: $controlByte");
    }
  }

  bool _packetLE(int a, int b) {
    if (a > _PACKET_HIGHER_THRESHOLD && b <= _PACKET_LOWER_THRESHOLD) {
      return true;
    }
    if (b > _PACKET_HIGHER_THRESHOLD && a <= _PACKET_LOWER_THRESHOLD) {
      return false;
    }
    return a <= b;
  }

  void onRelayTEST(Uint8List in_data) {
    _onRelay(in_data);
  }

  int getAckIdWithoutPacketId(int ackId) {
    return (ackId & 0xF000FFFFFFFFFFFF).toUnsigned(64);
  }

  void _onRelay(Uint8List in_data) {
    final ByteData dataView = ByteData.sublistView(in_data);
    int rh = dataView.getUint16(0);
    int ackId = dataView.getUint64(0);

    /// incoming data bytes
    /// r = reliable bit
    /// o = ordered bit
    /// c = channel 2 bits
    /// p = packet id 12 bits
    /// m = palyer mask 48 bits (only the first 40 are used)
    /// n = from netId 8 bits
    /// |--- 0 --|--- 1 --|--- 2 --|--- 3 --|--- 4 --|--- 5 --|--- 6 --|--- 7 --|--- .... |
    /// |roccpppp|pppppppp|mmmmmmmm|mmmmmmmm|mmmmmmmm|mmmmmmmm|mmmmmmmm|nnnnnnnn|....

    // To allow Web builds this has been extracted to a function that is different when build for Web
    // At this time the Relay is not supported on Web and will not allow connecting.
    // int ackIdWithoutPacketId = (ackId &  0xF000FFFFFFFFFFFF).toUnsigned(64);
    // Note: there are other mask above in send() that may also need to be exernalized
    int ackIdWithoutPacketId = getAckIdWithoutPacketId(ackId);
    bool reliable = ((rh & RELIABLE_BIT) != 0) ? true : false;
    bool ordered = ((rh & ORDERED_BIT) != 0) ? true : false;
    int channel = (rh >> 12) & 0x3;
    int packetId = rh & 0xFFF;
    int netId = dataView.getUint8(7); // only get the lowest byte fo the player mask.

    // Reconstruct ack id without packet id
    if (_connectionType == RelayConnectionType.udp) {
      // Ack reliables, always. An ack might have been previously dropped.
      if (reliable) {
        //extract the data part of the message only.
        _sendAck(in_data);
      }

      if (ordered) {
        int prevPacketId = _MAX_PACKET_ID;
        if (_recvPacketId.containsKey(ackIdWithoutPacketId)) {
          prevPacketId = _recvPacketId[ackIdWithoutPacketId] ?? _MAX_PACKET_ID;
        }

        //look for a tracked packetId in channel for netId
        if (_trackedPacketIds.isNotEmpty &&
            _trackedPacketIds.containsKey(channel) &&
            _trackedPacketIds[channel]!.containsKey(netId)) {
          prevPacketId = _trackedPacketIds[channel]![netId]!;
          _trackedPacketIds[channel]!.remove(netId);
          _clientRef.log(
              "Found tracked packetId for channel: ${channel} netId: ${netId} which was ${prevPacketId}");
        }

        if (reliable) {
          if (_packetLE(packetId, prevPacketId)) {
            // We already received that packet if it's lower than the last confirmed
            // packetId. This must be a duplicate
            _clientRef.log(
                "Duplicated packet from $netId. got $packetId, ignoring it.");
            return;
          }

          // Check if it's out of order, then save it for later
          if (!_orderedReliablePackets.containsKey(ackIdWithoutPacketId)) {
            _orderedReliablePackets[ackIdWithoutPacketId] = [];
          }
          List<_UDPPacket> orderedReliablePackets =
              _orderedReliablePackets[ackIdWithoutPacketId] ?? [];
          if (packetId != ((prevPacketId + 1) & _MAX_PACKET_ID)) {
            if (orderedReliablePackets.length > _MAX_PACKET_ID_HISTORY) {
              disconnect();
              _queueErrorEvent(
                  "Relay disconnected, too many queued out of order packets.");
              return;
            }

            int insertIdx = 0;
            for (; insertIdx < orderedReliablePackets.length; ++insertIdx) {
              var packet = orderedReliablePackets[insertIdx];
              if (packet._id == packetId) {
                _clientRef.log("Duplicated packet from $netId. got $packetId");
                return;
              }
              if (_packetLE(packetId, packet._id)) break;
            }
            var newPacket =
                _UDPPacket(in_data.sublist(8), channel, packetId, netId);
            orderedReliablePackets.insert(insertIdx, newPacket);

            _clientRef.log(
                "Queuing out of order reliable from $netId. got $packetId");
            return;
          }

          // It's in order, queue event
          _recvPacketId[ackIdWithoutPacketId] = packetId;
          _queueRelayEvent(netId, in_data.sublist(8));

          // Empty previously queued packets if they follow this one
          while (orderedReliablePackets.length > 0) {
            var packet = orderedReliablePackets[0];
            if (packet._id == ((packetId + 1) & _MAX_PACKET_ID)) {
              if (packet._netId != null) {
                _queueRelayEvent(packet._netId!, packet._rawData);
                orderedReliablePackets.removeAt(0);
                packetId = packet._id;
                _recvPacketId[ackIdWithoutPacketId] = packetId;
              }
              continue;
            }
            break; // Out of order
          }
          return;
        } else {
          if (_packetLE(packetId, prevPacketId)) {
            // Just drop out of order packets for unreliables
            _clientRef.log(
                "Out of order packet from $netId. Expecting ${((prevPacketId + 1) & _MAX_PACKET_ID)} , got $packetId");
            return;
          }
          _recvPacketId[ackIdWithoutPacketId] = packetId;
        }
      }
    }

    _queueRelayEvent(netId, in_data.sublist(8));
  }

  void _onRSMG(Uint8List in_data) {
    // Here in_data start at the data.
    int rsmgPacketId = in_data.buffer.asByteData().getUint16(0);

    if (_connectionType == RelayConnectionType.udp) {
      // Send ack, always. Even if we already received it
      _sendRSMGAck(rsmgPacketId);

      // If already received, we ignore
      for (int i = 0; i < _rsmgHistory.length; ++i) {
        if (_rsmgHistory[i] == rsmgPacketId) {
          _clientRef.log("Duplicated System Msg: $rsmgPacketId");
          return;
        }
      }

      // Add to history
      _rsmgHistory.add(rsmgPacketId);

      // Crop to max history
      while (_rsmgHistory.length > MAX_RSMG_HISTORY) {
        _rsmgHistory.removeAt(0);
      }
    }

    int stringOffset = 2; // 2 for packet id
    int stringLen = in_data.length - stringOffset;
    if (stringLen == 0) {
      _queueErrorEvent("RSMG cannot be empty");
      return;
    }

    _onSystemMessage(String.fromCharCodes(in_data.sublist(stringOffset)));
  }

  // A system message from the relay server, or raised by the direct mesh in the same format
  void _onSystemMessage(String jsonMessage) {
    _clientRef.log("Relay System Msg: $jsonMessage ");

    Map<String, dynamic> parsedDict = jsonDecode(jsonMessage);

    switch (parsedDict["op"] as String) {
      case "CONNECT":
        {
          int netId = parsedDict["netId"];
          String cxId = parsedDict["cxId"];
          _cxIdToNetId[cxId] = netId;
          _netIdToCxId[netId] = cxId;
          if (cxId == _myCxId && !_isConnected) {
            _ownerCxId = parsedDict["ownerCxId"] as String? ?? "";
            _isConnected = true;
            _resendConnectRequest = false;
            _queueConnectSuccessEvent(jsonMessage);
          }
          break;
        }
      case "NET_ID":
        {
          int netId = parsedDict["netId"];
          String cxId = parsedDict["cxId"];

          List<int>? packetIdArray = parsedDict["orderedPacketIds"];
          if (packetIdArray != null) {
            for (int channelID = 0;
                channelID < packetIdArray.length;
                channelID++) {
              int packetID = packetIdArray[channelID];
              if (packetID != 0) {
                _trackedPacketIds[channelID]?[netId] = packetID;
                _clientRef.log(
                    "Added tracked packetId ${packetID} for netID ${netId} at channel ${channelID}");
              }
            }
          }

          _cxIdToNetId[cxId] = netId;
          _netIdToCxId[netId] = cxId;
          break;
        }
      case "MIGRATE_OWNER":
        {
          _ownerCxId = parsedDict["cxId"] as String? ?? "";
          break;
        }
      case "DISCONNECT":
        {
          String cxId = parsedDict["cxId"];
          if (cxId == _myCxId) {
            // We are the one that got disconnected!
            disconnect();
            _queueErrorEvent("Relay: Disconnected by server");
            return;
          }
          break;
        }
      case "END_MATCH":
        {
          _endMatchRequested = true;
          disconnect();
          break;
        }
    }

    _queueSystemEvent(jsonMessage);
  }

  void _onPong() {
    _ping = _clock.elapsedMilliseconds - _lastPingTime;
    _clientRef.log("Relay LastPing: $_ping ms");
  }

  void _queueSocketErrorEvent(String message) {
    var evt = new _Event(type: _EventType.socketError, message: message);
    _events.add(evt);
  }

  void _queueErrorEvent(String message) {
    var evt = _Event(type: _EventType.connectFailure, message: message);
    _events.add(evt);
  }

  void _queueSystemEvent(String jsonString) {
    var evt = _Event(type: _EventType.system, message: jsonString);
    _events.add(evt);
  }

  void _queueRelayEvent(int netId, Uint8List data) {
    var evt = _Event(type: _EventType.relay, netId: netId, data: data);
    _events.add(evt);
  }

  void _queueSocketDataEvent(Uint8List data) {
    var evt = _Event(type: _EventType.socketData, data: data);
    _events.add(evt);
  }

  void _queueSocketConnectedEvent() {
    _Event evt = new _Event(type: _EventType.socketConnected);
    _events.add(evt);
  }

  void _queueConnectSuccessEvent(String jsonString) {
    var evt = _Event(type: _EventType.connectSuccess, message: jsonString);
    _events.add(evt);
  }

  bool _send(Uint8List data) {
    bool bMessageSent = false;
    // early return, based on type
    switch (_connectionType) {
      case RelayConnectionType.websocket:
        {
          if (_webSocket == null) {
            return bMessageSent;
          }
        }
        break;
      case RelayConnectionType.tcp:
        {
          if (_tcpClient == null) {
            return bMessageSent;
          }
        }
        break;
      case RelayConnectionType.udp:
        {
          if (_udpClient == null) {
            return bMessageSent;
          }
        }
        break;
      default:
        break;
    }
    // actually do the send
    try {
      Uint8List newData = _addSizePrefixTo(data);
      switch (_connectionType) {
        case RelayConnectionType.websocket:
          {
            _webSocket?.sendAsync(newData);
            bMessageSent = true;
          }
          break;
        case RelayConnectionType.tcp:
          {
            _tcpClient?.add(newData);
            // _tcpClient?.flush();
            bMessageSent = true;
          }
          break;
        case RelayConnectionType.udp:
          {
            if (_relayHostAddress != null) {
              bMessageSent = _udpSend(newData);
            } else {
              _queueSocketErrorEvent("Missing Server address");
            }
          }
          break;
        default:
          break;
      }
      _clientRef.log("RELAY SEND:  ${newData.length}  bytes, msg: $newData}");
    } catch (socketException) {
      _clientRef.log("send exception: $socketException");
      _queueSocketErrorEvent(socketException.toString());
    }

    return bMessageSent;
  }

  // Packet helpers

  Uint8List _buildConnectionRequest() {
    Map<String, dynamic> json = {};
    json["cxId"] = _clientRef.rttConnectionID;
    json["lobbyId"] = _connectOptions.lobbyId;
    json["passcode"] = _connectOptions.passcode;
    json["version"] = _clientRef.brainCloudClientVersion;

    Uint8List array = _concatenateByteArrays(CONNECT_ARR,
        Uint8List.fromList(utf8.encode(_clientRef.serializeJson(json))));
    return array;
  }

  Uint8List _buildEndMatchRequest(Map<String, dynamic> inJsonpayload) {
    Uint8List array = _concatenateByteArrays(
        ENDMATCH_ARR,
        Uint8List.fromList(
            utf8.encode(_clientRef.serializeJson(inJsonpayload))));
    return array;
  }

  Map<String, dynamic> _buildRSRequestError(String inStatusmessage) {
    Map<String, dynamic> json = {};
    json["status"] = 403;
    json["reason_code"] = ReasonCodes.rsClientError;
    json["status_message"] = inStatusmessage;
    json["severity"] = "ERROR";

    return json;
    // return _clientRef.serializeJson(json);
  }

  Uint8List _buildDisconnectRequest() {
    return DISCONNECT_ARR;
  }

  // Low level Packet helpers

  Uint8List _addSizePrefixTo(Uint8List data) {
    int sizeOfData = data.length + SIZE_OF_LENGTH_PREFIX_BYTE_ARRAY;
    ByteData sizeValue = ByteData(2);
    sizeValue.setInt16(0, sizeOfData, Endian.big);
    Uint8List sizeHeader = sizeValue.buffer.asUint8List();
    return _concatenateByteArrays(sizeHeader, data);
  }

  Uint8List _concatenateByteArrays(Uint8List a, Uint8List b) {
    Uint8List rv = Uint8List(a.length + b.length);
    rv.setRange(0, a.length, a);
    rv.setRange(a.length, b.length + a.length, b);
    return rv;
  }

  /// ==============================================
  ///                 Networking
  /// -----------------------
  /// WebSocket

  void _connectWebSocket(String host, int port, bool sslEnabled) {
    // A full URL (connectData.secureUrl) is used as given; port is ignored.
    String sslString = sslEnabled ? "wss://" : "ws://";
    String url = host.contains("://") ? host : "$sslString$host:$port";
    _webSocket = BrainCloudWebSocket(url,
        onClose: _webSocketOnClose,
        onOpen: _websocketOnOpen,
        onMessage: _webSocketOnMessage,
        onError: _websocketOnError);
  }

  void _webSocketOnClose({required int code, required String reason}) {
    if (_endMatchRequested) {
      _clientRef.log("Relay: Connection closed by end match");
    } else {
      _clientRef.log("Relay: Connection closed: $reason");
    }
    _queueErrorEvent(reason);
  }

  void _websocketOnOpen() {
    _clientRef.log("Relay: Connection established.");
    // initial connect call, sets connection requests if not connected
    _queueSocketConnectedEvent();
  }

  void _webSocketOnMessage({required Uint8List data}) {
    _queueSocketDataEvent(data);
  }

  void _websocketOnError({required String message}) {
    _clientRef.log("Relay Error: $message");
    _queueErrorEvent(message);
  }

  /// -----------------------
  /// TcpSocket

  void _connectTCPAsync(String host, int port) async {
    try {
      _tcpClient =
          await Socket.connect(host, port, timeout: Duration(seconds: 10));
    } catch (e) {
      // Surface connect failures to onFailure instead of hanging the caller.
      _clientRef.log("RELAY TCP connect to $host:$port failed: $e");
      _queueSocketErrorEvent("Could not connect to Relay server $host:$port ($e)");
      return;
    }
    _tcpClient?.setOption(SocketOption.tcpNoDelay, true);

    _clientRef.log(
        "Starting TCP connect ASYNC  ${_tcpClient?.remoteAddress} s: ${_tcpClient?.remotePort}");

    if (_tcpClient != null) {
      _tcpClient?.listen(_onTcpRead, onError: _onTcpError, onDone: _onTcpDone);
      _queueSocketConnectedEvent();
      _tcpBytesToRead = 0;
    } else {
      _queueSocketErrorEvent("Could not connect to Relay server $host");
    }
  }

  void _onTcpRead(Uint8List data) {
    // Expand buffer if needed
    if (_tcpBufferWriteIndex + data.length > _tcpReadBuffer.length) {
      final newSize = (_tcpBufferWriteIndex + data.length) * 2;
      final newBuffer = Uint8List(newSize)
        ..setRange(0, _tcpBufferWriteIndex, _tcpReadBuffer);
      _tcpReadBuffer = newBuffer;
    }

    // Add new data to the buffer
    _tcpReadBuffer.setRange(
        _tcpBufferWriteIndex, _tcpBufferWriteIndex + data.length, data);
    _tcpBufferWriteIndex += data.length;

    // Process messages
    int readIndex = 0;
    while (_tcpBufferWriteIndex - readIndex >= 3) {
      int messageLength =
          (_tcpReadBuffer[readIndex] << 8) | _tcpReadBuffer[readIndex + 1];

      if (_tcpBufferWriteIndex - readIndex >= messageLength) {
        // We must create a new Uint8List here as sublistView refer to the _tcpReadBuffer and can cause issue if more than 1 msg is received.
        Uint8List completeMsg = Uint8List.fromList(Uint8List.sublistView(
            _tcpReadBuffer, readIndex, readIndex + messageLength));
        _queueSocketDataEvent(completeMsg);
        readIndex += messageLength;
      } else {
        break;
      }
    }

    // Shift unprocessed data to the start of the buffer
    if (readIndex > 0) {
      _tcpReadBuffer.setRange(
          0, _tcpBufferWriteIndex - readIndex, _tcpReadBuffer, readIndex);
      _tcpBufferWriteIndex -= readIndex;
    }
  }

  void _onTcpError(Object error) {
    _queueErrorEvent("Tcp error ${error.toString()}");
  }

  void _onTcpDone() {
    if (_tcpClient != null) _tcpClient?.close();
    _tcpClient = null;
  }

  /// -----------------------
  /// UdpSocket

  void _connectUdpAsync(String host, int port) async {
    final adrType = _relayHostAddress?.type == InternetAddressType.IPv6
        ? InternetAddress.anyIPv6
        : InternetAddress.anyIPv4;
    _udpClient = await RawDatagramSocket.bind(adrType, 0, reuseAddress: true);
    if (_udpClient != null) {
      _lastRecvTime = _clock.elapsed;
      _udpClientStream = _udpClient?.listen(_onUdpEvent,
          onError: _onUdpError, onDone: _onUdpDone);
      _queueSocketConnectedEvent();
    }
  }

  void _onUdpAcknowledge(Uint8List in_data) {
    int ackId = in_data.buffer.asByteData().getInt64(0);
    _reliables.remove(ackId);

    _clientRef.log("RELAY RECV ACK: $ackId");
  }

  bool _udpSend(Uint8List data) {
    if (_relayHostAddress != null && _udpClient != null) {
      int bSent =
          _udpClient!.send(data, _relayHostAddress!, _connectOptions.port);
      return (bSent == data.length);
    }
    return false;
  }

  void _onUdpEvent(RawSocketEvent event) {
    // Check what kind of event this is and proceed
    try {
      switch (event) {
        case RawSocketEvent.read:
          if (_connectionType != RelayConnectionType.udp) {
            Uint8List? data;
            if (_udpClient != null) {
              final Datagram? tempDatagram = _udpClient?.receive();      
              data = tempDatagram?.data;
            }
            _clientRef.log(
                "RELAY Received data on UDP while not active, _endMatchRequested:$_endMatchRequested , data: $data",
                bypassLogEnabled: true);
            return;
          }
          final Datagram? datagram = _udpClient?.receive();
          if (datagram != null) _queueSocketDataEvent(datagram.data);
          // _udpClient?.writeEventsEnabled = true;
          break;
        case RawSocketEvent.write:
          // Indicate ready to sending....
          break;
        case RawSocketEvent.closed:
          if (_connectionType == RelayConnectionType.udp) _disconnect();
          break;
        default:
          _queueErrorEvent("Unexpected event $event");
      }
    } catch (e) {
      _queueErrorEvent(e.toString());
    }
  }

  void _onUdpError(Object error) {
    _queueErrorEvent("Udp error ${error.toString()}");
  }

  void _onUdpDone() {
    _udpClientStream?.cancel();
    _udpClient?.close();
    _udpClientStream = null;
    _udpClient = null;
  }

  void _sendAck(Uint8List in_data) {
    Uint8List header = Uint8List.fromList([CL2RS_ACK]);
    final SIZE_HEADER = 3; // 2 bytes fos size + 1 byte cmd.
    _send(_concatenateByteArrays(
        header, in_data.sublist(0, SIZE_OF_ACKID_MESSAGE - SIZE_HEADER)));
  }

  void _sendRSMGAck(int rsmgPacketId) {
    Uint8List data = Uint8List.fromList(
        [CL2RS_RSMG_ACK, (rsmgPacketId >> 8) & 0xFF, rsmgPacketId & 0xFF]);
    _send(data);
  }

  // @visibleForTesting
  void rawSend(Uint8List data) => _send(data);
}

enum RelayConnectionType {
  invalid,
  websocket,
  tcp,
  udp,

  /// Peer to peer, without a relay server, once the lobby's direct connect attempt succeeds
  direct,
}

enum _EventType {
  socketError,
  socketConnected,
  socketData,
  connectSuccess,
  connectFailure,
  relay,
  system,
  meshSystem,
  meshRelay
}

class _Event {
  _EventType type;
  String message;
  int? netId;
  Uint8List? data;

  _Event({required this.type, this.message = "", this.netId, this.data});

  @override
  String toString() {
    return "_Event({type: $type, netId: $netId, message:$message, data: $data})";
  }
}

class _UDPPacket {
  _UDPPacket(Uint8List inData, int inChannel, int packetId, int netId) {
    _lastTimeSent = _clock.elapsed;
    _timeSinceFirstSend = _clock.elapsed;
    _timeInterval = inChannel <= 1
        ? 50
        : inChannel == 2
            ? 150
            : 250; // ms
    _rawData = inData;
    _id = packetId;
    _netId = netId;
  }

  void updateTimeIntervalSent() {
    _lastTimeSent = _clock.elapsed;
    _timeInterval = min((timeInterval * 1.25).toInt(),
        RelayComms._MAX_RELIABLE_RESEND_INTERVAL);
  }

  Duration _timeSinceFirstSend = _clock.elapsed;
  Duration _lastTimeSent = _clock.elapsed;
  late int _timeInterval;
  late Uint8List _rawData;
  late int _id;
  int? _netId;

  Duration get timeSinceFirstSend => _timeSinceFirstSend;
  Duration get lastTimeSent => _lastTimeSent;
  int get timeInterval => _timeInterval;
  Uint8List get rawData => _rawData;
  int get id => _id;
  int? get netId => _netId;
}
