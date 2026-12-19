import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:pure_live/core/utils/binary_writer.dart';

import 'package:pure_live/core/logging/core_log.dart';
import 'package:pure_live/core/models/live_message.dart';
import 'package:pure_live/core/network/web_socket_util.dart';
import 'package:pure_live/shared/platforms/live_danmaku.dart';
import 'package:pure_live/core/utils/i18n.dart';

class DouyuDanmaku implements LiveDanmaku {
  DouyuDanmaku({bool Function()? filterSuspectedAutomatedMessages})
    : _filterSuspectedAutomatedMessages = filterSuspectedAutomatedMessages ?? (() => false);

  /// The viewer's 过滤疑似机器弹幕 setting; read per message so a change applies
  /// at once.
  final bool Function() _filterSuspectedAutomatedMessages;

  @override
  int heartbeatTime = 45 * 1000;
  bool _connected = false;

  @override
  bool get isConnected => _connected;

  @override
  void markConnected() {
    _connected = true;
  }

  @override
  void markDisconnected() {
    _connected = false;
  }

  @override
  Function(LiveMessage msg)? onMessage;
  @override
  Function(String msg)? onReconnect;
  @override
  Function(String msg)? onClose;
  @override
  Function()? onReady;
  String serverUrl = "wss://danmuproxy.douyu.com:8506";

  WebScoketUtils? webScoketUtils;
  String _roomId = '';
  int _generation = 0;

  @visibleForTesting
  void debugSetRoomId(String roomId) => _roomId = roomId;

  @override
  Future start(dynamic args) async {
    final generation = ++_generation;
    await webScoketUtils?.close();
    webScoketUtils = null;
    if (generation != _generation) return;
    _roomId = args.toString();
    markDisconnected();
    webScoketUtils = WebScoketUtils(
      url: serverUrl,
      heartBeatTime: heartbeatTime,
      onMessage: (e) {
        if (generation == _generation) decodeMessage(e);
      },
      onReady: () {
        if (generation != _generation) return;
        markConnected();
        onReady?.call();
        joinRoom(args);
      },
      onHeartBeat: () {
        heartbeat();
      },
      onReconnect: () {
        if (generation != _generation) return;
        markDisconnected();
        onReconnect?.call(i18n('danmaku_status_reconnecting'));
      },
      onClose: (e) {
        if (generation != _generation) return;
        markDisconnected();
        onClose?.call(i18n('danmaku_status_server_failed_detail', args: {'detail': '$e'}));
      },
    );
    await webScoketUtils?.connect();
  }

  void joinRoom(dynamic roomId) {
    webScoketUtils?.sendMessage(serializeDouyu("type@=loginreq/roomid@=$roomId/"));
    webScoketUtils?.sendMessage(serializeDouyu("type@=joingroup/rid@=$roomId/gid@=-9999/"));
  }

  @override
  void heartbeat() {
    var data = serializeDouyu("type@=mrkl/");
    webScoketUtils?.sendMessage(data);
  }

  @override
  Future stop() async {
    _generation++;
    markDisconnected();
    onMessage = null;
    onReconnect = null;
    onClose = null;
    onReady = null;
    await webScoketUtils?.close();
    webScoketUtils = null;
  }

  void decodeMessage(List<int> data) {
    for (final result in deserializeDouyuPackets(data)) {
      try {
        final jsonData = sttToJObject(result);
        if (jsonData is! Map) continue;

        final type = jsonData["type"]?.toString();
        LiveMessage? liveMsg;
        if (type == "rss" && jsonData["ss"]?.toString() == "0") {
          // The room says the stream stopped. Say so, but keep the socket:
          // Douyu also sends this during short interruptions, and stopping the
          // engine here left the room without danmaku for good once the stream
          // came back.
          final packetRoomId = jsonData['rid']?.toString() ?? '';
          if (packetRoomId.isNotEmpty && _roomId.isNotEmpty && packetRoomId != _roomId) continue;
          liveMsg = LiveMessage(
            type: LiveMessageType.notice,
            userName: '',
            message: i18n('danmaku_notice_live_ended'),
            color: LiveMessageColor.white,
          );
        } else if (type == "chatmsg") {
          final packetRoomId = jsonData['rid']?.toString() ?? '';
          if (packetRoomId.isNotEmpty && _roomId.isNotEmpty && packetRoomId != _roomId) continue;
          final text = jsonData["txt"]?.toString() ?? '';
          if (text.isEmpty) continue;
          final isSuspectedAutomated = jsonData['dms'] == null && jsonData['if']?.toString() != '1';
          if (isSuspectedAutomated && _filterSuspectedAutomatedMessages()) continue;
          final col = int.tryParse(jsonData["col"]?.toString() ?? '') ?? 0;
          final rawTimestamp = int.tryParse(jsonData['cst']?.toString() ?? '');
          final sentAt = rawTimestamp == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(rawTimestamp > 100000000000 ? rawTimestamp : rawTimestamp * 1000);
          final messageId = jsonData['cid']?.toString() ?? '';
          liveMsg = LiveMessage(
            type: LiveMessageType.chat,
            userName: jsonData["nn"]?.toString() ?? '',
            userId: jsonData['uid']?.toString() ?? '',
            message: text,
            color: getColor(col),
            messageId: messageId.isEmpty ? '' : 'douyu:$messageId',
            sentAt: sentAt,
          );
        } else if (type == "comm_chatmsg") {
          liveMsg = _parseCommonSuperChat(jsonData);
        } else if (type == "voice_trlt") {
          for (final message in _parseVoiceSuperChats(jsonData)) {
            onMessage?.call(message);
          }
        }
        if (liveMsg != null) onMessage?.call(liveMsg);
      } catch (e) {
        // One malformed packet must not discard the valid packets coalesced
        // after it in the same WebSocket frame.
        CoreLog.error("Douyu packet parse failed: $e");
      }
    }
  }

