// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '/src/braincloud_client.dart';
import '/src/internal/operation_param.dart';
import '/src/internal/server_call.dart';
import '/src/internal/service_name.dart';
import '/src/internal/service_operation.dart';
import '/src/server_callback.dart';
import 'direct_packet.dart';
import 'direct_udp.dart';
import 'nat_probe.dart';
import 'stun_client.dart';

const bool _kIsWeb = bool.fromEnvironment('dart.library.js_interop');

// monotonic, for deadlines
final Stopwatch _clock = Stopwatch()..start();

/// One peer in a direct connect attempt.
class DirectPeer {
  final String cxId;
  final int netId;

  /// Where the peer may be reached, from its DIRECT_CONNECT_CANDIDATES.
  final List<StunEndpoint> candidates = [];

  /// Where to send to the peer: the source of its latest authenticated datagram.
  StunEndpoint? address;

  // The epoch count and sequence of the datagram address came from
  bool _addressFromDatagram = false;
  int _addressEpochCount = 0;
  int _addressSequence = 0;
  bool get addressFromDatagram => _addressFromDatagram;
  int get addressEpochCount => _addressEpochCount;
  int get addressSequence => _addressSequence;

  /// Carries an address's provenance into a copy, as the mesh's resume ticket does.
  void restoreAddressProvenance(bool fromDatagram, int epochCount, int sequence) {
    _addressFromDatagram = fromDatagram;
    _addressEpochCount = epochCount;
    _addressSequence = sequence;
  }

  /// True once a PUNCH_ACK from the peer has opened: a full round trip.
  bool reached = false;

  /// The round trip of the punch that reached the peer, in milliseconds, or -1.
  int roundTripMs = -1;

  // Non-candidate addresses the peer's punches came from, and the punches each is still owed
  final Map<StunEndpoint, int> triggered = {};

  DirectPeer(this.cxId, this.netId);

  /// Moves [address] to [from] only if this datagram is newer than the one it came from.
  void moveAddress(StunEndpoint from, Uint8List epoch, int sequence) {
    final count = DirectPacket.epochCount(epoch);
    if (_addressFromDatagram &&
        (count < _addressEpochCount ||
            (count == _addressEpochCount && !DirectPacket.sequenceAfter(sequence, _addressSequence)))) {
      return;
    }
    address = from;
    _addressFromDatagram = true;
    _addressEpochCount = count;
    _addressSequence = sequence;
  }
}

/// brainCloud's owner of a lobby whose connection has been taken over, followed from its events.
class DirectLobbyOwner {
  String? cxId;
  DirectLobbyOwner(this.cxId);
}

/// A successful attempt's socket, keys and peers, for the connection that takes it over.
class DirectConnection {
  final String lobbyId;
  final DirectUdp socket;
  final DirectSession session;
  final String? ownerCxId;
  final List<DirectPeer> peers;

  /// From the direct ROOM_READY: how often the owner keeps the lobby alive, or 0.
  final int keepAliveRateSecs;

  /// Resuming a left match: senders restart in a new epoch so peers take it back.
  bool resumed = false;

  /// Followed from lobby events after the handover; see C# DirectConnection.LobbyOwnerCxId.
  final DirectLobbyOwner lobbyOwner;

  DirectConnection(this.lobbyId, this.socket, this.session, this.ownerCxId, this.peers, this.keepAliveRateSecs)
      : lobbyOwner = DirectLobbyOwner(ownerCxId);

  String? get lobbyOwnerCxId => lobbyOwner.cxId;
  set lobbyOwnerCxId(String? value) => lobbyOwner.cxId = value;
}

enum DirectAttemptState {
  /// No attempt, or the last one was handed over.
  none,

  /// Opening the socket, asking STUN, sending this player's addresses.
  gathering,

  /// Punching the peers.
  punching,

  /// Every peer was reached and reported; waiting for the connection to take over.
  connected,

  /// Not every peer was reached, the attempt was refused, or brainCloud gave it up.
  failed,
}

class _Punch {
  final DirectPeer peer;
  final int sentAtMs;
  _Punch(this.peer, this.sentAtMs);
}

