// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '/src/braincloud_client.dart';
import '/src/internal/operation_param.dart';
import '/src/internal/server_call.dart';
import '/src/internal/service_name.dart';
import '/src/internal/service_operation.dart';
import '/src/server_callback.dart';
import 'direct_packet.dart';
import 'direct_udp.dart';
import 'stun_client.dart';

const bool _kIsWeb = bool.fromEnvironment('dart.library.js_interop');

/// What a network test found, in the form reported to brainCloud.
class NatReport {
  static const int VERSION = 1;

  /// StunClient.MAPPING_EIM, MAPPING_APDM or MAPPING_UNKNOWN.
  final String mapping;

  /// True when at least one STUN address answered over UDP.
  final bool udp;

  /// The public address STUN saw for the test socket, or null. Never sent to brainCloud.
  final StunEndpoint? publicAddress;

  /// Why the test found what it did, for the log.
  final String? detail;

  int generation = 0;

  NatReport(this.mapping, this.udp, this.publicAddress, this.detail);

  /// The natInfo for rttRegistration.SET_NAT_INFO. It holds no address.
  Map<String, dynamic> toNatInfo() => {
        'v': VERSION,
        'mapping': mapping,
        'udp': udp,
        // Most preferred first; brainCloud picks one every member lists
        'crypto': List<String>.of(DirectPacket.supportedCiphers),
      };
}

enum NatReportState { none, testing, sent, accepted, failed }

/// Tests the player's network for direct connect and reports it to brainCloud, once per RTT
/// connection, after connecting (a connection request clears any earlier report).
class NatProbe {
  final BrainCloudClient? _clientRef;
  final void Function(ServerCall) _send;
  bool _enabled = false;
  bool _rttConnected = false;
  bool _testedThisConnection = false;
  // A report is on the server for this connection, so turning off must withdraw it
  bool _testReported = false;
  int _generation = 0;
  // Counts withdrawals, so only the latest one's answer sets withdrawalState
  int _withdrawals = 0;

  String? _stunHost;
  int _stunPort = 0;
  Uint8List? _stunToken;

  // Finished tests waiting for update(); a list, as a test from an earlier connection can finish too
  final List<NatReport> _finished = [];

  /// [send] is for the unit tests: it receives each report instead of the client, which may be null.
  NatProbe(BrainCloudClient? client, [void Function(ServerCall)? send])
      : _clientRef = client,
        _send = send ?? client!.sendRequest;

  bool get _loggingEnabled => _clientRef?.loggingEnabled ?? false;

  /// The last report sent for the current connection while direct connect was on, or null.
  NatReport? lastReport;

  /// What became of [lastReport]. Turning direct connect off sets it back to none.
  NatReportState state = NatReportState.none;

  /// For the tests: what became of the last withdrawal.
  NatReportState withdrawalState = NatReportState.none;

  /// For the tests: how many finished tests update() has taken, sent or dropped.
  int resultsHandled = 0;

  /// True when the last connection request's response had a stun section, usable or not.
  bool stunSectionReceived = false;

  /// The STUN service from the last connection request, for a direct connect attempt's own socket.
  String? get stunHost => _stunHost;
  int get stunPort => _stunPort;
  Uint8List? get stunToken => _stunToken;

  /// Off by default. Turning it on while RTT is connected tests now; turning it off withdraws any
  /// report sent, so the player's lobbies stop qualifying at once.
  bool get enabled => _enabled;
  set enabled(bool value) {
    // No UDP in a browser: a web player never reports, so always uses the relay
    if (_kIsWeb) value = false;
    if (value == _enabled) return;
    _enabled = value;
    ++_generation;
    if (_enabled) {
      _start();
      return;
    }

    // Forget any test still running, and let a later switch back on test again
    _testedThisConnection = false;
    final reported = _testReported;
    _testReported = false;
    lastReport = null;
    state = NatReportState.none;
    // Not after logout: the server is dropping the connection, and the report with it
    if (_rttConnected && reported && (_clientRef == null || _clientRef.isAuthenticated())) {
      _withdraw();
    }
  }

  /// Takes the stun section of a REQUEST_CLIENT_CONNECTION response (null if absent).
  void setStunSection(Map<String, dynamic>? stun) {
    _stunHost = null;
    _stunPort = 0;
    _stunToken = null;
    stunSectionReceived = stun != null;
    if (stun == null) return;

    final host = stun['host'], port = stun['port'], token = stun['token'];
    if (host is String && port is int) {
      _stunHost = host;
      _stunPort = port;
    }
    if (token is String) {
      try {
        _stunToken = base64.decode(token);
      } on FormatException {
        // Without a usable token the service will not answer; the test reports that
        _stunToken = null;
      }
    }
  }

  void onRttConnected() {
    ++_generation;
    _rttConnected = true;
    _testedThisConnection = false;
    _testReported = false;
    lastReport = null;
    state = NatReportState.none;
    ++_withdrawals;
    withdrawalState = NatReportState.none;
    _start();
  }

  void onRttDisconnected() {
    ++_generation;
    _rttConnected = false;
    _testedThisConnection = false;
    // The server drops the report with the connection
    _testReported = false;
  }

  /// Sends a finished test's report. Called from RTTComms.update().
  void update() {
    if (_finished.isEmpty) return;
    resultsHandled += _finished.length;
    // Drop results from an earlier connection or from before direct connect was turned off
    NatReport? current;
    for (final f in _finished) {
      if (f.generation == _generation) current = f;
    }
    _finished.clear();
    if (current == null || !_rttConnected || !_enabled) return;

    _testReported = true;
    _sendReport(current);
  }