  LiveMessage? _parseCommonSuperChat(Map jsonData) {
    final chat = jsonData["chatmsg"];
    final now = int.tryParse(jsonData["now"]?.toString() ?? '');
    final duration = int.tryParse(jsonData["cet"]?.toString() ?? '');
    final listPrice = int.tryParse(jsonData["cprice"]?.toString() ?? '');
    final paidPrice = int.tryParse(jsonData["crealPrice"]?.toString() ?? '');
    final rawPrice = (paidPrice ?? 0) > 0 ? paidPrice : listPrice;
    if (chat is! Map || now == null || duration == null || rawPrice == null) return null;
    // comm_chatmsg also carries notices that are not paid messages: those
    // have no price, time or text and would show as an empty ¥0 card.
    final text = chat["txt"]?.toString() ?? '';
    if (rawPrice <= 0 || duration <= 0 || text.trim().isEmpty) return null;
    final face = chat["ic"]?.toString() ?? '';
    final startTime = DateTime.fromMillisecondsSinceEpoch(now);
    final superChat = LiveSuperChatMessage(
      messageId: _highEnergyId(jsonData["vrid"]),
      backgroundBottomColor: "#292a60",
      backgroundColor: "#c1c1ff",
      endTime: startTime.add(Duration(seconds: duration)),
      face: face.isEmpty ? '' : "https://apic.douyucdn.cn/upload/${face}_small.jpg",
      message: text,
      // In 分: kept to the cent rather than cut to whole 元.
      price: rawPrice / 100,
      startTime: startTime,
      userName: chat["nn"]?.toString() ?? '',
    );
    return _superChatMessage(superChat);
  }

  /// 高能弹幕 (paid in 鱼翅) as Douyu's web player reads them: voice_trlt
  /// carries the room's queue, every entry once (mtype 1 is the queue on
  /// joining, 2 new entries, 3 entries leaving it, which are skipped). Each
  /// one also comes as a comm_chatmsg (btype voiceDanmu); both carry its id,
  /// so the second is the same message and the list keeps one.
  ///
  /// realPrice is 0 on most entries; price is the price, in 分 like
  /// comm_chatmsg's cprice. etimeV2 is the end the web player counts down to.
  List<LiveMessage> _parseVoiceSuperChats(Map jsonData) {
    if (jsonData["mtype"]?.toString() == "3") return const [];
    final list = jsonData["list"];
    final entries = list is List ? list : (list is Map ? [list] : const []);
    final messages = <LiveMessage>[];
    for (final entry in entries) {
      if (entry is! Map) continue;
      final endSeconds = int.tryParse((entry["etimeV2"] ?? entry["etime"])?.toString() ?? '');
      final startSeconds = int.tryParse(entry["acptime"]?.toString() ?? '');
      final paidPrice = int.tryParse(entry["realPrice"]?.toString() ?? '');
      final listPrice = int.tryParse(entry["price"]?.toString() ?? '');
      final rawPrice = (paidPrice ?? 0) > 0 ? paidPrice : listPrice;
      if (endSeconds == null || startSeconds == null || rawPrice == null) continue;
      final text = entry["content"]?.toString() ?? '';
      if (rawPrice <= 0 || endSeconds <= startSeconds || text.trim().isEmpty) continue;
      // uat is a URL whose '//' the STT decoder split into a list.
      final avatars = entry["uat"];
      final avatar = avatars is List
          ? avatars.map((part) => part.toString()).join('//')
          : (avatars?.toString() ?? '');
      final superChat = LiveSuperChatMessage(
        messageId: _highEnergyId(entry["vrId"]),
        backgroundBottomColor: "#246488",
        backgroundColor: "#ffffff",
        endTime: DateTime.fromMillisecondsSinceEpoch(endSeconds * 1000),
        face: avatar.isEmpty || avatar.startsWith('http') ? avatar : "https://$avatar",
        message: text,
        // In 分: kept to the cent rather than cut to whole 元.
        price: rawPrice / 100,
        startTime: DateTime.fromMillisecondsSinceEpoch(startSeconds * 1000),
        userName: entry["un"]?.toString() ?? '',
      );
      messages.add(_superChatMessage(superChat));
    }
    return messages;
  }