class _Gathered {
  final int attempt;
  StunEndpoint? public;
  List<InternetAddress> local = [];
  String? detail;
  _Gathered(this.attempt);
}

/// This player's part in a lobby's direct connect attempt: gather addresses, exchange them, punch
/// every peer, report which were reached. A port of the C# DirectConnector.
class DirectConnector {
  static const int PUNCH = 16;
  static const int PUNCH_ACK = 17;
  static const String CANDIDATE_HOST = 'host';
  static const String CANDIDATE_SRFLX = 'srflx';

  /// How often each address of a peer not yet reached is punched.
  static const int PUNCH_INTERVAL_MS = 100;

  /// Report this long before brainCloud's own timeout, so the fallback starts on the report.
  static const int REPORT_MARGIN_MS = 1000;
  static const int MIN_PUNCH_BUDGET_MS = 1000;

  /// brainCloud takes at most this many candidates from a player.
  static const int MAX_CANDIDATES = 16;

  /// How long a successful attempt's socket stays open with nothing taking it over.
  static const int CONNECTED_IDLE_MS = 60000;

  /// A PUNCH_ACK is only matched to a punch sent this recently.
  static const int PUNCH_RECORD_MS = 5000;

  /// Punches earned by a non-candidate address a peer's punch came from (like ICE triggered checks).
  static const int TRIGGERED_PUNCHES = 5;

  /// Punch interval while awaiting takeover, so routers keep the mapping.
  static const int KEEP_MAPPING_MS = 5000;

  /// Net ids the relay protocol can address.
  static const int MAX_NET_IDS = 40;

  // The only datagram exchanged: a sealed 5-byte PUNCH or PUNCH_ACK
  static const int _PUNCH_DATAGRAM_LENGTH = DirectPacket.OVERHEAD + 5;
  static const int _MAX_EARLY_PEERS = 64;
  static const int _MAX_RECEIVES_PER_UPDATE = 256;

  final BrainCloudClient? _clientRef;
  final NatProbe? _probe;
  final void Function(ServerCall) _send;

  DirectAttemptState _state = DirectAttemptState.none;
  int _attempt = 0;
  String? _lobbyId;
  String? _ownerCxId;
  DirectSession? _session;
  DirectUdp? _socket;
  final Map<String, DirectPeer> _peers = {}; // by cxId
  final Map<int, DirectPeer> _peersByNetId = {};
  // Candidates that came before this player's DIRECT_CONNECT, by sender: lobby and addresses
  final Map<String, (String, List<StunEndpoint>)> _early = {};
  final Map<int, _Punch> _punches = {};
  int _nextPunchId = 0;
  int _deadlineMs = 0;
  int _lastPunchMs = 0;
  int _connectedAtMs = 0;
  bool _reported = false;
  bool _roomReady = false;
  int _keepAliveRateSecs = 0;
  String? _lobbyOwnerCxId;
  final List<String> _unusablePeers = [];
  String? _handedOverLobbyId;
  DirectLobbyOwner? _handedOverOwner;
  int _lastKeepMappingMs = 0;
  _Gathered? _gathered;

  /// [send] is for the unit tests: it receives each call instead of the client, which may be null.
  DirectConnector(BrainCloudClient? client, NatProbe? probe, [void Function(ServerCall)? send])
      : _clientRef = client,
        _probe = probe,
        _send = send ?? client!.sendRequest,
        // Sending to a local address may trigger iOS's local network permission prompt
        includeLocalAddresses = _kIsWeb || !Platform.isIOS;

  /// Offer local-network addresses, so players behind the same router can connect.
  bool includeLocalAddresses;

  DirectAttemptState get state => _state;

  /// For tools that run the attempt themselves: the connector stays out and passes every event on.
  bool standAside = false;

  /// The peers of the current or last attempt.
  Iterable<DirectPeer> get peers => _peers.values;

  /// For the tests: the local addresses to offer, in place of the machine's own.
  @visibleForTesting
  List<InternetAddress> Function()? localAddressesForTests;

  /// For the tests: the punching time allowed, in place of the one DIRECT_CONNECT gives.
  @visibleForTesting
  int punchBudgetMsForTests = 0;

