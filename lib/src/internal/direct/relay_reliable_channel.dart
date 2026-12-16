// Copyright 2026 bitHeads, Inc. All Rights Reserved.
//----------------------------------------------------
// brainCloud client source code
//----------------------------------------------------

import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

enum ReceiveOutcome {
  accepted,

  /// Too many packets are held waiting for a missing one: drop the link.
  tooManyOutOfOrder,
}

/// Reliability for one relay link, as the C# RelayReliableChannel: packet ids and resends going out;
/// duplicate dropping and reordering coming in. Packets use relay framing: 2-byte length, control
/// byte, 8-byte header (2 bytes flags/channel/packet id, 6-byte mask with the sender's net id in the
/// low byte), payload. The mesh uses one per peer.
class RelayReliableChannel {
  static const int MAX_PACKET_ID = 0xFFF;
  static const int MAX_CHANNELS = 4;

  /// A reliable packet unacknowledged this long means the link is lost.
  static const int RELIABLE_GIVE_UP_MS = 10000;

  static const int _MAX_PACKET_ID_HISTORY = 60 * 10;
  // peerToPeer limits on what one peer can make this player hold
  static const int _MAX_PEER_STREAMS = 4096;
  static const int _MAX_PEER_HELD_PACKETS = 2 * _MAX_PACKET_ID_HISTORY;
  static const int _MAX_RELIABLE_RESEND_INTERVAL = 500;
  static const int _PACKET_LOWER_THRESHOLD = MAX_PACKET_ID * 25 ~/ 100;
  static const int _PACKET_HIGHER_THRESHOLD = MAX_PACKET_ID * 75 ~/ 100;

  final bool Function() _loggingEnabled;
  final void Function(String) _log;

  final Map<int, int> _sendPacketId = {};
  final Map<int, int> _recvPacketId = {};
  final Map<int, _Packet> _reliables = {};
  final Map<int, List<_Packet>> _orderedReliablePackets = {};
  final Set<int> _unorderedSeen = {};
  final Queue<int> _unorderedSeenOrder = Queue();
  int _heldCount = 0;
  final Set<int> _peerStreams = {};
  // Per channel: net id -> the packet id its ordered stream had reached when this player joined
  final List<Map<int, int>> _trackedPacketIds = List.generate(MAX_CHANNELS, (_) => {});

  RelayReliableChannel({bool Function()? loggingEnabled, void Function(String)? log})
      : _loggingEnabled = loggingEnabled ?? (() => false),
        _log = log ?? ((_) {});

  /// For a direct link with no relay server: drops repeated reliable unordered packets (a relay does
  /// this itself) and caps streams and held packets (exceeding returns tooManyOutOfOrder).
  bool peerToPeer = false;

  int get unacknowledgedCount => _reliables.length;

  /// Clears all link state, for a new connection.
  void reset() {
    _sendPacketId.clear();
    _recvPacketId.clear();
    _reliables.clear();
    _orderedReliablePackets.clear();
    _unorderedSeen.clear();
    _unorderedSeenOrder.clear();
    _heldCount = 0;
    _peerStreams.clear();
    clearTrackedPacketIds();
  }

  void clearTrackedPacketIds() {
    for (final tracked in _trackedPacketIds) {
      tracked.clear();
    }
  }

  // ---- outgoing ----

  /// Next packet id for a stream: the header without its packet id (flags, channel, player mask).
  int nextPacketId(int ackIdWithoutPacketId) {
    final packetId = _sendPacketId[ackIdWithoutPacketId] ?? 0;
    _sendPacketId[ackIdWithoutPacketId] = (packetId + 1) & MAX_PACKET_ID;
    return packetId;
  }

  /// Keeps a reliable packet (without its length prefix) to resend until acknowledged.
  /// [ackId] is the 8 header bytes as sent; an ACK echoes them.
  void trackReliable(int ackId, Uint8List packetData, int channel, int packetId, int nowMs) {
    _reliables[ackId] = _Packet(packetData, channel, packetId, 0, nowMs);
  }

  void acknowledge(int ackId) => _reliables.remove(ackId);

  /// Resends reliable packets that are due. False if one has gone unacknowledged too long.
  bool processResends(int nowMs, bool Function(Uint8List) send) {
    for (final packet in _reliables.values) {
      if (nowMs - packet.timeSinceFirstSend > RELIABLE_GIVE_UP_MS) return false;
      if (nowMs - packet.lastTimeSent > packet.timeInterval) {
        packet.updateTimeIntervalSent(nowMs);
        send(packet.rawData);
      }
    }
    return true;
  }

  // ---- incoming ----

  void setTrackedPacketId(int channel, int netId, int packetId) => _trackedPacketIds[channel][netId] = packetId;

