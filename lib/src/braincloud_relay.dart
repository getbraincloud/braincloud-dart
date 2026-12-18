// Copyright 2026 bitHeads, Inc. All Rights Reserved.
// ignore_for_file: public_member_api_docs, sort_constructors_first
import 'dart:convert';
import 'dart:typed_data';

import '/src/internal/relay_comms.dart'
    if (dart.library.js_interop) '/src/internal/relay_comms_web.dart';
import '/src/braincloud_client.dart';
import '/src/reason_codes.dart';
import '/src/server_callback.dart';

class BrainCloudRelay {
  final BrainCloudClient _clientRef;
  late RelayComms _commsLayer;

  static final int toAllPlayers = 0x000000FFFFFFFFFF;
  static final int maxPlayers = 40;
  static final int channelHighPriority_1 = 0;
  static final int channelHighPriority_2 = 1;
  static final int channelNormalPriority = 2;
  static final int channelLowPriority = 3;

  BrainCloudRelay(RelayComms inComms, this._clientRef) {
    _commsLayer = inComms;
  }

  /// Opts this player in to direct connect: players in a small relay lobby connect peer to peer
  /// instead of through a relay server. Off by default; always off on the web (no UDP).
  ///
  /// Lasts through RTT reconnects and logins until the client or wrapper is initialized again.
  /// While on, each RTT connect tests the network and reports it (never an address); turning it
  /// off withdraws the report, so the relay is used.
  void enableDirectConnect(bool enable) {
    _clientRef.rttComms.directConnectProbe.enabled = enable;
  }

  /// Returns true if this player takes part in direct connect.
  bool isDirectConnectEnabled() => _clientRef.rttComms.directConnectProbe.enabled;

  /// Whether direct connect offers this player's local-network addresses, so two players behind the
  /// same router can connect. On by default except on iOS, where it may prompt for local network
  /// access: enable it there only if the app has NSLocalNetworkUsageDescription.
  void setDirectConnectLocalAddresses(bool include) {
    _clientRef.rttComms.directConnector.includeLocalAddresses = include;
  }

  /// Returns true if direct connect offers this player's local-network addresses.
  bool getDirectConnectLocalAddresses() => _clientRef.rttComms.directConnector.includeLocalAddresses;

  /// Sends DIRECT_STATUS to the system callback: direct connect progress, for a loading screen or HUD.
  /// Off by default; ROOM_PROGRESS gives the coarse version without it.
  ///
  /// Sent on register, on change, and each second while timers move. No addresses.
  /// stage: None, Gathering, Punching, Reached (waiting for ROOM_READY), Failed (relay used), Connected.
  /// peers[].state: punching, reached; then waiting, connected, quiet (2s+ silent), left, lost.
  /// ```
  /// { op: "DIRECT_STATUS", enabled: true, networkTest: "Accepted", natMapping: "eim", udp: true,
  ///   stage: "Punching", lobbyId: "...", msLeft: 4200, lastEvent: "reached net id 1, round trip 12 ms",
  ///   peers: [ { profileId: "...", cxId: "...", netId: 1, state: "reached", rttMs: 12, silentMs: -1 } ] }
  /// ```
  void enableDirectStatus(bool enable) {
    _commsLayer.directStatusEnabled = enable;
  }

  /// Returns true if DIRECT_STATUS is sent to the system callback.
  bool isDirectStatusEnabled() => _commsLayer.directStatusEnabled;

  /// Use Ping() in order to properly calculate the Last ping received

  int getPing() => _commsLayer.getPing;

  /// et the lobby's owner profile Id.

  String get ownerProfileId => _commsLayer.getOwnerProfileId() ?? "";

  /// et the lobby's owner profile Id.

  String getOwnerProfileId() {
    return ownerProfileId;
  }

  /// Returns the profileId associated with a netId.

  String? getProfileIdForNetId(int netId) {
    return _commsLayer.getProfileIdForNetId(netId);
  }

  /// Returns the netId associated with a profileId.

  int getNetIdForProfileId(String profileId) {
    return _commsLayer.getNetIdForProfileId(profileId);
  }

  /// et the lobby's owner RTT connection Id.

  String get ownerCxId => _commsLayer.getOwnerCxId();

  /// et the lobby's owner profile Id.

  String getOwnerCxId() {
    return ownerCxId;
  }

  /// Returns the RTT connection Id associated with a netId.

  String getCxIdForNetId(int netId) {
    return _commsLayer.getCxIdForNetId(netId) ?? "";
  }

  /// Returns the netId associated with an RTT connection Id.

  int getNetIdForCxId(String cxId) {
    return _commsLayer.getNetIdForCxId(cxId);
  }