  /// For the tests: how often a connected attempt punches its peers, in place of KEEP_MAPPING_MS.
  @visibleForTesting
  int keepMappingMsForTests = 0;

  /// For the tests: how long a punch is remembered, in place of PUNCH_RECORD_MS.
  @visibleForTesting
  int punchRecordMsForTests = 0;

  /// For the tests: the socket's port, once it is open.
  int get port => _socket?.port ?? 0;

  /// For the tests: the attempt's socket, while it has one.
  @visibleForTesting
  DirectUdp? get socketForTests => _socket;

  /// For the tests: how many received datagrams were opened.
  @visibleForTesting
  int datagramsOpened = 0;

  /// For the tests: how many punches are remembered.
  int get punchesRemembered => _punches.length;

  /// Last log line, even with logging off. Never has addresses.
  String? lastNote;

  String? get lobbyId => _lobbyId;

  /// -1 outside gathering/punching.
  int get msLeft {
    if (_state != DirectAttemptState.gathering && _state != DirectAttemptState.punching) return -1;
    return math.max(0, _deadlineMs - _nowMs);
  }

  static int get _nowMs => _clock.elapsedMilliseconds;

  void _log(String message) {
    lastNote = message;
    if (_clientRef?.loggingEnabled ?? false) _clientRef!.log('Direct connect: $message');
  }

  /// Any DIRECT_CONNECT* event, any case.
  static bool isDirectConnectEvent(String? operation) =>
      operation != null && operation.toUpperCase().startsWith(ServiceOperation.directConnect.value);

  /// Takes an RTT event before the game's callbacks; true means it is the library's alone.
  /// [message] is the whole RTT message ({service, operation, data}); a DIRECT_CONNECT passed on
  /// has its pair keys removed in place.
  bool filterEvent(String? service, String? operation, Map<String, dynamic>? message) {
    if (service?.toLowerCase() != 'lobby' || operation == null) return false;
    final data = _mapOf(message?['data']);
    final upper = operation.toUpperCase();
    if (upper == ServiceOperation.roomReady.value) {
      // Noted, and passed on: the game connects from it
      if (!standAside) onRoomReady(data);
      return false;
    }
    if (!standAside &&
        (_handedOverOwner != null || _state == DirectAttemptState.connected) &&
        !isDirectConnectEvent(operation)) {
      _noteLobbyOwner(data);
      return false;
    }
    if (!isDirectConnectEvent(operation)) return false;
    if (onLobbyEvent(upper, data)) return true;
    // The game sees DIRECT_CONNECT without pair keys, unless a tool is playing the attempt
    if (upper == ServiceOperation.directConnect.value && !standAside) removePairKeys(message);
    return false;
  }

  /// Takes a direct connect lobby event; true means the game must not see it.
  bool onLobbyEvent(String operation, Map<String, dynamic>? data) {
    if (data == null || standAside) return false;
    if (operation == ServiceOperation.directConnect.value) {
      _onDirectConnect(data);
      return false;
    }
    if (operation == ServiceOperation.directConnectCandidates.value) {
      _onCandidates(data);
      return true;
    }
    if (operation == ServiceOperation.directConnectFailed.value) {
      if (_str(data, 'lobbyId') == _lobbyId && _state != DirectAttemptState.none) {
        _log("brainCloud gave the attempt up (${_str(data, 'reason')}); the lobby will use its server");
        // Nothing more to report or to punch for
        _reported = true;
        _fail();
      }
      return false;
    }
    return false;
  }

  /// The RTT connection was lost: an attempt in progress cannot report, so it ends.
  void onRttDisconnected() {
    if (_state == DirectAttemptState.gathering ||
        _state == DirectAttemptState.punching ||
        _state == DirectAttemptState.connected) {
      _fail();
    }
    _early.clear();
  }

  /// A direct ROOM_READY for the connected attempt's lobby allows takeover; one naming a server closes it.
  void onRoomReady(Map<String, dynamic>? data) {
    if (data == null || _state != DirectAttemptState.connected || _str(data, 'lobbyId') != _lobbyId) return;
    final connectData = _mapOf(data['connectData']);
    if (connectData != null && _str(connectData, 'type') == 'direct') {
      _roomReady = true;
      _keepAliveRateSecs = math.max(0, _integer(connectData, 'keepAliveRateSecs', 0));
      // Waiting for the game to connect from it
      _connectedAtMs = _nowMs;
    } else {
      _log("the lobby is using a server after all; closing the attempt's socket");
      _fail();
    }
  }

