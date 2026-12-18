// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//
// Port of the C# TestDirectConnectReport: the network test against a brainCloud server. Skipped
// unless the deployment has a STUN service and the app's plan offers direct connect.

import 'dart:async';

import 'package:braincloud/braincloud.dart';
import 'package:braincloud/src/internal/direct/nat_probe.dart';
import 'package:test/test.dart';

import 'utils/test_base.dart';

main() {
  BCTest bcTest = BCTest();
  setUpAll(bcTest.setupBC);

  // The wrapper's timer runs update(), which sends the report and settles its answer
  Future<bool> untilSettled(NatReportState Function() state, int timeoutMs) async {
    final clock = Stopwatch()..start();
    while (clock.elapsedMilliseconds < timeoutMs) {
      final s = state();
      if (s == NatReportState.accepted || s == NatReportState.failed) return true;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return false;
  }

  test('report after RTT connects, and withdraw when turned off', () async {
    // Direct connect is only deployed on internal for now
    if (!bcTest.ids.url.contains('//api.internal.braincloudservers.com')) {
      markTestSkipped('Direct connect is only on internal for now');
      return;
    }
    final relay = bcTest.bcWrapper.relayService;
    final probe = bcTest.bcWrapper.brainCloudClient.rttComms.directConnectProbe;
    relay.enableDirectConnect(true);
    expect(relay.isDirectConnectEnabled(), isTrue);

    bcTest.bcWrapper.rttService.disableRTT();
    final connected = Completer<void>();
    bcTest.bcWrapper.rttService.enableRTT(
        connectiontype: RTTConnectionType.websocket,
        successCallback: (_) => connected.complete(),
        failureCallback: (response) => connected.completeError('enableRTT failed: $response'));
    await connected.future;

    if (!probe.stunSectionReceived) {
      relay.enableDirectConnect(false);
      markTestSkipped('The server sent no stun section: no STUN service here, or the plan has no direct connect');
      return;
    }
    expect(probe.state, isNot(NatReportState.none), reason: 'the server sent a stun section but no test started');
    expect(await untilSettled(() => probe.state, 10000), isTrue, reason: 'state ${probe.state}');
    expect(probe.state, NatReportState.accepted);
    expect(probe.lastReport, isNotNull);
    print('Network test: ${probe.lastReport!.mapping}, UDP ${probe.lastReport!.udp} (${probe.lastReport!.detail})');

    relay.enableDirectConnect(false);
    expect(relay.isDirectConnectEnabled(), isFalse);
    expect(probe.state, NatReportState.none);
    expect(probe.lastReport, isNull);
    expect(probe.withdrawalState, NatReportState.sent, reason: 'turning it off sends a withdrawal');
    expect(await untilSettled(() => probe.withdrawalState, 5000), isTrue);
    expect(probe.withdrawalState, NatReportState.accepted);

    bcTest.bcWrapper.rttService.disableRTT();
  });
}