  /// Start off a connection, based off connection type to brainClouds Relay Servers.  Connect options come in from "ROOM_ASSIGNED" lobby callback

/// Start a connection, based on connection type to
/// brainClouds Relay Servers. Connect options come in
/// from ROOM_ASSIGNED lobby callback.
/// @param connectionType
/// @param host
/// @param port
/// @param passcode
/// @param lobbyId
///
/// @return Future<ServerResponse>
///
  void connect(
      {required RelayConnectionType connectionType,
      required RelayConnectOptions options,
      SuccessCallback? onSuccess,
      FailureCallback? onFailure}) {
    // This cannot be converted to use Future as these callack can be called multiple times.
    _commsLayer.connect(connectionType, options, onSuccess, onFailure);
  }

  /// True while connecting or connected peer to peer, without a relay server.
  bool isDirect() => _commsLayer.connectionType == RelayConnectionType.direct;

  /// The current transport: websocket, tcp or udp via a relay server, direct peer to peer, or
  /// invalid when not connecting or connected.
  RelayConnectionType get connectionType => _commsLayer.connectionType;

  /// Connects using a lobby's ROOM_READY event, for whichever kind of server the lobby launched:
  /// - Direct (connectData type "direct", see [enableDirectConnect]): peer to peer as direct.
  ///   [preferredType] and [useSsl] do not apply; traffic is protected with the lobby's cipher.
  /// - brainCloud relay and Edgegap: the port for [preferredType], with no fallback to another type.
  ///   With [useSsl] and websocket, the server's secureUrl.
  /// - GameLift and i3D: their one port, over WebSocket, whatever type was preferred.
  ///
  /// [useSsl] applies only to WebSocket and never falls back to insecure. [roomReady] is the event as
  /// the lobby callback received it: the whole message or its data, as a Map or JSON. An unusable
  /// event is reported to [onFailure] (403, RS_CLIENT_ERROR) before this returns.
  void connectFromRoomReady(
      {required RelayConnectionType preferredType,
      required bool useSsl,
      required Object? roomReady,
      SuccessCallback? onSuccess,
      FailureCallback? onFailure}) {
    final r = tryGetConnectOptionsFromRoomReady(preferredType: preferredType, useSsl: useSsl, roomReady: roomReady);
    if (!r.ok) {
      final message = _roomReadyErrorPrefix + r.error!;
      _clientRef.log(message);
      // Same status, reason and shape as the relay's own client-side errors
      onFailure?.call(403, ReasonCodes.rsClientError,
          {"status": 403, "reason_code": ReasonCodes.rsClientError, "status_message": message, "severity": "ERROR"});
      return;
    }
    connect(connectionType: r.connectionType, options: r.options!, onSuccess: onSuccess, onFailure: onFailure);
  }

  /// What [connectFromRoomReady] would connect with, without connecting, e.g. to log or adjust it
  /// before calling [connect]. Same rules as [connectFromRoomReady].
  RoomReadyConnectOptions tryGetConnectOptionsFromRoomReady(
      {required RelayConnectionType preferredType, required bool useSsl, required Object? roomReady}) {
    Object? event = roomReady;
    if (event is String) {
      try {
        event = jsonDecode(event);
      } catch (_) {
        event = null;
      }
    }
    return resolveRoomReady(preferredType, useSsl, event is Map ? event.cast<String, dynamic>() : null);
  }

  static const String _roomReadyErrorPrefix = "Relay: cannot connect from ROOM_READY: ";