  /// Hands over a successful attempt for [lobbyId] and ends it; null until its direct ROOM_READY.
  DirectConnection? takeConnection(String? lobbyId) {
    if (_state != DirectAttemptState.connected || !_roomReady || lobbyId != _lobbyId) return null;
    final connection =
        DirectConnection(_lobbyId!, _socket!, _session!, _ownerCxId, List.of(_peers.values), _keepAliveRateSecs);
    if (_lobbyOwnerCxId != null) connection.lobbyOwnerCxId = _lobbyOwnerCxId;
    _handedOverLobbyId = _lobbyId;
    _handedOverOwner = connection.lobbyOwner;
    _socket = null;
    _session = null;
    _punches.clear();
    _state = DirectAttemptState.none;
    ++_attempt;
    return connection;
  }

  void _noteLobbyOwner(Map<String, dynamic>? data) {
    final lobbyId = _str(data, 'lobbyId');
    final owner = _str(_mapOf(data?['lobby']), 'ownerCxId');
    if (lobbyId == null || owner == null) return;
    if (_handedOverOwner != null && lobbyId == _handedOverLobbyId) _handedOverOwner!.cxId = owner;
    if (_state == DirectAttemptState.connected && lobbyId == _lobbyId) _lobbyOwnerCxId = owner;
  }

  // ---- DIRECT_CONNECT ----

  void _onDirectConnect(Map<String, dynamic> data) {
    // A new attempt replaces any earlier one
    _close();
    ++_attempt;
    _peers.clear();
    _peersByNetId.clear();
    _punches.clear();
    _reported = false;
    _roomReady = false;
    _keepAliveRateSecs = 0;
    _lobbyId = _str(data, 'lobbyId');
    _ownerCxId = _str(data, 'ownerCxId');
    _lobbyOwnerCxId = null;
    final cipher = _str(data, 'cipher');
    final timeoutSecs = _integer(data, 'timeoutSecs', 0);
    final myNetId = _integer(data, 'netId', -1);

    final pairKeys = <int, Uint8List>{};
    var everyPeerHasAKey = true;
    _unusablePeers.clear();
    for (final entry in _objects(data, 'peers')) {
      final cxId = _str(entry, 'cxId');
      final netId = _integer(entry, 'netId', -1);
      // A net id the relay protocol cannot address, or one already taken
      if (cxId == null ||
          netId < 0 ||
          netId >= MAX_NET_IDS ||
          _peers.containsKey(cxId) ||
          _peersByNetId.containsKey(netId)) {
        // Reported as not reached with the others, so brainCloud is not left waiting on it
        if (cxId != null && !_peers.containsKey(cxId) && !_unusablePeers.contains(cxId)) _unusablePeers.add(cxId);
        continue;
      }
      final peer = DirectPeer(cxId, netId);
      _peers[cxId] = peer;
      _peersByNetId[netId] = peer;
      final key = _base64(_str(entry, 'pairKey'));
      if (key != null && key.length == DirectPacket.PAIR_KEY_LENGTH) {
        pairKeys[netId] = key;
      } else {
        everyPeerHasAKey = false;
      }
    }
    _state = DirectAttemptState.gathering;

    String? refusal;
    if (_kIsWeb) refusal = 'the web has no UDP sockets';
    if (refusal == null && !(_probe?.enabled ?? false)) refusal = 'direct connect is turned off';
    if (refusal == null && _lobbyId == null) refusal = 'DIRECT_CONNECT named no lobby';
    if (refusal == null && _peers.isEmpty) refusal = 'DIRECT_CONNECT named no peers';
    if (refusal == null && !DirectPacket.isSupported(cipher)) {
      refusal = 'this library does not support the cipher ${cipher ?? "(none)"}';
    }
    if (refusal == null && !everyPeerHasAKey) refusal = 'a peer came without a usable pairKey';
    if (refusal == null && (myNetId < 0 || myNetId >= MAX_NET_IDS)) {
      refusal = "this player's net id is not usable: $myNetId";
    }
    if (refusal == null && _unusablePeers.isNotEmpty) refusal = "a peer's net id is not usable";
    if (refusal == null) {
      try {
        _session = DirectSession(cipher, myNetId, pairKeys);
        // The session keeps its own copies
        for (final key in pairKeys.values) {
          key.fillRange(0, key.length, 0);
        }
      } on ArgumentError catch (e) {
        refusal = "the attempt's details are not usable: ${e.message}";
      }
    }
    if (refusal != null) {
      _log('$refusal, so every peer is reported as not reached');
      _report();
      _fail();
      return;
    }

    final budgetMs = punchBudgetMsForTests > 0
        ? punchBudgetMsForTests
        : math.max(MIN_PUNCH_BUDGET_MS, timeoutSecs * 1000 - REPORT_MARGIN_MS);
    _deadlineMs = _nowMs + budgetMs;
    _log('lobby $_lobbyId: net id $myNetId, ${_peers.length} peer(s), cipher $cipher, $budgetMs ms to connect');
    _gather(_attempt);
  }