  /// The id one 高能弹幕 has in both of its packets, or '' for a paid
  /// message without one.
  static String _highEnergyId(Object? value) {
    final id = value?.toString().trim() ?? '';
    return id.isEmpty ? '' : 'douyu:vr:$id';
  }

  LiveMessage _superChatMessage(LiveSuperChatMessage data) {
    return LiveMessage(
      type: LiveMessageType.superChat,
      userName: "SUPER_CHAT_MESSAGE",
      message: "SUPER_CHAT_MESSAGE",
      color: LiveMessageColor.white,
      data: data,
    );
  }

  List<int> serializeDouyu(String body) {
    try {
      const int clientSendToServer = 689;
      const int encrypted = 0;
      const int reserved = 0;

      List<int> buffer = utf8.encode(body);

      var writer = BinaryWriter([]);
      writer.writeInt(4 + 4 + body.length + 1, 4, endian: Endian.little);
      writer.writeInt(4 + 4 + body.length + 1, 4, endian: Endian.little);
      writer.writeInt(clientSendToServer, 2, endian: Endian.little);
      writer.writeInt(encrypted, 1, endian: Endian.little);
      writer.writeInt(reserved, 1, endian: Endian.little);
      writer.writeBytes(buffer);
      writer.writeInt(0, 1, endian: Endian.little);
      return writer.buffer;
    } catch (e) {
      CoreLog.error(e);
      return [];
    }
  }

  String? deserializeDouyu(List<int> buffer) {
    final packets = deserializeDouyuPackets(buffer);
    return packets.isEmpty ? null : packets.first;
  }

  /// One WebSocket frame commonly carries several complete Douyu packets.
  /// Iterate by each packet's own length instead of silently dropping every
  /// packet after the first.
  List<String> deserializeDouyuPackets(List<int> buffer) {
    final packets = <String>[];
    try {
      final bytes = Uint8List.fromList(buffer);
      var offset = 0;
      while (offset + 12 <= bytes.length) {
        final header = ByteData.sublistView(bytes, offset, offset + 4);
        final fullMsgLength = header.getUint32(0, Endian.little);
        final frameLength = fullMsgLength + 4;
        final bodyLength = fullMsgLength - 9;
        if (fullMsgLength < 9 || bodyLength < 0 || offset + frameLength > bytes.length) break;
        final bodyStart = offset + 12;
        final bodyEnd = bodyStart + bodyLength;
        packets.add(utf8.decode(bytes.sublist(bodyStart, bodyEnd), allowMalformed: true));
        offset += frameLength;
      }
    } catch (e) {
      CoreLog.error(e);
    }
    return packets;
  }

  //辣鸡STT
  dynamic sttToJObject(String str) {
    if (str.contains("//")) {
      var result = [];
      for (var field in str.split("//")) {
        if (field.isEmpty) {
          continue;
        }
        result.add(sttToJObject(field));
      }
      return result;
    }
    if (str.contains("@=")) {
      var result = {};
      for (var field in str.split('/')) {
        if (field.isEmpty) {
          continue;
        }
        var tokens = field.split("@=");
        var k = tokens[0];
        var v = unscapeSlashAt(tokens[1]);
        result[k] = sttToJObject(v);
      }
      return result;
    } else if (str.contains("@A=")) {
      return sttToJObject(unscapeSlashAt(str));
    } else {
      return unscapeSlashAt(str);
    }
  }

  String unscapeSlashAt(String str) {
    return str.replaceAll("@S", "/").replaceAll("@A", "@");
  }

  LiveMessageColor getColor(int type) {
    switch (type) {
      case 1:
        return LiveMessageColor(255, 0, 0);
      case 2:
        return LiveMessageColor(30, 135, 240);
      case 3:
        return LiveMessageColor(122, 200, 75);
      case 4:
        return LiveMessageColor(255, 127, 0);
      case 5:
        return LiveMessageColor(155, 57, 244);
      case 6:
        return LiveMessageColor(255, 105, 180);
      default:
        return LiveMessageColor.white;
    }
  }
}