  /// How to connect from a ROOM_READY event (whole, or its "data" object).
  static RoomReadyConnectOptions resolveRoomReady(
      RelayConnectionType preferredType, bool useSsl, Map<String, dynamic>? roomReady) {
    RoomReadyConnectOptions no(String error) => RoomReadyConnectOptions._(preferredType, null, error);
    if (roomReady == null) return no("no ROOM_READY event was given, or it is not a JSON object");

    final operation = roomReady["operation"];
    if (operation is String && operation != "ROOM_READY") return no("expected a ROOM_READY event, not $operation");
    final dataValue = roomReady["data"];
    final Map<String, dynamic> data = dataValue is Map ? dataValue.cast<String, dynamic>() : roomReady;

    final connectDataValue = data["connectData"];
    if (connectDataValue is! Map) return no("the event has no connectData");
    final connectData = connectDataValue.cast<String, dynamic>();
    final lobbyId = _nonEmpty(data["lobbyId"]);
    if (connectData["type"] == "direct") {
      // Peer to peer: no server, address or passcode, only the lobby id
      if (lobbyId == null) return no("the event has no lobbyId");
      return RoomReadyConnectOptions._(
          RelayConnectionType.direct, RelayConnectOptions(false, "", 0, "", lobbyId), null);
    }

    final address = _nonEmpty(connectData["address"]);
    final secureUrl = _nonEmpty(connectData["secureUrl"]);
    var portsValue = connectData["ports"];
    if (address == null || portsValue is! Map) {
      // WSS only needs secureUrl; the server may omit address/ports
      final wssOnly = useSsl && preferredType == RelayConnectionType.websocket && secureUrl != null;
      if (!wssOnly) return no("connectData has no address or ports");
      portsValue = <String, dynamic>{};
    }
    final ports = portsValue.cast<String, dynamic>();

    final RelayConnectionType connectionType;
    final String host;
    final int port;
    var ssl = false;
    final hostedPort = _port(ports, "gamelift") ?? _port(ports, "i3d");
    if (hostedPort != null) {
      // These hosts offer the relay on one port, over WebSocket without SSL
      if (useSsl) return no(_noSecureWebSocket);
      connectionType = RelayConnectionType.websocket;
      host = address!;
      port = hostedPort;
    } else if (useSsl && preferredType == RelayConnectionType.websocket) {
      // A complete wss:// URL, used as given. Only brainCloud relays send one.
      if (secureUrl == null) return no(_noSecureWebSocket);
      connectionType = preferredType;
      host = secureUrl;
      port = 0;
      ssl = true;
    } else {
      final String key;
      switch (preferredType) {
        case RelayConnectionType.websocket:
          key = "ws";
          break;
        case RelayConnectionType.tcp:
          key = "tcp";
          break;
        case RelayConnectionType.udp:
          key = "udp";
          break;
        default:
          return no("the preferred connection type must be WEBSOCKET, TCP or UDP, not ${preferredType.name.toUpperCase()}");
      }
      final p = _port(ports, key);
      if (p == null) return no("the server offers no $key port (it offers ${ports.keys.join(", ")})");
      connectionType = preferredType;
      host = address!;
      port = p;
    }

    // The relay checks both when it accepts the connection
    final passcode = _nonEmpty(data["passcode"]);
    if (passcode == null) return no("the event has no passcode");
    if (lobbyId == null) return no("the event has no lobbyId");
    return RoomReadyConnectOptions._(connectionType, RelayConnectOptions(ssl, host, port, passcode, lobbyId), null);
  }

  static const String _noSecureWebSocket =
      "a secure WebSocket was asked for, but this server offers none (secure relay connections are not enabled for this app, or not available from this host)";

  static String? _nonEmpty(Object? value) => value is String && value.isNotEmpty ? value : null;

  static int? _port(Map<String, dynamic> ports, String key) {
    final value = ports[key];
    final port = value is int
        ? value
        : value is double && value == value.floorToDouble()
            ? value.toInt()
            : value is String
                ? int.tryParse(value)
                : null;
    return port != null && port > 0 && port <= 65535 ? port : null;
  }

  /// Direct connect: retries peers lost to silence with this match's keys and addresses, no new attempt.
  /// Peers that left aren't retried. False outside a running direct match.
  /// A player that left mid-match can instead connect direct to the same lobby within 60 seconds,
  /// unless the match ended or it was the last to leave.
  bool resumeDirect() => _commsLayer.resumeDirect();

  /// Disconnects from the relay server
  ///
  /// @return Future<ServerResponse>
  ///

  void disconnect() {
    _commsLayer.disconnect();
  }

  /// Terminate the match instance by the owner.

/// Requests to end the current match on the relay server
///
/// @return Future<ServerResponse>
///
  void endMatch({required Map<String, dynamic> payload}) {
    _commsLayer.endMatch(payload);
  }

  /// Is Connected

  bool isConnected() {
    return _commsLayer.isConnected;
  }

  /// Register callback for relay messages coming from peers.
  ///
  /// @return Future<ServerResponse>
  ///

  void registerRelayCallback(RelayCallback inCallback) {
    _commsLayer.registerRelayCallback(inCallback);
  }

  /// Deregister the relay callback

  void deregisterRelayCallback() {
    _commsLayer.deregisterRelayCallback();
  }

  /// Register callback for RelayServer system messages.
  ///
  /// @return Future<ServerResponse>
  ///

  void registerSystemCallback(RelaySystemCallback inCallback) {
    _commsLayer.registerSystemCallback(inCallback);
  }

  /// Deregister the relay callback

  void deregisterSystemCallback() {
    _commsLayer.deregisterSystemCallback();
  }

  /// Send a packet to peer(s)