  /// Opens the socket and asks STUN for its public address; finishGathering takes the result.
  void _gather(int attempt) async {
    final gathered = _Gathered(attempt);
    final probe = _probe;
    final host = probe?.stunHost;
    final port = probe?.stunPort ?? 0;
    final token = probe?.stunToken;
    final includeLocal = includeLocalAddresses;
    final localForTests = localAddressesForTests;

    DirectUdp socket;
    try {
      socket = await DirectUdp.bind();
    } catch (e) {
      if (attempt != _attempt) return;
      _log('could not open a UDP socket (${DirectUdp.describeError(e)}), so every peer is reported as not reached');
      _report();
      _fail();
      return;
    }
    // A newer attempt, or none: this socket is nobody's
    if (attempt != _attempt || _state != DirectAttemptState.gathering) {
      socket.close();
      return;
    }
    _socket = socket;

    try {
      if (host != null && host.isNotEmpty) {
        final resolved = await NatProbe.resolve(host, port);
        if (resolved.servers.isNotEmpty && !socket.isClosed) {
          // One address is enough here: the mapping was classified by the network test
          final results =
              await StunClient.probe(socket, resolved.servers.sublist(0, 1), token, attempts: 2, firstTimeoutMs: 300);
          for (final result in results) {
            if (result.mapped != null) {
              gathered.public = result.mapped;
            } else {
              gathered.detail = result.error;
            }
          }
        }
      }
    } catch (e) {
      gathered.detail = DirectUdp.describeError(e);
    }
    if (includeLocal) {
      try {
        gathered.local = localForTests != null ? localForTests() : await _localAddresses();
      } catch (e) {
        gathered.detail = '${gathered.detail != null ? "${gathered.detail}; " : ""}local addresses: ${DirectUdp.describeError(e)}';
      }
    }
    // Only the current attempt's result: an earlier one's must not replace it
    if (attempt == _attempt && _socket == socket) _gathered = gathered;
  }

  /// This machine's LAN-usable IPv4 addresses.
  static Future<List<InternetAddress>> _localAddresses() async {
    final addresses = <InternetAddress>[];
    for (final nic in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      for (final address in nic.addresses) {
        if (_isUsableLocal(address) && !addresses.contains(address)) addresses.add(address);
      }
    }
    return addresses;
  }

  static bool _isUsableLocal(InternetAddress address) {
    if (address.type != InternetAddressType.IPv4 || address.isLoopback) return false;
    final b = address.rawAddress;
    return !(b[0] == 169 && b[1] == 254) && b[0] != 0; // link-local, unspecified
  }