  /// Delivers a received RELAY packet (with its length prefix) and any it releases, in order.
  /// Duplicates are dropped; early ordered packets are held until the gap fills.
  ReceiveOutcome receive(Uint8List data, void Function(int netId, Uint8List data) deliver) {
    final rh = (data[3] << 8) | data[4];
    final ackId = ByteData.sublistView(data, 3, 11).getUint64(0);
    final ackIdWithoutPacketId = ackId & ~(0xFFF << 48);
    final reliable = (rh & 0x8000) != 0;
    final ordered = (rh & 0x4000) != 0;
    final channel = (rh >> 12) & 0x3;
    var packetId = rh & 0xFFF;
    final netId = data[10];

    if (ordered) {
      if (peerToPeer && !_peerStreams.contains(ackIdWithoutPacketId)) {
        if (_peerStreams.length >= _MAX_PEER_STREAMS) return ReceiveOutcome.tooManyOutOfOrder;
        _peerStreams.add(ackIdWithoutPacketId);
      }

      var prevPacketId = _recvPacketId[ackIdWithoutPacketId] ?? MAX_PACKET_ID;
      final tracked = _trackedPacketIds[channel].remove(netId);
      if (tracked != null) {
        prevPacketId = tracked;
        if (_loggingEnabled()) {
          _log('Found tracked packetId for channel: $channel netId: $netId which was $prevPacketId');
        }
      }

      if (reliable) {
        if (packetLE(packetId, prevPacketId)) {
          // Already received: lower than the last confirmed packet id
          if (_loggingEnabled()) _log('Duplicated packet from $netId. got $packetId');
          return ReceiveOutcome.accepted;
        }

        final held = _orderedReliablePackets.putIfAbsent(ackIdWithoutPacketId, () => []);
        if (packetId != ((prevPacketId + 1) & MAX_PACKET_ID)) {
          if (held.length > _MAX_PACKET_ID_HISTORY || (peerToPeer && _heldCount >= _MAX_PEER_HELD_PACKETS)) {
            return ReceiveOutcome.tooManyOutOfOrder;
          }
          var insertIdx = 0;
          for (; insertIdx < held.length; ++insertIdx) {
            final packet = held[insertIdx];
            if (packet.id == packetId) {
              if (_loggingEnabled()) _log('Duplicated packet from $netId. got $packetId');
              return ReceiveOutcome.accepted;
            }
            if (packetLE(packetId, packet.id)) break;
          }
          held.insert(insertIdx, _Packet(data, channel, packetId, netId, 0));
          ++_heldCount;
          if (_loggingEnabled()) _log('Queuing out of order reliable from $netId. got $packetId');
          return ReceiveOutcome.accepted;
        }

        // In order: deliver it, then any held packets that follow
        _recvPacketId[ackIdWithoutPacketId] = packetId;
        deliver(netId, data);
        while (held.isNotEmpty) {
          final packet = held.first;
          if (packet.id != ((packetId + 1) & MAX_PACKET_ID)) break;
          deliver(packet.netId, packet.rawData);
          held.removeAt(0);
          --_heldCount;
          packetId = packet.id;
          _recvPacketId[ackIdWithoutPacketId] = packetId;
        }
        return ReceiveOutcome.accepted;
      } else {
        if (packetLE(packetId, prevPacketId)) {
          // Just drop out of order packets for unreliables
          if (_loggingEnabled()) {
            _log('Out of order packet from $netId. Expecting ${(prevPacketId + 1) & MAX_PACKET_ID}, got $packetId');
          }
          return ReceiveOutcome.accepted;
        }
        _recvPacketId[ackIdWithoutPacketId] = packetId;
      }
    } else if (reliable && peerToPeer) {
      // A repeated header is a resend whose ACK was lost
      if (!_unorderedSeen.add(ackId)) {
        if (_loggingEnabled()) _log('Duplicated packet from $netId. got $packetId');
        return ReceiveOutcome.accepted;
      }
      _unorderedSeenOrder.add(ackId);
      if (_unorderedSeenOrder.length > _MAX_PACKET_ID_HISTORY) {
        _unorderedSeen.remove(_unorderedSeenOrder.removeFirst());
      }
    }

    deliver(netId, data);
    return ReceiveOutcome.accepted;
  }

  /// True when packet id a is at or before b, allowing for wraparound.
  static bool packetLE(int a, int b) {
    if (a > _PACKET_HIGHER_THRESHOLD && b <= _PACKET_LOWER_THRESHOLD) return true;
    if (b > _PACKET_HIGHER_THRESHOLD && a <= _PACKET_LOWER_THRESHOLD) return false;
    return a <= b;
  }
}

class _Packet {
  final Uint8List rawData;
  final int id;
  final int netId;
  final int timeSinceFirstSend;
  int lastTimeSent;
  int timeInterval;

  _Packet(this.rawData, int channel, this.id, this.netId, int nowMs)
      : lastTimeSent = nowMs,
        timeSinceFirstSend = nowMs,
        timeInterval = channel <= 1 ? 50 : (channel == 2 ? 150 : 250);

  void updateTimeIntervalSent(int nowMs) {
    lastTimeSent = nowMs;
    timeInterval = math.min((timeInterval * 1.25).toInt(), RelayReliableChannel._MAX_RELIABLE_RESEND_INTERVAL);
  }
}