  /// Send a packet to peer(s)
  ///
  /// @param data Byte array for the data to send
  /// @param size Size of data in bytes
  /// @param toNetId The net id to send to, TO_ALL_PLAYERS to relay to all.
  /// @param reliable Send this reliable or not.
  /// @param ordered Receive this ordered or not.
  /// @param channel One of: (CHANNEL_HIGH_PRIORITY_1, CHANNEL_HIGH_PRIORITY_2, CHANNEL_NORMAL_PRIORITY, CHANNEL_LOW_PRIORITY)
  /// @return Future<ServerResponse>
  ///

  void send(Uint8List data, int toNetid,
      {bool reliable = true, bool ordered = true, int channel = 0}) {
    if (toNetid == toAllPlayers) {
      sendToAll(data, reliable: reliable, ordered: ordered, inChannel: channel);
    } else if (toNetid >= maxPlayers) {
      // Error. Invalid net id
      String error = "Invalid NetId: $toNetid";
      _commsLayer.queueError(error);
    } else {
      int playerMask = (1 << toNetid);
      _commsLayer.send(data, playerMask, reliable, ordered, channel);
    }
  }

  /// Send a packet to any players by using a mask

  /// Send a packet to any players by using a mask
  ///
  /// @param data Byte array for the data to send
  /// @param size Size of data in bytes
  /// @param playerMask Mask of the players to send to. 0001 = netId 0, 0010 = netId 1, etc. If you pass ALL_PLAYER_MASK you will be included and you will get an echo for your message. Use sendToAll instead, you will be filtered out. You can manually filter out by : ALL_PLAYER_MASK &= ~(1 << myNetId)
  /// @param reliable Send this reliable or not.
  /// @param ordered Receive this ordered or not.
  /// @param channel One of: (CHANNEL_HIGH_PRIORITY_1, CHANNEL_HIGH_PRIORITY_2, CHANNEL_NORMAL_PRIORITY, CHANNEL_LOW_PRIORITY)
  /// @return Future<ServerResponse>
  ///

  void sendToPlayers(Uint8List data,
      {required int playerMask,
      bool reliable = true,
      bool ordered = true,
      int channel = 0}) {
    _commsLayer.send(data, playerMask, reliable, ordered, channel);
  }

  /// Send a packet to all except yourself

  /// Send a packet to all except yourself
  ///
  /// @param data Byte array for the data to send
  /// @param size Size of data in bytes
  /// @param reliable Send this reliable or not.
  /// @param ordered Receive this ordered or not.
  /// @param channel One of: (CHANNEL_HIGH_PRIORITY_1, CHANNEL_HIGH_PRIORITY_2, CHANNEL_NORMAL_PRIORITY, CHANNEL_LOW_PRIORITY)
  /// @return Future<ServerResponse>
  ///

  void sendToAll(Uint8List data,
      {bool reliable = true, bool ordered = true, int inChannel = 0}) {
    var myProfileId = _clientRef.authenticationService.profileId;
    var myNetId = getNetIdForProfileId(myProfileId!);

    int myBit = 1 << myNetId;
    int myInvertedBits = ~myBit;
    int playerMask = toAllPlayers & myInvertedBits;
    _commsLayer.send(data, playerMask, reliable, ordered, inChannel);
  }

  /// Set the ping interval. Ping allows to keep the connection
  /// alive, but also inform the player of his current ping.
  /// The default is 1 second interval.
  ///
  /// @return Future<ServerResponse>
  ///

  void setPingInterval(int inIntervalSec) {
    _commsLayer.setPingInterval(inIntervalSec);
  }
}

/// What [BrainCloudRelay.tryGetConnectOptionsFromRoomReady] found: connect with [connectionType]
/// and [options] when [ok], otherwise [error] says why the event is unusable.
class RoomReadyConnectOptions {
  final RelayConnectionType connectionType;
  final RelayConnectOptions? options;
  final String? error;

  const RoomReadyConnectOptions._(this.connectionType, this.options, this.error);

  bool get ok => error == null;

  @override
  String toString() => ok ? "RoomReadyConnectOptions(${connectionType.name}, $options)" : "RoomReadyConnectOptions(error: $error)";
}

class RelayConnectOptions {
  bool ssl = true;
  String host;
  int port;
  String passcode;
  String lobbyId;

  RelayConnectOptions(
    this.ssl,
    this.host,
    this.port,
    this.passcode,
    this.lobbyId,
  );

  @override
  String toString() {
    return "RelayConnectOptions(ssl:$ssl, host:$host, port:$port, passcode:${passcode.isNotEmpty ? "**..**" : "<empty>"}, lobbyId:$lobbyId)";
  }
}