  /// Sends this player's addresses once gathering is done, and starts punching.
  void _finishGathering() {
    final gathered = _gathered;
    if (gathered == null) return;
    _gathered = null;
    if (gathered.attempt != _attempt) return;

    final mine = <Map<String, dynamic>>[];
    final public = gathered.public;
    if (public != null) mine.add(_candidate(CANDIDATE_SRFLX, public.address, public.port));
    for (final local in gathered.local) {
      if (mine.length >= MAX_CANDIDATES) break;
      if (public != null && local == public.address && port == public.port) continue;
      mine.add(_candidate(CANDIDATE_HOST, local, port));
    }
    if (public == null) {
      _log('STUN gave no public address for the socket'
          '${gathered.detail != null ? " (${gathered.detail})" : ""}; offering local addresses only');
    }
    if (mine.isEmpty) {
      _log('no address to offer, so every peer is reported as not reached');
      _report();
      _fail();
      return;
    }

    _post(
        ServiceOperation.sendDirectConnectCandidates,
        {OperationParam.lobbyIdentifier.value: _lobbyId, OperationParam.lobbyCandidates.value: mine},
        "sending this player's addresses failed: ");
    _log('sent ${mine.length} address(es); punching');

    // Candidates that came before DIRECT_CONNECT, for this lobby
    _early.forEach((from, early) {
      final peer = _peers[from];
      if (early.$1 == _lobbyId && peer != null) _addCandidates(peer, early.$2);
    });
    _early.clear();
    // What arrived while gathering was STUN's, or punches whose peers will punch again
    _socket?.clear();
    _state = DirectAttemptState.punching;
    _lastPunchMs = _nowMs - PUNCH_INTERVAL_MS;
  }

  static Map<String, dynamic> _candidate(String type, InternetAddress address, int port) =>
      {'type': type, 'ip': address.address, 'port': port};

  // ---- DIRECT_CONNECT_CANDIDATES ----

  void _onCandidates(Map<String, dynamic> data) {
    final from = _str(data, 'cxId');
    if (from == null) return;
    final addresses = <StunEndpoint>[];
    for (final entry in _objects(data, 'candidates')) {
      final port = _integer(entry, 'port', 0);
      // IPv4 only, for now; the socket is IPv4
      final ip = InternetAddress.tryParse(_str(entry, 'ip') ?? '');
      if (ip != null && ip.type == InternetAddressType.IPv4 && port > 0 && port <= 65535) {
        addresses.add(StunEndpoint(ip, port));
      }
      if (addresses.length >= MAX_CANDIDATES) break;
    }

    final lobbyId = _str(data, 'lobbyId');
    final thisAttempt = lobbyId != null && lobbyId == _lobbyId;
    if (thisAttempt && _state == DirectAttemptState.punching) {
      // Only from a peer brainCloud named in DIRECT_CONNECT; brainCloud sets cxId
      final peer = _peers[from];
      if (peer != null) _addCandidates(peer, addresses);
    } else if (thisAttempt && _state == DirectAttemptState.connected) {
      // Every peer is reached already
    } else if (lobbyId != null && (_early.length < _MAX_EARLY_PEERS || _early.containsKey(from))) {
      // Sent only once, and can overtake DIRECT_CONNECT or arrive while gathering
      _early[from] = (lobbyId, addresses);
    }
  }

  static void _addCandidates(DirectPeer peer, List<StunEndpoint> addresses) {
    for (final address in addresses) {
      if (peer.candidates.length >= MAX_CANDIDATES) break;
      if (!peer.candidates.contains(address)) peer.candidates.add(address);
    }
  }

  // ---- update ----

  /// Called every frame from RTTComms.update().
  void update() {
    if (standAside) return;
    final socket = _socket;
    if (socket != null && socket.isDead) {
      _log('the UDP socket failed (${socket.lastError}), so every peer not reached yet is reported as not reached');
      _report();
      _fail();
      return;
    }
    switch (_state) {
      case DirectAttemptState.gathering:
        _finishGathering();
        if (_state == DirectAttemptState.gathering && _pastDeadline()) {
          _log('still gathering addresses at the deadline');
          _report();
          _fail();
        }
        break;

      case DirectAttemptState.punching:
        if (_probe != null && !_probe.enabled) {
          _log('direct connect was turned off during the attempt');
          _report();
          _fail();
          break;
        }
        _receive();
        if (_state != DirectAttemptState.punching) break;
        if (_allReached() || _pastDeadline()) {
          _report();
          if (_allReached()) {
            _state = DirectAttemptState.connected;
            _connectedAtMs = _nowMs;
            _lastKeepMappingMs = _connectedAtMs;
          } else {
            _fail();
          }
          break;
        }
        _punch();
        break;

      case DirectAttemptState.connected:
        // Peers may still be punching: keep answering until the connection takes over
        _receive();
        if (_state == DirectAttemptState.connected && _nowMs - _connectedAtMs > CONNECTED_IDLE_MS) {
          _log('nothing took the connection over; closing it');
          _fail();
          break;
        }
        _keepMappings();
        break;

      default:
        break;
    }
  }