  void _sendReport(NatReport report) {
    // Once, even with logging off: authentication-only direct traffic should not be a surprise
    final missing = DirectCipher.takeChaCha20Poly1305MissingNote();
    if (missing != null) {
      _clientRef?.log('Direct connect: no encryption, so direct traffic is authenticated only (hmac-sha256): $missing',
          bypassLogEnabled: true);
    }
    if (_loggingEnabled) {
      final detail = report.detail;
      _clientRef!.log('Direct connect network report: mapping ${report.mapping}, UDP '
          '${report.udp ? "works" : "got no answer"}${detail == null || detail.isEmpty ? "" : " ($detail)"}');
    }

    lastReport = report;
    state = NatReportState.sent;
    final generation = _generation;
    _post(report, 'Direct connect network report failed: ', (accepted) {
      // Ignore answers for an earlier connection or from before turning off
      if (generation == _generation) state = accepted ? NatReportState.accepted : NatReportState.failed;
    });
  }

  /// Replaces the server's report with one that never qualifies. Leaves lastReport and state alone.
  void _withdraw() {
    if (_loggingEnabled) _clientRef!.log('Direct connect turned off: withdrawing the network report');
    withdrawalState = NatReportState.sent;
    final withdrawal = ++_withdrawals;
    _post(NatReport(StunClient.MAPPING_UNKNOWN, false, null, 'direct connect was turned off'),
        'Direct connect network report withdrawal failed: ', (accepted) {
      // Only the latest withdrawal on this connection
      if (withdrawal == _withdrawals) withdrawalState = accepted ? NatReportState.accepted : NatReportState.failed;
    });
  }

  void _post(NatReport report, String failureLog, void Function(bool) answered) {
    final data = {OperationParam.rttNatInfo.value: report.toNatInfo()};
    final callback = ServerCallback((response) => answered(true), (status, reasonCode, error) {
      answered(false);
      if (_loggingEnabled) _clientRef!.log('$failureLog$status $reasonCode $error');
    });
    _send(ServerCall(ServiceName.rttRegistration, ServiceOperation.setNatInfo, data, callback));
  }

  void _start() {
    if (_kIsWeb) return;
    final host = _stunHost;
    if (!_enabled || !_rttConnected || _testedThisConnection || host == null || host.isEmpty) return;
    _testedThisConnection = true;
    state = NatReportState.testing;

    final generation = _generation;
    final port = _stunPort;
    final token = _stunToken;
    () async {
      NatReport report;
      try {
        final resolved = await resolve(host, port);
        report = resolved.ipv6Only
            ? NatReport(StunClient.MAPPING_UNKNOWN, false, null,
                'the STUN host resolves to IPv6 addresses only, so this network looks IPv6-only; direct connect needs IPv4, so this player\'s lobbies will use the relay')
            : await measure(resolved.servers, token);
      } catch (e) {
        report = NatReport(StunClient.MAPPING_UNKNOWN, false, null, DirectUdp.describeError(e));
      }
      report.generation = generation;
      _finished.add(report);
    }();
  }

  /// Up to two IPv4 addresses for the STUN host (one per zone; classifying the NAT takes two).
  /// ipv6Only: the name gave only IPv6 addresses, as on an IPv6-only network.
  static Future<({List<StunEndpoint> servers, bool ipv6Only})> resolve(String host, int port) async {
    final servers = <StunEndpoint>[];
    final seen = <InternetAddress>{};
    var anyIPv6 = false;
    for (final address in await InternetAddress.lookup(host)) {
      if (address.type == InternetAddressType.IPv6) {
        anyIPv6 = true;
      } else if (address.type == InternetAddressType.IPv4 && servers.length < 2 && seen.add(address)) {
        servers.add(StunEndpoint(address, port));
      }
    }
    return (servers: servers, ipv6Only: servers.isEmpty && anyIPv6);
  }

  /// Probes each STUN address from one throwaway socket. Takes up to a few seconds.
  static Future<NatReport> measure(List<StunEndpoint> servers, Uint8List? token) async {
    if (servers.isEmpty) return NatReport(StunClient.MAPPING_UNKNOWN, false, null, 'the STUN host has no IPv4 address');
    final socket = await DirectUdp.bind();
    try {
      return summarize(await StunClient.probe(socket, servers, token));
    } finally {
      socket.close();
    }
  }

  /// The report for a probe's results, with the reason for anything missing.
  static NatReport summarize(List<StunResult> results) {
    StunEndpoint? publicAddress;
    var answered = 0, noRoute = 0;
    String? firstError;
    for (final result in results) {
      if (result.mapped != null) {
        ++answered;
        publicAddress ??= result.mapped;
      } else {
        firstError ??= result.error;
      }
      if (result.noRoute) ++noRoute;
    }
    var detail = '$answered of ${results.length} STUN addresses answered';
    if (answered < results.length && firstError != null) detail += '; $firstError';
    if (noRoute == results.length) {
      // Some IPv6-only networks still hand out IPv4 addresses for a name, then cannot reach them
      detail +=
          '. This network has no IPv4 route, so it looks IPv6-only; direct connect needs IPv4, so this player\'s lobbies will use the relay';
    }
    return NatReport(StunClient.classifyMapping(results), answered > 0, publicAddress, detail);
  }
}
