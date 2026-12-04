part of 'package:PiliPlus/pages/live_room/controller.dart';

mixin _LiveDMStreamMixin
    on
        GetxController,
        _LiveDMTrimMixin,
        _LiveSCMixin,
        _LiveDMMixin,
        _LiveBlockMixin {
  LiveMessageStream? _msgStream;
  LiveMessageStream? get msgStream => _msgStream;
  Timer? _msgReconnectTimer;
  int _dmGeneration = 0;
  int _msgReconnectAttempt = 0;
  bool _dmTokenInFlight = false;

  late final headerKey = GlobalKey<TimeBatteryMixin>();
  late final RxString title = ''.obs;
  late final RxnString onlineCount = RxnString();
  late final RxnString watchedShow = RxnString();
  Widget get watchedWidget => Obx(() {
    if (watchedShow.value case final watchedShow?) {
      return Text(
        watchedShow,
        style: const TextStyle(
          fontSize: 12,
          color: Colors.white,
        ),
      );
    }
    return const SizedBox.shrink();
  });

  void startLiveMsgStream() {
    // A token request or a live socket already counts as "starting": re-entering
    // here while either is in flight would open a second socket for one room.
    if (isClosed || _msgStream != null || _dmTokenInFlight) return;
    if (messages.isEmpty) {
      prefetchDM();
      if (showSuperChat) getSuperChatMsg();
    }
    if (dmInfo case final info?) {
      initDm(info);
      return;
    }
    _dmTokenInFlight = true;
    final generation = ++_dmGeneration;
    LiveHttp.liveRoomGetDanmakuToken(roomId: roomId)
        .then((res) {
          if (isClosed || generation != _dmGeneration) return;
          _dmTokenInFlight = false;
          if (res case Success(:final response)) {
            dmInfo = response;
            initDm(response);
          } else {
            _scheduleLiveMsgReconnect(generation);
          }
        })
        .catchError((Object _) {
          if (generation != _dmGeneration) return;
          _dmTokenInFlight = false;
          if (!isClosed) _scheduleLiveMsgReconnect(generation);
        });
  }

  /// 断线退避重连: 3s 起, 每次失败递增, 最多 30s
  void _scheduleLiveMsgReconnect(int generation) {
    if (isClosed || generation != _dmGeneration || _msgReconnectTimer != null) {
      return;
    }
    final attempt = ++_msgReconnectAttempt;
    final delay = Duration(seconds: attempt > 10 ? 30 : attempt * 3);
    _msgReconnectTimer = Timer(delay, () {
      _msgReconnectTimer = null;
      if (!isClosed && generation == _dmGeneration) startLiveMsgStream();
    });
  }

  Future<void> initDm(LiveDmInfoData info) async {
    if (isClosed || info.hostList.isEmpty || _msgStream != null) return;
    final generation = _dmGeneration;
    final stream = LiveMessageStream(
      streamToken: info.token,
      roomId: roomId,
      uid: Accounts.heartbeat.mid,
      servers: info.hostList
          .map((host) => 'wss://${host.host}:${host.wssPort}/sub')
          .toList(),
    )..addEventListener(_danmakuListener);
    _msgStream = stream;
    stream.onDisconnected = () {
      if (isClosed ||
          generation != _dmGeneration ||
          !identical(_msgStream, stream)) {
        return;
      }
      _msgStream = null;
      // 旧 token 可能已过期, 重连时重新获取
      dmInfo = null;
      _scheduleLiveMsgReconnect(generation);
    };
    stream.init();
  }

  void addDm(dynamic msg, [DanmakuContentItem<DanmakuExtra>? item]) {
    _trimDm();

    if (plPlayerController.showDanmaku) {
      if (item != null && plPlayerController.enableShowLiveDanmaku.value) {
        danmakuController?.addDanmaku(item);
      }
      if (autoScroll && !disableAutoScroll.value) {
        messages.add(msg);
        scrollToBottom();
        return;
      }
    }

    messages.addOnly(msg);
  }

  @pragma('vm:notify-debugger-on-exception')
  void _danmakuListener(dynamic obj) {
    // 收到弹幕即认为连接健康, 重置重连退避
    _msgReconnectAttempt = 0;
    try {
      // logger.i(' 原始弹幕消息 ======> ${jsonEncode(obj)}');
      switch (obj['cmd']) {
        case 'DANMU_MSG':
          final info = obj['info'];
          final first = info[0];
          final content = first[15];
          final user = content['user'];
          // final midHash = first[7];
          final uid = user['uid'] as int;
          final msg = info[1];
          if (isBlocked(msg, uid)) {
            return;
          }
          final Map<String, dynamic> extra = jsonDecode(content['extra']);
          final name = user['base']['name'];
          BaseEmote? uemote;
          if (first[13] case Map<String, dynamic> map) {
            uemote = BaseEmote.fromJson(map);
          }
          final checkInfo = info[9];
          final liveExtra = LiveDanmaku(
            id: extra['id_str'],
            mid: uid,
            dmType: extra['dm_type'],
            ts: checkInfo['ts'],
            ct: checkInfo['ct'],
          );
          Owner? reply;
          final replyMid = extra['reply_mid'];
          if (replyMid != null && replyMid != 0) {
            reply = Owner(
              mid: replyMid,
              name: extra['reply_uname'],
            );
          }
          addDm(
            DanmakuMsg(
              name: name,
              text: msg,
              emots: (extra['emots'] as Map<String, dynamic>?)?.map(
                (k, v) => MapEntry(k, BaseEmote.fromJson(v)),
              ),
              uemote: uemote,
              extra: liveExtra,
              reply: reply,
              medalInfo: GlobalData().showMedal
                  ? UinfoMedal.lightMedal(user['medal'])
                  : null,
            ),
            DanmakuContentItem(
              msg,
              color: DanmakuOptions.blockColorful
                  ? Colors.white
                  : DmUtils.decimalToColor(extra['color']),
              type: DmUtils.getPosition(extra['mode']),
              // extra['send_from_me'] is invalid
              selfSend: isMainLogin && uid == mid,
              extra: liveExtra,
            ),
          );
          break;
        case 'SUPER_CHAT_MESSAGE' when showSuperChat:
          final item = SuperChatItem.fromJson(obj['data'], roomId);
          superChatMsg.insert(0, item);
          addDm(item);
          if (!enableFSSC) return;
          if (Platform.isAndroid && AndroidHelper.isPipMode) return;
          if (plPlayerController.showDanmaku &&
              (isFullScreen || plPlayerController.isDesktopPip)) {
            fsSC.value = item.copyWith(
              endTime: math.min(
                item.endTime,
                DateTime.now().millisecondsSinceEpoch ~/ 1000 + 10,
              ),
            );
          }
          break;
        // case 'SUPER_CHAT_MESSAGE_DELETE' when showSuperChat:
        //   if (obj['roomid'] == roomId) {
        //     final ids = obj['data']?['ids'] as List?;
        //     if (ids != null && ids.isNotEmpty) {
        //       if (superChatType == .valid) {
        //         superChatMsg.removeWhere((e) => ids.contains(e.id));
        //       } else {
        //         bool? refresh;
        //         for (final id in ids) {
        //           if (superChatMsg.firstWhereOrNull((e) => e.id == id)
        //               case final item?) {
        //             item.deleted = true;
        //             refresh ??= true;
        //           }
        //         }
        //         if (refresh ?? false) {
        //           superChatMsg.refresh();
        //         }
        //       }
        //     }
        //   }
        case 'WATCHED_CHANGE':
          watchedShow.value = obj['data']['text_large'];
          break;
        case 'ONLINE_RANK_COUNT':
          onlineCount.value = NumUtils.numFormat(obj['data']['count']);
          break;
        case 'ROOM_CHANGE':
          title.value = obj['data']['title'];
          break;
        case 'MESSAGEBOX_USER_MEDAL_CHANGE':
          if (kDebugMode) {
            debugPrint(Utils.jsonEncoder.convert(obj));
          }
          if (isMainLogin) {
            final json = obj['data']['uinfo_medal'];
            final updateRuid = json['ruid'];
            final medalRuid = medal.rawValue?.ruid;
            if (medalRuid == updateRuid ||
                (medalRuid == null && updateRuid == ruid)) {
              medal.value = .fromJson(json);
            }
          }
          break;
      }
    } catch (e, s) {
      if (kDebugMode) {
        Utils.reportError(e, s);
      }
    }
  }

  void stopLiveMsgStream() {
    // Bumping the generation first is what makes a late token response or a
    // delayed reconnect timer a no-op: both compare against it before acting.
    _dmGeneration++;
    _dmTokenInFlight = false;
    _msgReconnectAttempt = 0;
    _msgReconnectTimer?.cancel();
    _msgReconnectTimer = null;
    final stream = _msgStream;
    _msgStream = null;
    stream?.onDisconnected = null;
    stream?.close();
  }
}