  // Punches each peer at its address now and then while waiting, so the routers keep the path open
  void _keepMappings() {
    final now = _nowMs;
    if (now - _lastKeepMappingMs < (keepMappingMsForTests > 0 ? keepMappingMsForTests : KEEP_MAPPING_MS)) return;
    _lastKeepMappingMs = now;
    _prunePunches(now);
    for (final peer in _peers.values) {
      final address = peer.address;
      if (address != null) _punchAt(peer, address, now);
    }
  }

  bool _pastDeadline() => _nowMs - _deadlineMs >= 0;

  bool _allReached() => _peers.values.every((p) => p.reached);

  void _punch() {
    final now = _nowMs;
    if (now - _lastPunchMs < PUNCH_INTERVAL_MS) return;
    _lastPunchMs = now;
    _prunePunches(now);
    for (final peer in _peers.values) {
      if (peer.reached) continue;
      for (final address in peer.candidates) {
        _punchAt(peer, address, now);
      }
      // Addresses still owed punches; paid-up ones, and ones now candidates, are dropped
      for (final address in List.of(peer.triggered.keys)) {
        final owed = peer.triggered[address]!;
        if (owed <= 1 || peer.candidates.contains(address)) {
          peer.triggered.remove(address);
        } else {
          peer.triggered[address] = owed - 1;
        }
        if (owed >= 1 && !peer.candidates.contains(address)) _punchAt(peer, address, now);
      }
    }
  }

  void _punchAt(DirectPeer peer, StunEndpoint address, int now) {
    // Unroutable here, such as another network's local address: each failed send costs a rebind
    if (_socket?.sendFailedTo(address) ?? false) return;
    final id = _nextPunchId = (_nextPunchId + 1) & 0xFFFFFFFF;
    _punches[id] = _Punch(peer, now);
    _sendTo(peer, PUNCH, id, address);
  }

  void _prunePunches(int now) {
    final limit = punchRecordMsForTests > 0 ? punchRecordMsForTests : PUNCH_RECORD_MS;
    _punches.removeWhere((_, p) => now - p.sentAtMs > limit);
  }

  void _sendTo(DirectPeer peer, int type, int id, StunEndpoint address) {
    final session = _session, socket = _socket;
    if (session == null || socket == null) return;
    final packet = Uint8List.fromList([type, id >> 24, id >> 16, id >> 8, id]);
    socket.send(session.senderFor(peer.netId).seal(packet, 0, packet.length), address);
  }

  void _receive() {
    for (var i = 0; i < _MAX_RECEIVES_PER_UPDATE && _socket != null; ++i) {
      final d = _socket!.receive();
      if (d == null) return;
      _handle(d.data, StunEndpoint(d.address, d.port));
    }
  }

  void _handle(Uint8List datagram, StunEndpoint from) {
    // Only punches are exchanged here: anything else is dropped before any key is derived
    if (datagram.length != _PUNCH_DATAGRAM_LENGTH) return;
    final header = DirectPacket.tryReadHeader(datagram, datagram.length);
    if (header == null) return;
    final peer = _peersByNetId[header.sender];
    final session = _session;
    if (peer == null || session == null) return;
    ++datagramsOpened;
    final packet = session.receiverFor(header.sender).open(datagram, datagram.length);
    if (packet == null || packet.length != 5 || (packet[0] != PUNCH && packet[0] != PUNCH_ACK)) return;

    // Authenticated, so from the peer: send there from now on, unless a newer datagram moved it
    peer.moveAddress(from, header.epoch, header.sequence);
    final id = (packet[1] << 24) | (packet[2] << 16) | (packet[3] << 8) | packet[4];
    if (packet[0] == PUNCH) {
      // Answered even once the peer is reached: its own punches may still be getting through
      _sendTo(peer, PUNCH_ACK, id, from);
      // A punch from a non-candidate address earns TRIGGERED_PUNCHES punches, the first now.
      // Bounded, since anyone on the path can replay a punch; a repeat only renews the count.
      if (!peer.reached && !peer.candidates.contains(from)) {
        if (peer.triggered.containsKey(from)) {
          peer.triggered[from] = TRIGGERED_PUNCHES - 1;
        } else if (peer.triggered.length < MAX_CANDIDATES) {
          peer.triggered[from] = TRIGGERED_PUNCHES - 1;
          _punchAt(peer, from, _nowMs);
        }
      }
    } else if (packet[0] == PUNCH_ACK && !peer.reached) {
      final sent = _punches[id];
      if (sent == null || sent.peer != peer) return;
      peer.reached = true;
      peer.roundTripMs = _nowMs - sent.sentAtMs;
      _log('reached net id ${peer.netId}, round trip ${peer.roundTripMs} ms');
    }
  }

  /// Reports which peers were reached, once per attempt.
  void _report() {
    if (_reported || _lobbyId == null || (_peers.isEmpty && _unusablePeers.isEmpty)) return;
    _reported = true;
    final peers = <String, dynamic>{
      for (final peer in _peers.values) peer.cxId: peer.reached,
      for (final cxId in _unusablePeers) cxId: false,
    };
    _post(
        ServiceOperation.directConnectResult,
        {OperationParam.lobbyIdentifier.value: _lobbyId, OperationParam.lobbyPeers.value: peers},
        'reporting the result failed: ');
  }

  void _post(ServiceOperation operation, Map<String, dynamic> data, String failureLog) {
    final callback = ServerCallback((_) {}, (status, reasonCode, error) => _log('$failureLog$status $reasonCode $error'));
    _send(ServerCall(ServiceName.lobby, operation, data, callback));
  }

  void _fail() {
    _close();
    _punches.clear();
    _state = DirectAttemptState.failed;
  }

  void _close() {
    _session?.clear();
    _session = null;
    // Safe at any time in Dart: an abandoned STUN probe on it just sees no answer
    _socket?.close();
    _socket = null;
    _gathered = null;
  }

  // ---- JSON ----

  static String? _str(Map<String, dynamic>? data, String key) {
    final value = data?[key];
    return value is String ? value : null;
  }

  static int _integer(Map<String, dynamic>? data, String key, int fallback) {
    final value = data?[key];
    if (value is int) return value;
    if (value is double && value == value.floorToDouble() && value.abs() <= 0x7FFFFFFF) return value.toInt();
    return fallback;
  }

  static Map<String, dynamic>? _mapOf(Object? value) => value is Map<String, dynamic> ? value : null;

  static Iterable<Map<String, dynamic>> _objects(Map<String, dynamic>? data, String key) {
    final value = data?[key];
    return value is List ? value.whereType<Map<String, dynamic>>() : const [];
  }

  static Uint8List? _base64(String? value) {
    if (value == null) return null;
    try {
      return base64.decode(value);
    } on FormatException {
      return null;
    }
  }

  /// Removes the pair keys from an RTT lobby message, in place, before the game sees it.
  static void removePairKeys(Map<String, dynamic>? message) {
    for (final peer in _objects(_mapOf(message?['data']), 'peers')) {
      peer.remove('pairKey');
    }
  }

  static final RegExp _pairKeyJson = RegExp(r'"pairKey"\s*:\s*"[^"]*"');
  static final RegExp _candidatesJson = RegExp(r'"candidates"\s*:\s*\[[^\]]*\]');

  /// An RTT message safe to log: pair keys and other players' addresses redacted.
  static String redactForLog(String message) {
    var redacted = message;
    if (redacted.contains('"pairKey"')) redacted = redacted.replaceAll(_pairKeyJson, '"pairKey":"(redacted)"');
    if (redacted.contains('"candidates"')) {
      redacted = redacted.replaceAll(_candidatesJson, '"candidates":"(redacted)"');
    }
    return redacted;
  }
}
