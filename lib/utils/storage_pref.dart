import 'dart:io';

import 'package:PiliPlus/common/widgets/gesture/horizontal_drag_gesture_recognizer.dart'
    show deviceTouchSlop;
import 'package:PiliPlus/common/widgets/pair.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/models/common/bar_hide_type.dart';
import 'package:PiliPlus/models/common/dynamic/dynamic_badge_mode.dart';
import 'package:PiliPlus/models/common/dynamic/dynamics_type.dart';
import 'package:PiliPlus/models/common/dynamic/up_panel_position.dart';
import 'package:PiliPlus/models/common/follow_order_type.dart';
import 'package:PiliPlus/models/common/member/tab_type.dart';
import 'package:PiliPlus/models/common/mine_tab_type.dart';
import 'package:PiliPlus/models/common/msg/msg_unread_type.dart';
import 'package:PiliPlus/models/common/nav_bar_config.dart';
import 'package:PiliPlus/models/common/rcmd_source.dart';
import 'package:PiliPlus/models/common/reply/reply_sort_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/skip_type.dart';
import 'package:PiliPlus/models/common/super_chat_type.dart';
import 'package:PiliPlus/models/common/super_resolution_type.dart';
import 'package:PiliPlus/models/common/theme/theme_type.dart';
import 'package:PiliPlus/models/common/video/ai_summary_service.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/subtitle_pref_type.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/user/danmaku_rule.dart';
import 'package:PiliPlus/models/user/info.dart';
import 'package:PiliPlus/pages/setting/pages/fullscreen_sc.dart'
    show kFullScreenSCWidth;
import 'package:PiliPlus/plugin/pl_player/models/audio_output_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/bottom_progress_behavior.dart';
import 'package:PiliPlus/plugin/pl_player/models/fullscreen_mode.dart';
import 'package:PiliPlus/plugin/pl_player/models/hwdec_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_repeat.dart';
import 'package:PiliPlus/utils/accounts/identity_core.dart';
import 'package:PiliPlus/utils/accounts/identity_persistence.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:crypto/crypto.dart';
import 'package:flex_seed_scheme/flex_seed_scheme.dart' show FlexSchemeVariant;
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';

abstract final class Pref {
  static final Box _setting = GStorage.setting;
  static final Box _video = GStorage.video;
  static final Box _localCache = GStorage.localCache;

  /// 越界、负数或非 int 的存储索引一律按缺失处理（`elementAtOrNull` 对负数抛 RangeError）。
  static T? _enumAt<T>(List<T> values, dynamic index) =>
      index is int && index >= 0 ? values.elementAtOrNull(index) : null;

  static UserInfoData? get userInfoCache =>
      GStorage.userInfo.get('userInfoCache');

  static List<double> get dynamicDetailRatio => List<double>.from(
    _setting.get(
      SettingBoxKey.dynamicDetailRatio,
      defaultValue: const [60.0, 40.0],
    ),
  );

  static Set<int> get blackMids =>
      _localCache.get(LocalCacheKey.blackMids, defaultValue: <int>{});

  static set blackMids(Set<int> blackMidsSet) =>
      _localCache.put(LocalCacheKey.blackMids, blackMidsSet);

  static RuleFilter get danmakuFilterRule => _localCache.get(
    LocalCacheKey.danmakuFilterRules,
    defaultValue: RuleFilter.empty(),
  );

  static void setBlackMid(int mid) => _localCache.put(
    LocalCacheKey.blackMids,
    GlobalData().blackMids..add(mid),
  );

  static void removeBlackMid(int mid) => _localCache.put(
    LocalCacheKey.blackMids,
    GlobalData().blackMids..remove(mid),
  );

  static bool get accountDisplayName =>
      _setting.get(SettingBoxKey.accountDisplayName, defaultValue: false);

  static Map<int, String> get accountUnameMap => Map<int, String>.from(
    _localCache.get(LocalCacheKey.accountUnameMap, defaultValue: {}),
  );

  static void setAccountUname(int mid, String uname) {
    if (mid <= 0) return;
    final map = accountUnameMap;
    map[mid] = uname;
    _localCache.put(LocalCacheKey.accountUnameMap, map);
  }

  static String getAccountDisplayName(int mid) {
    if (!accountDisplayName || mid <= 0) return mid.toString();
    final uname = accountUnameMap[mid];
    if (uname == null || uname.isEmpty) return mid.toString();
    return uname.length > 10 ? uname.substring(0, 10) : uname;
  }

  static MemberTabType get memberTab =>
      _enumAt(
        MemberTabType.values,
        _setting.get(SettingBoxKey.memberTab, defaultValue: 0),
      ) ??
      MemberTabType.def;

  static int get _themeTypeInt => _setting.get(
    SettingBoxKey.themeMode,
    defaultValue: ThemeType.system.index,
  );

  static ThemeType get themeType =>
      _enumAt(ThemeType.values, _themeTypeInt) ?? ThemeType.system;

  static ThemeMode get themeMode => switch (_themeTypeInt) {
    0 => ThemeMode.light,
    1 => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  static List<double> get springDescription => List<double>.from(
    _setting.get(SettingBoxKey.springDescription) ??
        // duration: 0.3, bounce: 0.0
        const [1.0, 438.64908449286037, 41.88790204786391],
  );
  //   [0.5, 100.0, 2.2 * math.sqrt(50)], // [mass, stiffness, damping]

  static List<double> get speedList => List<double>.from(
    _video.get(
      VideoBoxKey.speedsList,
      defaultValue: const [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0],
    ),
  );

  static List<Pair<SegmentType, SkipType>> get blockSettings {
    final list = _setting.get(SettingBoxKey.blockSettings) as List?;
    if (list == null || list.length > SegmentType.values.length) {
      return SegmentType.values
          .map((i) => Pair(first: i, second: SkipType.skipOnce))
          .toList();
    }
    return SegmentType.values
        .map(
          (item) => Pair<SegmentType, SkipType>(
            first: item,
            second: item.index < list.length
                ? _enumAt(SkipType.values, list[item.index]) ??
                      SkipType.skipOnce
                : SkipType.skipOnce,
          ),
        )
        .toList();
  }

  static List<Color> get blockColor {
    final list = _setting.get(SettingBoxKey.blockColor) as List?;
    if (list == null || list.length != SegmentType.values.length) {
      return SegmentType.values.map((i) => i.color).toList();
    }
    return SegmentType.values.map(
      (item) {
        final String e = list[item.index];
        final color = e.isNotEmpty ? int.tryParse('FF$e', radix: 16) : null;
        return color != null ? Color(color) : item.color;
      },
    ).toList();
  }

  static bool get feedBackEnable =>
      _setting.get(SettingBoxKey.feedBackEnable, defaultValue: false);

  static int get picQuality =>
      _setting.get(SettingBoxKey.defaultPicQa, defaultValue: 10);

  static DynamicBadgeMode get dynamicBadgeType =>
      _enumAt(
        DynamicBadgeMode.values,
        _setting.get(
          SettingBoxKey.dynamicBadgeMode,
          defaultValue: DynamicBadgeMode.number.index,
        ),
      ) ??
      DynamicBadgeMode.number;

  static DynamicBadgeMode get msgBadgeMode =>
      _enumAt(
        DynamicBadgeMode.values,
        _setting.get(
          SettingBoxKey.msgBadgeMode,
          defaultValue: DynamicBadgeMode.number.index,
        ),
      ) ??
      DynamicBadgeMode.number;

  static Set<MsgUnReadType> get msgUnReadTypeV2 =>
      (_setting.get(SettingBoxKey.msgUnReadTypeV2) as List?)
          ?.map(
            (index) =>
                index is int ? _enumAt(MsgUnReadType.values, index) : null,
          )
          .whereType<MsgUnReadType>()
          .toSet() ??
      MsgUnReadType.values.toSet();

  static NavigationBarType get defaultHomePage =>
      _enumAt(NavigationBarType.values, defaultHomePageIndex) ??
      NavigationBarType.home;

  static int get defaultHomePageIndex => _setting.get(
    SettingBoxKey.defaultHomePage,
    defaultValue: NavigationBarType.home.index,
  );

  static int get previewQ =>
      _setting.get(SettingBoxKey.previewQuality, defaultValue: 100);

  static double get smallCardWidth =>
      _setting.get(SettingBoxKey.smallCardWidth, defaultValue: 240.0);

  static double get recommendCardWidth =>
      _setting.get(SettingBoxKey.recommendCardWidth, defaultValue: 240.0);

  static UpPanelPosition get upPanelPosition =>
      _enumAt(
        UpPanelPosition.values,
        _setting.get(
          SettingBoxKey.upPanelPosition,
          defaultValue: UpPanelPosition.leftFixed.index,
        ),
      ) ??
      UpPanelPosition.leftFixed;

  static bool get showHomeRefreshFab =>
      _setting.get(SettingBoxKey.showHomeRefreshFab, defaultValue: false);

  static bool get showDynamicsRefreshFab =>
      _setting.get(SettingBoxKey.showDynamicsRefreshFab, defaultValue: false);

  static FullScreenMode get fullScreenMode {
    int? index = _setting.get(SettingBoxKey.fullScreenMode);
    if (index == null) {
      final FullScreenMode mode = horizontalScreen && DeviceUtils.isTablet
          ? .none
          : .auto;
      _setting.put(SettingBoxKey.fullScreenMode, mode.index);
      return mode;
    }
    return _enumAt(FullScreenMode.values, index) ??
        (horizontalScreen && DeviceUtils.isTablet
            ? FullScreenMode.none
            : FullScreenMode.auto);
  }

  static BtmProgressBehavior get btmProgressBehavior =>
      _enumAt(
        BtmProgressBehavior.values,
        _setting.get(
          SettingBoxKey.btmProgressBehavior,
          defaultValue: BtmProgressBehavior.alwaysShow.index,
        ),
      ) ??
      BtmProgressBehavior.alwaysShow;

  static SubtitlePrefType get subtitlePreferenceV2 =>
      _enumAt(
        SubtitlePrefType.values,
        _setting.get(
          SettingBoxKey.subtitlePreferenceV2,
          defaultValue: SubtitlePrefType.off.index,
        ),
      ) ??
      SubtitlePrefType.off;

  static bool get useRelativeSlide =>
      _setting.get(SettingBoxKey.useRelativeSlide, defaultValue: false);

  static int get sliderDuration =>
      _setting.get(SettingBoxKey.sliderDuration, defaultValue: 90);

  static int get defaultVideoQa => _setting.get(
    SettingBoxKey.defaultVideoQa,
    defaultValue: VideoQuality.super8k.code,
  );

  static int get defaultVideoQaCellular => _setting.get(
    SettingBoxKey.defaultVideoQaCellular,
    defaultValue: VideoQuality.high1080.code,
  );

  static int get defaultAudioQa => _setting.get(
    SettingBoxKey.defaultAudioQa,
    defaultValue: AudioQuality.hiRes.code,
  );

  static int get defaultAudioQaCellular => _setting.get(
    SettingBoxKey.defaultAudioQaCellular,
    defaultValue: AudioQuality.k192.code,
  );

  static List<VideoDecodeFormatType> get preferCodecs {
    final codecs = _setting.get(SettingBoxKey.preferCodecs);
    if (codecs is List) {
      return codecs.map((i) => VideoDecodeFormatType.values.byName(i)).toList();
    }
    return const <VideoDecodeFormatType>[.AVC, .AV1];
  }

  static List<VideoDecodeFormatType> get preferCodecsCellular {
    final codecs = _setting.get(SettingBoxKey.preferCodecsCellular);
    if (codecs is List) {
      return codecs.map((i) => VideoDecodeFormatType.values.byName(i)).toList();
    }
    return preferCodecs;
  }

  static String get hardwareDecoding => _setting.get(
    SettingBoxKey.hardwareDecoding,
    defaultValue: HwDecType.kHwdec,
  );

  static String get videoSync =>
      _setting.get(SettingBoxKey.videoSync, defaultValue: 'display-resample');

  static String get autosync => _setting.get(
    SettingBoxKey.autosync,
    defaultValue: Platform.isAndroid ? '30' : '0',
  );

  static CDNService get defaultCDNService {
    if (_setting.get(SettingBoxKey.CDNService) case final String cdnName) {
      return CDNService.values.byName(cdnName);
    }
    return CDNService.backupUrl;
  }

  static String get banWordForRecommend =>
      _setting.get(SettingBoxKey.banWordForRecommend, defaultValue: '');

  static String get banWordForReply =>
      _setting.get(SettingBoxKey.banWordForReply, defaultValue: '');

  static String get defaultAppealReason =>
      _setting.get(SettingBoxKey.defaultAppealReason, defaultValue: '');
  static set defaultAppealReason(String value) =>
      _setting.put(SettingBoxKey.defaultAppealReason, value);

  static int get minLevelForReply =>
      _setting.get(SettingBoxKey.minLevelForReply, defaultValue: 0);

  static String get banWordForZone =>
      _setting.get(SettingBoxKey.banWordForZone, defaultValue: '');

  static bool get appRcmd =>
      _setting.get(SettingBoxKey.appRcmd, defaultValue: true);

  /// 首页推荐来源。新键优先，旧版本只存了 [appRcmd] 布尔值，按原语义映射。
  static RcmdSource get rcmdSource {
    final index = _setting.get(
      SettingBoxKey.rcmdSource,
      defaultValue: -1,
    );
    if (index >= 0 && index < RcmdSource.values.length) {
      return RcmdSource.values[index];
    }
    return appRcmd ? RcmdSource.app : RcmdSource.web;
  }

  static String get systemProxyHost =>
      _setting.get(SettingBoxKey.systemProxyHost, defaultValue: '');

  static String get systemProxyPort =>
      _setting.get(SettingBoxKey.systemProxyPort, defaultValue: '');

  static DynamicsTabType get defaultDynamicType =>
      _enumAt(DynamicsTabType.values, defaultDynamicTypeIndex) ??
      DynamicsTabType.all;

  static int get defaultDynamicTypeIndex => _setting.get(
    SettingBoxKey.defaultDynamicType,
    defaultValue: DynamicsTabType.all.index,
  );

  static bool get showDynInteraction =>
      _setting.get(SettingBoxKey.showDynInteraction, defaultValue: true);

  static double get blockLimit =>
      _setting.get(SettingBoxKey.blockLimit, defaultValue: 0.0);

  static double get refreshDisplacement => _setting.get(
    SettingBoxKey.refreshDisplacement,
    defaultValue: PlatformUtils.isMobile ? 20.0 : 40.0,
  );

  static String get blockUserID {
    String? blockUserID = _setting.get(SettingBoxKey.blockUserID);
    if (blockUserID == null || blockUserID.isEmpty) {
      blockUserID = Digest(
        List.generate(16, (_) => Utils.random.nextInt(256)),
      ).toString();
      _setting.put(SettingBoxKey.blockUserID, blockUserID);
    }
    return blockUserID;
  }

  static bool get blockToast =>
      _setting.get(SettingBoxKey.blockToast, defaultValue: true);

  static String get blockServer => _setting.get(
    SettingBoxKey.blockServer,
    defaultValue: HttpString.sponsorBlockBaseUrl,
  );

  static bool get blockTrack =>
      _setting.get(SettingBoxKey.blockTrack, defaultValue: !kDebugMode);

  static bool get checkDynamic =>
      _setting.get(SettingBoxKey.checkDynamic, defaultValue: true);

  static int get dynamicPeriod =>
      _setting.get(SettingBoxKey.dynamicPeriod, defaultValue: 5);

  static FlexSchemeVariant get schemeVariant =>
      _enumAt(
        FlexSchemeVariant.values,
        _setting.get(
          SettingBoxKey.schemeVariant,
          defaultValue: FlexSchemeVariant.material3Legacy.index,
        ),
      ) ??
      FlexSchemeVariant.material3Legacy;

  static double get danmakuFontScaleFS => _setting.get(
    SettingBoxKey.danmakuFontScaleFS,
    defaultValue: PlatformUtils.isMobile ? 1.2 : 1.7,
  );

  static bool get danmakuMassiveMode =>
      _setting.get(SettingBoxKey.danmakuMassiveMode, defaultValue: false);

  static bool get danmakuFixedV =>
      _setting.get(SettingBoxKey.danmakuFixedV, defaultValue: false);

  static bool get danmakuStatic2Scroll =>
      _setting.get(SettingBoxKey.danmakuStatic2Scroll, defaultValue: false);

  static double get subtitleFontScale =>
      _setting.get(SettingBoxKey.subtitleFontScale, defaultValue: 1.0);

  static double get subtitleFontScaleFS =>
      _setting.get(SettingBoxKey.subtitleFontScaleFS, defaultValue: 1.5);

  static bool get showViewPoints =>
      _setting.get(SettingBoxKey.showViewPoints, defaultValue: true);

  static bool get showRelatedVideo =>
      _setting.get(SettingBoxKey.showRelatedVideo, defaultValue: true);

  static bool get showVideoReply =>
      _setting.get(SettingBoxKey.showVideoReply, defaultValue: true);

  static bool get showBangumiReply =>
      _setting.get(SettingBoxKey.showBangumiReply, defaultValue: true);

  static bool get alwaysExpandIntroPanel =>
      _setting.get(SettingBoxKey.alwaysExpandIntroPanel, defaultValue: false);

  static bool get expandIntroPanelH =>
      _setting.get(SettingBoxKey.expandIntroPanelH, defaultValue: false);

  static bool get horizontalSeasonPanel => _setting.get(
    SettingBoxKey.horizontalSeasonPanel,
    defaultValue: horizontalScreen,
  );

  static bool get horizontalMemberPage => _setting.get(
    SettingBoxKey.horizontalMemberPage,
    defaultValue: horizontalScreen,
  );

  static int? get replyLengthLimit {
    int length = _setting.get(SettingBoxKey.replyLengthLimit, defaultValue: 6);
    if (length <= 0) {
      return null;
    }
    return length;
  }

  static int get defaultPicQa =>
      _setting.get(SettingBoxKey.defaultPicQa, defaultValue: 10);

  static double get danmakuLineHeight =>
      _setting.get(SettingBoxKey.danmakuLineHeight, defaultValue: 1.6);

  static bool get showArgueMsg =>
      _setting.get(SettingBoxKey.showArgueMsg, defaultValue: true);

  static bool get reverseFromFirst =>
      _setting.get(SettingBoxKey.reverseFromFirst, defaultValue: true);

  static int get subtitlePaddingH =>
      _setting.get(SettingBoxKey.subtitlePaddingH, defaultValue: 24);

  static int get subtitlePaddingB =>
      _setting.get(SettingBoxKey.subtitlePaddingB, defaultValue: 24);

  static double get subtitleBgOpacity =>
      _setting.get(SettingBoxKey.subtitleBgOpacity, defaultValue: 0.67);

  static double get subtitleStrokeWidth =>
      _setting.get(SettingBoxKey.subtitleStrokeWidth, defaultValue: 2.0);

  static int get subtitleFontWeight =>
      _setting.get(SettingBoxKey.subtitleFontWeight, defaultValue: 5);

  static bool get badCertificateCallback =>
      _setting.get(SettingBoxKey.badCertificateCallback, defaultValue: false);

  static bool get continuePlayingPart =>
      _setting.get(SettingBoxKey.continuePlayingPart, defaultValue: true);

  static bool get cdnSpeedTest =>
      _setting.get(SettingBoxKey.cdnSpeedTest, defaultValue: true);

  static bool get autoUpdate =>
      _setting.get(SettingBoxKey.autoUpdate, defaultValue: true);

  static bool get horizontalPreview =>
      _setting.get(SettingBoxKey.horizontalPreview, defaultValue: false);

  static bool get openInBrowser =>
      _setting.get(SettingBoxKey.openInBrowser, defaultValue: false);

  static bool get savedRcmdTip =>
      _setting.get(SettingBoxKey.savedRcmdTip, defaultValue: true);

  static bool get showVipDanmaku =>
      _setting.get(SettingBoxKey.showVipDanmaku, defaultValue: true);

  static bool get mergeDanmaku =>
      _setting.get(SettingBoxKey.mergeDanmaku, defaultValue: false);

  static bool get showHotRcmd =>
      _setting.get(SettingBoxKey.showHotRcmd, defaultValue: false);

  static String get audioNormalization =>
      _setting.get(SettingBoxKey.audioNormalization, defaultValue: '0');

  static String get fallbackNormalization =>
      _setting.get(SettingBoxKey.fallbackNormalization, defaultValue: '0');

  static SuperResolutionType get superResolutionType {
    SuperResolutionType? superResolutionType;
    final index = _setting.get(SettingBoxKey.superResolutionType);
    if (index != null) {
      superResolutionType = SuperResolutionType.values.elementAtOrNull(index);
    }
    return superResolutionType ?? SuperResolutionType.disable;
  }

  static bool get preInitPlayer =>
      _setting.get(SettingBoxKey.preInitPlayer, defaultValue: false);

  static bool get mainTabBarView =>
      _setting.get(SettingBoxKey.mainTabBarView, defaultValue: false);

  static bool get searchSuggestion =>
      _setting.get(SettingBoxKey.searchSuggestion, defaultValue: true);

  static bool get showDecorate =>
      _setting.get(SettingBoxKey.showDecorate, defaultValue: true);

  static bool get showMedal =>
      _setting.get(SettingBoxKey.showMedal, defaultValue: true);

  static bool get enableLivePhoto =>
      _setting.get(SettingBoxKey.enableLivePhoto, defaultValue: true);

  static bool get showSeekPreview =>
      _setting.get(SettingBoxKey.showSeekPreview, defaultValue: true);

  static bool get showDmChart =>
      _setting.get(SettingBoxKey.showDmChart, defaultValue: false);

  static bool get enableCommAntifraud =>
      _setting.get(SettingBoxKey.enableCommAntifraud, defaultValue: false);

  static bool get biliSendCommAntifraud =>
      Platform.isAndroid &&
      _setting.get(SettingBoxKey.biliSendCommAntifraud, defaultValue: false);

  static bool get enableCreateDynAntifraud =>
      _setting.get(SettingBoxKey.enableCreateDynAntifraud, defaultValue: false);

  static bool get coinWithLike =>
      _setting.get(SettingBoxKey.coinWithLike, defaultValue: false);

  static bool get isPureBlackTheme =>
      _setting.get(SettingBoxKey.isPureBlackTheme, defaultValue: false);

  static bool get antiGoodsDyn =>
      _setting.get(SettingBoxKey.antiGoodsDyn, defaultValue: false);

  static bool get antiGoodsReply =>
      _setting.get(SettingBoxKey.antiGoodsReply, defaultValue: false);

  static bool get showBlockedReplyBanner =>
      _setting.get(SettingBoxKey.showBlockedReplyBanner, defaultValue: true);

  /// 仅记录已接入的根评论列表的静态过滤结果；关闭不清除本地记录。
  static bool get contentGuardEnabled =>
      _setting.get(SettingBoxKey.contentGuardEnabled) == true;

  static bool get contentGuardSuggestionsEnabled =>
      _setting.get(SettingBoxKey.contentGuardSuggestionsEnabled) == true;

  static int get contentGuardSuggestionThreshold => _contentGuardInt(
    _setting.get(SettingBoxKey.contentGuardSuggestionThreshold),
    defaultValue: 3,
    max: 100,
  );

  static int get contentGuardSuggestionWindowDays => _contentGuardInt(
    _setting.get(SettingBoxKey.contentGuardSuggestionWindowDays),
    defaultValue: 30,
    max: 365,
  );

  /// 是否允许把评论正文发到用户自己填的 AI 端点。
  ///
  /// 默认关闭，且只是三道闸门之一：端点与模型为空、或没有任何 transport 时，
  /// 打开它也不会发起判定（见 reply_guard_mixin 的 aiGuardEnabled）。
  static bool get contentGuardAiEnabled =>
      _setting.get(SettingBoxKey.contentGuardAiEnabled) == true;

  /// 用户填写的完整端点 URL；空串表示未配置，没有内置默认值。
  ///
  /// trim 过的：纯空白必须和空串给出同一个答案。`aiGuardEnabled` 用
  /// `isNotEmpty` 判断它，构造 transport 时用的也是这一份值 —— 不 trim 的话，
  /// 「用户敲了几个空格」会被门禁算成已配置，provider 拿一个空白 URL 去发请求。
  static String get contentGuardAiEndpoint =>
      _setting
          .get(SettingBoxKey.contentGuardAiEndpoint, defaultValue: '')
          .trim();

  /// 用户填写的模型名，也是判定口径的唯一来源。
  ///
  /// 三处都读它：控制器的 `aiModelId` 与 `_buildAiTransport`（见 1C-5b），以及
  /// `syncContentGuard` 的装配复用比较 —— 换模型等于换判定口径，规则集不能沿用
  /// 上一次的。同样 trim：空白模型名不是模型名。
  static String get contentGuardAiModel =>
      _setting
          .get(SettingBoxKey.contentGuardAiModel, defaultValue: '')
          .trim();

  /// 用户是否显式声明「此端点不需要鉴权」（局域网 Ollama / vLLM）。
  ///
  /// 默认 false，缺键也读成 false：`exportAllSettings` 导出的是一整份 `setting`
  /// box，而密钥从来不在导出范围里 —— 若这里缺键时读成 true，把一份旧备份恢复
  /// 到新设备上就会得到一个「有端点、无密钥」的配置，它从「被拦住」直接变成
  /// 「立刻外发」。
  ///
  /// 它只回答「能不能不发 Authorization」，不单独放行请求：密钥为空 **且** 它
  /// 为 true 才是可用配置（见 `contentGuardAiCredentialReady`）。
  static bool get contentGuardAiAllowNoKey =>
      _setting.get(SettingBoxKey.contentGuardAiAllowNoKey) == true;

  static int _contentGuardInt(
    Object? value, {
    required int defaultValue,
    required int max,
  }) {
    if (value is! num || !value.isFinite || value % 1 != 0) {
      return defaultValue;
    }
    return value.clamp(1, max).toInt();
  }

  /// 自动把 B 站官方折叠的二级评论按当前排序插入列表并标记来源（默认开启）。
  static bool get autoShowFoldedReply =>
      _setting.get(SettingBoxKey.autoShowFoldedReply, defaultValue: true);

  static bool get expandDynLivePanel =>
      _setting.get(SettingBoxKey.expandDynLivePanel, defaultValue: false);

  static bool get slideDismissReplyPage => _setting.get(
    SettingBoxKey.slideDismissReplyPage,
    defaultValue: Platform.isIOS,
  );

  static bool get showFSActionItem =>
      _setting.get(SettingBoxKey.showFSActionItem, defaultValue: true);

  static bool get enableShrinkVideoSize =>
      _setting.get(SettingBoxKey.enableShrinkVideoSize, defaultValue: true);

  static bool get showDynActionBar =>
      _setting.get(SettingBoxKey.showDynActionBar, defaultValue: true);

  static bool get darkVideoPage =>
      _setting.get(SettingBoxKey.darkVideoPage, defaultValue: false);

  static bool get enableSlideVolumeBrightness => _setting.get(
    SettingBoxKey.enableSlideVolumeBrightness,
    defaultValue: true,
  );

  static bool get enableScrollVolume =>
      _setting.get(SettingBoxKey.enableScrollVolume, defaultValue: true);

  static bool get enableSlideFS =>
      _setting.get(SettingBoxKey.enableSlideFS, defaultValue: true);

  static int get retryCount =>
      _setting.get(SettingBoxKey.retryCount, defaultValue: 2);

  /// 账号健康状态（cookie / access token / 游客）的最长复用时间。
  static int get accountHealthRecheckIntervalHours => _setting.get(
    SettingBoxKey.accountHealthRecheckIntervalHours,
    defaultValue: 6,
  );

  static int get retryDelay =>
      _setting.get(SettingBoxKey.retryDelay, defaultValue: 500);

  static int get liveQuality => _setting.get(
    SettingBoxKey.liveQuality,
    defaultValue: LiveQuality.origin.code,
  );

  static int get liveQualityCellular => _setting.get(
    SettingBoxKey.liveQualityCellular,
    defaultValue: LiveQuality.superHD.code,
  );

  static bool get useSystemFont => _setting.get(
    SettingBoxKey.useSystemFont,
    defaultValue: false,
  );

  static FontWeight get appFontWeight {
    // TODO: remove next 2 version
    const appFontWeightV1 = 'appFontWeight';
    final int? valV1 = _setting.get(appFontWeightV1);
    if (valV1 != null) {
      _setting.delete(appFontWeightV1);
      if (valV1 == -1) {
        return .normal;
      } else {
        _setting.put(SettingBoxKey.appFontWeightV2, valV1);
        return _enumAt(FontWeight.values, valV1) ?? FontWeight.normal;
      }
    }

    final int? val = _setting.get(SettingBoxKey.appFontWeightV2);
    if (val == null) {
      return .normal;
    }
    return _enumAt(FontWeight.values, val) ?? FontWeight.normal;
  }

  static bool get enableDragSubtitle =>
      _setting.get(SettingBoxKey.enableDragSubtitle, defaultValue: false);

  static int get fastForBackwardDuration =>
      _setting.get(SettingBoxKey.fastForBackwardDuration, defaultValue: 10);

  static int get fastForBackwardDuration_ =>
      _setting.get(SettingBoxKey.fastForBackwardDuration_, defaultValue: 10);

  static bool get recordSearchHistory =>
      _setting.get(SettingBoxKey.recordSearchHistory, defaultValue: true);

  static bool get clipboardSearchIncognito =>
      _setting.get(SettingBoxKey.clipboardSearchIncognito, defaultValue: false);

  static bool get showClipboardSearch =>
      _setting.get(SettingBoxKey.showClipboardSearch, defaultValue: true);

  static String get webdavUri =>
      _setting.get(SettingBoxKey.webdavUri, defaultValue: '');

  static String get webdavUsername =>
      _setting.get(SettingBoxKey.webdavUsername, defaultValue: '');

  static String get webdavPassword =>
      _setting.get(SettingBoxKey.webdavPassword, defaultValue: '');

  static String get webdavDirectory =>
      _setting.get(SettingBoxKey.webdavDirectory, defaultValue: '/');

  static bool get showPgcTimeline =>
      _setting.get(SettingBoxKey.showPgcTimeline, defaultValue: true);

  static num get maxCacheSize =>
      _setting.get(SettingBoxKey.maxCacheSize) ?? 1 << 30;

  static String get apiHKUrl =>
      _setting.get(SettingBoxKey.apiHKUrl, defaultValue: '');

  static bool get enableCustomApiHost =>
      _setting.get(SettingBoxKey.enableCustomApiHost, defaultValue: false);

  static String get customBaseUrl =>
      _setting.get(SettingBoxKey.customBaseUrl, defaultValue: '');

  static String get customApiBaseUrl =>
      _setting.get(SettingBoxKey.customApiBaseUrl, defaultValue: '');

  static String get customTUrl =>
      _setting.get(SettingBoxKey.customTUrl, defaultValue: '');

  static String get customAppBaseUrl =>
      _setting.get(SettingBoxKey.customAppBaseUrl, defaultValue: '');

  static String get customLiveBaseUrl =>
      _setting.get(SettingBoxKey.customLiveBaseUrl, defaultValue: '');

  static String get customPassBaseUrl =>
      _setting.get(SettingBoxKey.customPassBaseUrl, defaultValue: '');

  static String get customMessageBaseUrl =>
      _setting.get(SettingBoxKey.customMessageBaseUrl, defaultValue: '');

  static String get customSpaceBaseUrl =>
      _setting.get(SettingBoxKey.customSpaceBaseUrl, defaultValue: '');

  static String get customAccountBaseUrl =>
      _setting.get(SettingBoxKey.customAccountBaseUrl, defaultValue: '');

  static String get customMallBaseUrl =>
      _setting.get(SettingBoxKey.customMallBaseUrl, defaultValue: '');

  static String get customDynamicShareBaseUrl =>
      _setting.get(SettingBoxKey.customDynamicShareBaseUrl, defaultValue: '');

  static String get customSearchBaseUrl =>
      _setting.get(SettingBoxKey.customSearchBaseUrl, defaultValue: '');

  static bool get optTabletNav =>
      _setting.get(SettingBoxKey.optTabletNav, defaultValue: true);

  static bool get horizontalScreen {
    bool? horizontalScreen = _setting.get(SettingBoxKey.horizontalScreen);
    if (horizontalScreen == null) {
      final isTablet = DeviceUtils.isTablet;
      _setting.put(SettingBoxKey.horizontalScreen, isTablet);
      return isTablet;
    }
    return horizontalScreen;
  }

  static String get banWordForDyn =>
      _setting.get(SettingBoxKey.banWordForDyn, defaultValue: '');

  static bool get enableLog =>
      _setting.get(SettingBoxKey.enableLog, defaultValue: true);

  static bool get disableAudioCDN =>
      _setting.get(SettingBoxKey.disableAudioCDN, defaultValue: false);

  static int get minDurationForRcmd =>
      _setting.get(SettingBoxKey.minDurationForRcmd, defaultValue: 0);

  static int get minPlayForRcmd =>
      _setting.get(SettingBoxKey.minPlayForRcmd, defaultValue: 0);

  static int get minLikeRatioForRecommend =>
      _setting.get(SettingBoxKey.minLikeRatioForRecommend, defaultValue: 0);

  static bool get exemptFilterForFollowed =>
      _setting.get(SettingBoxKey.exemptFilterForFollowed, defaultValue: true);

  static bool get applyFilterToRelatedVideos => _setting.get(
    SettingBoxKey.applyFilterToRelatedVideos,
    defaultValue: true,
  );

  static bool get enableBackgroundPlay =>
      _setting.get(SettingBoxKey.enableBackgroundPlay, defaultValue: true);

  static bool get disableLikeMsg =>
      _setting.get(SettingBoxKey.disableLikeMsg, defaultValue: false);

  static bool get enableWordRe =>
      _setting.get(SettingBoxKey.enableWordRe, defaultValue: false);

  static bool get autoExitFullscreen =>
      _setting.get(SettingBoxKey.enableAutoExit, defaultValue: true);

  static bool get autoPlayEnable =>
      _setting.get(SettingBoxKey.autoPlayEnable, defaultValue: true);

  static bool get pipNoDanmaku =>
      _setting.get(SettingBoxKey.pipNoDanmaku, defaultValue: false);

  static bool get enableVerticalExpand =>
      _setting.get(SettingBoxKey.enableVerticalExpand, defaultValue: false);

  static double get defaultTextScale =>
      _setting.get(SettingBoxKey.defaultTextScale, defaultValue: 1.0);

  static double get uiScale {
    final double scale = _setting.get(SettingBoxKey.uiScale, defaultValue: 1.0);
    return scale.clamp(0.5, 3.0);
  }

  static bool get dynamicsWaterfallFlow => _setting.get(
    SettingBoxKey.dynamicsWaterfallFlow,
    defaultValue: horizontalScreen,
  );

  static bool get hideTopBar => _setting.get(
    SettingBoxKey.hideTopBar,
    defaultValue: PlatformUtils.isMobile,
  );

  static bool get hideBottomBar => _setting.get(
    SettingBoxKey.hideBottomBar,
    defaultValue: PlatformUtils.isMobile,
  );

  static BarHideType get barHideType =>
      _enumAt(
        BarHideType.values,
        _setting.get(
          SettingBoxKey.barHideType,
          defaultValue: BarHideType.sync.index,
        ),
      ) ??
      BarHideType.sync;

  static bool get enableSearchWord =>
      _setting.get(SettingBoxKey.enableSearchWord, defaultValue: false);

  static bool get useSideBar =>
      _setting.get(SettingBoxKey.useSideBar, defaultValue: false);

  static bool get hideSideBarLabel =>
      _setting.get(SettingBoxKey.hideSideBarLabel, defaultValue: false);

  static bool get hideStatusBar =>
      _setting.get(SettingBoxKey.hideStatusBar, defaultValue: false);

  static bool get dynamicsShowAllFollowedUp => _setting.get(
    SettingBoxKey.dynamicsShowAllFollowedUp,
    defaultValue: false,
  );

  static bool get enableShowDanmaku =>
      _setting.get(SettingBoxKey.enableShowDanmaku, defaultValue: true);

  static bool get enableShowLiveDanmaku =>
      _setting.get(SettingBoxKey.enableShowLiveDanmaku, defaultValue: true);

  static bool get enableQuickFav =>
      _setting.get(SettingBoxKey.enableQuickFav, defaultValue: false);

  static bool get enableQuickShare =>
      _setting.get(SettingBoxKey.enableQuickShare, defaultValue: false);

  static bool get p1080 =>
      _setting.get(SettingBoxKey.p1080, defaultValue: true);

  static int get customColor =>
      _setting.get(SettingBoxKey.customColor, defaultValue: 0);

  static bool get dynamicColor =>
      !Platform.isIOS &&
      _setting.get(SettingBoxKey.dynamicColor, defaultValue: true);

  static bool get enableSystemProxy =>
      _setting.get(SettingBoxKey.enableSystemProxy, defaultValue: false);

  static bool get enableHttp2 =>
      _setting.get(SettingBoxKey.enableHttp2, defaultValue: false);

  static ReplySortType get replySortType =>
      _enumAt(
        ReplySortType.values,
        _setting.get(
          SettingBoxKey.replySortType,
          defaultValue: ReplySortType.hot.index,
        ),
      ) ??
      ReplySortType.hot;

  static ReplySortType get reply2SortType =>
      _enumAt(
        ReplySortType.values,
        _setting.get(
          SettingBoxKey.reply2SortType,
          defaultValue: ReplySortType.time.index,
        ),
      ) ??
      ReplySortType.time;

  static DynamicBadgeMode get dynamicBadgeMode =>
      _enumAt(
        DynamicBadgeMode.values,
        _setting.get(
          SettingBoxKey.dynamicBadgeMode,
          defaultValue: DynamicBadgeMode.number.index,
        ),
      ) ??
      DynamicBadgeMode.number;

  static bool get enableMYBar =>
      _setting.get(SettingBoxKey.enableMYBar, defaultValue: true);

  static Transition get pageTransition =>
      _enumAt(
        Transition.values,
        _setting.get(
          SettingBoxKey.pageTransition,
          defaultValue: Transition.native.index,
        ),
      ) ??
      Transition.native;

  static bool get enableQuickDouble =>
      _setting.get(SettingBoxKey.enableQuickDouble, defaultValue: false);

  static bool get fullScreenGestureReverse =>
      _setting.get(SettingBoxKey.fullScreenGestureReverse, defaultValue: false);

  static bool get autoPiP =>
      _setting.get(SettingBoxKey.autoPiP, defaultValue: false);

  static bool get enableSponsorBlock =>
      _setting.get(SettingBoxKey.enableSponsorBlock, defaultValue: false);

  static bool get suppressSponsorBlockIncognito => _setting.get(
    SettingBoxKey.suppressSponsorBlockIncognito,
    defaultValue: false,
  );

  // ===== @评论过滤 (At-filter) =====

  static bool get enableAtFilter =>
      _setting.get(SettingBoxKey.enableAtFilter, defaultValue: false);

  static bool get enableAtFilterPureAt =>
      _setting.get(SettingBoxKey.enableAtFilterPureAt, defaultValue: false);

  static bool get enableAtFilterBodyLength =>
      _setting.get(SettingBoxKey.enableAtFilterBodyLength, defaultValue: false);

  static int get atFilterBodyLengthThreshold =>
      _setting.get(SettingBoxKey.atFilterBodyLengthThreshold, defaultValue: 10);

  static bool get enableAtFilterAtCount =>
      _setting.get(SettingBoxKey.enableAtFilterAtCount, defaultValue: false);

  static int get atFilterAtCountThreshold =>
      _setting.get(SettingBoxKey.atFilterAtCountThreshold, defaultValue: 5);

  static bool get enableAtFilterLikeExempt =>
      _setting.get(SettingBoxKey.enableAtFilterLikeExempt, defaultValue: false);

  static int get atFilterLikeExemptThreshold =>
      _setting.get(SettingBoxKey.atFilterLikeExemptThreshold, defaultValue: 50);

  static bool get enableHA =>
      _setting.get(SettingBoxKey.enableHA, defaultValue: true);

  static Set<int> get danmakuBlockType => Set<int>.from(
    _setting.get(SettingBoxKey.danmakuBlockType, defaultValue: const <int>{}),
  );

  static int get danmakuWeight =>
      _setting.get(SettingBoxKey.danmakuWeight, defaultValue: 0);

  static double get danmakuShowArea =>
      _setting.get(SettingBoxKey.danmakuShowArea, defaultValue: 0.5);

  static double get danmakuOpacity =>
      _setting.get(SettingBoxKey.danmakuOpacity, defaultValue: 1.0);

  static double get danmakuFontScale => _setting.get(
    SettingBoxKey.danmakuFontScale,
    defaultValue: PlatformUtils.isMobile ? 1.0 : 1.4,
  );

  static double get danmakuDuration =>
      _setting.get(SettingBoxKey.danmakuDuration, defaultValue: 7.0);

  static double get danmakuStaticDuration =>
      _setting.get(SettingBoxKey.danmakuStaticDuration, defaultValue: 4.0);

  static double get danmakuStrokeWidth => _setting.get(
    SettingBoxKey.danmakuStrokeWidth,
    defaultValue: PlatformUtils.isMobile ? 1.5 : 2.5,
  );

  static int get danmakuFontWeight => _setting.get(
    SettingBoxKey.danmakuFontWeight,
    defaultValue: PlatformUtils.isMobile ? 5 : 6,
  );

  static bool get enableLongShowControl =>
      _setting.get(SettingBoxKey.enableLongShowControl, defaultValue: false);

  static double get bufferSize =>
      _setting.get(SettingBoxKey.bufferSize, defaultValue: 4.0);

  static double get bufferSec =>
      _setting.get(SettingBoxKey.bufferSec, defaultValue: 16.0);

  /// 直播流前向缓冲区大小（MB），0 表示跟随 [bufferSize] 的两倍
  static double get liveBufferSize =>
      _setting.get(SettingBoxKey.liveBufferSize, defaultValue: 0.0);

  /// 直播流缓冲时长上限（s），0 表示不限制
  static double get liveBufferSec =>
      _setting.get(SettingBoxKey.liveBufferSec, defaultValue: 0.0);

  static Map<String, String> initBuffer([double playbackSpeed = 1.0]) {
    final bufSec = Pref.bufferSec * playbackSpeed;
    final bufSiz = (Pref.bufferSize * 0x100000).toStringAsFixed(0);
    return {
      'cache': 'yes',
      'cache-secs': bufSec.toStringAsFixed(3),
      'demuxer-hysteresis-secs': (bufSec / 1.5).toStringAsFixed(3),
      'demuxer-max-bytes': bufSiz,
      'demuxer-max-back-bytes': bufSiz,
    };
  }

  static Map<String, String> initLiveBuffer() {
    final liveBufMb = liveBufferSize;
    final effectiveSizeMb = liveBufMb > 0 ? liveBufMb : bufferSize * 2;
    final buffer = {
      'cache': 'yes',
      'demuxer-max-bytes': (effectiveSizeMb * 0x100000).toStringAsFixed(0),
      'demuxer-max-back-bytes': '0',
    };
    final sec = Pref.liveBufferSec;
    if (sec > 0) {
      buffer['cache-secs'] = sec.toStringAsFixed(3);
      buffer['demuxer-hysteresis-secs'] = (sec / 1.5).toStringAsFixed(3);
    }
    return buffer;
  }

  static String get audioOutput => _setting.get(
    SettingBoxKey.audioOutput,
    defaultValue: AudioOutput.defaultValue,
  );

  static bool get enableAi =>
      _setting.get(SettingBoxKey.enableAi, defaultValue: false);

  static bool get enableAiSummaryBackground => _setting.get(
    SettingBoxKey.enableAiSummaryBackground,
    defaultValue: false,
  );

  static AiSummaryService get aiSummaryService {
    if (_setting.get(SettingBoxKey.aiSummaryService)
        case final String service) {
      return AiSummaryService.values.firstWhere(
        (item) => item.name == service,
        orElse: () => AiSummaryService.bilibiliLegacyDeprecated,
      );
    }
    return AiSummaryService.bilibiliLegacyDeprecated;
  }

  static set aiSummaryService(AiSummaryService value) =>
      _setting.put(SettingBoxKey.aiSummaryService, value.name);

  static String get aiSummaryBaseUrl =>
      _setting.get(SettingBoxKey.aiSummaryBaseUrl, defaultValue: '');

  static String get aiSummaryApiKey =>
      _setting.get(SettingBoxKey.aiSummaryApiKey, defaultValue: '');

  static String get aiSummaryTextModel =>
      _setting.get(SettingBoxKey.aiSummaryTextModel, defaultValue: '');

  static String get aiSummaryMultimodalModel =>
      _setting.get(SettingBoxKey.aiSummaryMultimodalModel, defaultValue: '');

  static int get aiSummaryTimeoutSeconds {
    final int value = _setting.get(
      SettingBoxKey.aiSummaryTimeoutSeconds,
      defaultValue: 20,
    );
    return value.clamp(5, 600);
  }

  static bool get enableCommentTranslate =>
      _setting.get(SettingBoxKey.enableCommentTranslate, defaultValue: true);

  static bool get manualLoadCommentImage =>
      _setting.get(SettingBoxKey.manualLoadCommentImage, defaultValue: false);

  static bool get enableOnlineTotal =>
      _setting.get(SettingBoxKey.enableOnlineTotal, defaultValue: false);

  static bool get autoEnterFullScreen =>
      _setting.get(SettingBoxKey.enableAutoEnter, defaultValue: false);

  static bool get enableAutoLongPressSpeed =>
      _setting.get(SettingBoxKey.enableAutoLongPressSpeed, defaultValue: false);

  static double get playSpeedDefault =>
      _video.get(VideoBoxKey.playSpeedDefault, defaultValue: 1.0);

  static double get longPressSpeedDefault =>
      _video.get(VideoBoxKey.longPressSpeedDefault, defaultValue: 3.0);

  static bool get defaultShowComment =>
      _setting.get(SettingBoxKey.defaultShowComment, defaultValue: false);

  static bool get defaultShowWatchLater =>
      _setting.get(SettingBoxKey.defaultShowWatchLater, defaultValue: false);

  static bool get defaultAddWatchLater =>
      _setting.get(SettingBoxKey.defaultAddWatchLater, defaultValue: false);

  static bool get enableTrending =>
      _setting.get(SettingBoxKey.enableHotKey, defaultValue: true);

  static bool get enableSearchRcmd =>
      _setting.get(SettingBoxKey.enableSearchRcmd, defaultValue: true);

  static bool get enableSaveLastData =>
      _setting.get(SettingBoxKey.enableSaveLastData, defaultValue: true);

  static double get defaultToastOp =>
      _setting.get(SettingBoxKey.defaultToastOp, defaultValue: 1.0);

  static PlayRepeat get playRepeat =>
      _enumAt(
        PlayRepeat.values,
        _video.get(
          VideoBoxKey.playRepeat,
          defaultValue: PlayRepeat.pause.index,
        ),
      ) ??
      PlayRepeat.pause;

  static int get cacheVideoFit =>
      _video.get(VideoBoxKey.cacheVideoFit, defaultValue: 1);

  static bool get continuePlayInBackground =>
      _setting.get(SettingBoxKey.continuePlayInBackground, defaultValue: false);

  static bool get directExitOnBack =>
      _setting.get(SettingBoxKey.directExitOnBack, defaultValue: false);

  static bool get historyPause =>
      _localCache.get(LocalCacheKey.historyPause, defaultValue: false);

  static int? get quickFavId => _setting.get(SettingBoxKey.quickFavId);

  static int? get quickShareId => _setting.get(SettingBoxKey.quickShareId);

  static bool get tempPlayerConf =>
      _setting.get(SettingBoxKey.tempPlayerConf, defaultValue: false);

  static Color? get reduceLuxColor {
    final int? color = _setting.get(SettingBoxKey.reduceLuxColor);
    if (color != null && color != 0xFFFFFFFF) {
      return Color(color);
    }
    return null;
  }

  static bool get showFsScreenshotBtn =>
      _setting.get(SettingBoxKey.showFsScreenshotBtn, defaultValue: true);

  static bool get showFsLockBtn =>
      _setting.get(SettingBoxKey.showFsLockBtn, defaultValue: true);

  static bool get silentDownImg =>
      _setting.get(SettingBoxKey.silentDownImg, defaultValue: false);

  static String? _cachedGuestBuvid;

  static IdentityPersistenceResolution _resolveGuestIdentity() {
    return OwnerScopedIdentityPersistence.resolve(
      owner: const IdentityOwnerKey.guest(),
      storedBuvid: _localCache.get(LocalCacheKey.guestBuvid) as String?,
      legacyBuvid: _localCache.get(LocalCacheKey.legacyBuvid) as String?,
    );
  }

  static void _persistGuestIdentityResolution(
    IdentityPersistenceResolution resolution,
  ) {
    _cachedGuestBuvid = resolution.profile.buvid;
    if (resolution.shouldPersist) {
      _localCache.put(LocalCacheKey.guestBuvid, resolution.profile.buvid);
    }
    if (resolution.shouldDeleteLegacy) {
      _localCache.delete(LocalCacheKey.legacyBuvid);
    }
  }

  static String get guestBuvid {
    final cached = _cachedGuestBuvid;
    if (cached != null) {
      return cached;
    }
    final resolution = _resolveGuestIdentity();
    _persistGuestIdentityResolution(resolution);
    return resolution.profile.buvid;
  }

  /// Compatibility-only view of the orphaned legacy global 'buvid' key.
  ///
  /// This is retained only so cleanup/migration code can inspect or delete the
  /// old cache entry. Guest traffic must use [guestBuvid], and logged-in
  /// business paths must use account-owned BUVID (`Account.buvid`).
  @Deprecated('Legacy cleanup only. Use guestBuvid or Account.buvid instead.')
  static String? get legacyBuvid => _localCache.get(LocalCacheKey.legacyBuvid);

  static Future<void> deleteGuestBuvid() {
    _cachedGuestBuvid = null;
    return _localCache.delete(LocalCacheKey.guestBuvid);
  }

  /// Deletes the legacy global 'buvid' key from local cache.
  /// No code path reads this key anymore — guest paths use [guestBuvid]
  /// and logged-in paths use [LoginAccount.buvid].
  /// Safe to call unconditionally (Hive delete is a no-op for missing keys).
  static Future<void> deleteLegacyBuvid() => _localCache.delete(
    LocalCacheKey.legacyBuvid,
  );

  /// Guest-compatibility wrapper kept only for deprecated callers.
  ///
  /// Core login/request paths must not read this getter. Use [guestBuvid] for
  /// anonymous flows or `Account.buvid` for logged-in flows instead.
  @Deprecated(
    'Guest-compatibility wrapper only. Use guestBuvid or Account.buvid instead.',
  )
  static String get buvid => guestBuvid;

  static bool get showMemberShop =>
      _setting.get(SettingBoxKey.showMemberShop, defaultValue: false);

  static SuperChatType get superChatType =>
      _enumAt(
        SuperChatType.values,
        _setting.get(
          SettingBoxKey.superChatType,
          defaultValue: SuperChatType.valid.index,
        ),
      ) ??
      SuperChatType.valid;

  static double get fullScreenSCWidth => _setting.get(
    SettingBoxKey.fullScreenSCWidth,
    defaultValue: kFullScreenSCWidth,
  );

  static bool get enableFullScreenSC =>
      _setting.get(SettingBoxKey.enableFullScreenSC, defaultValue: true);

  static double get fullScreenSCOpacity =>
      _setting.get(SettingBoxKey.fullScreenSCOpacity, defaultValue: 1.0);

  static double get fullScreenSCScale =>
      _setting.get(SettingBoxKey.fullScreenSCScale, defaultValue: 1.0);

  static bool get minimizeOnExit =>
      _setting.get(SettingBoxKey.minimizeOnExit, defaultValue: true);

  static Size get windowSize {
    final List<double>? size = (_setting.get(SettingBoxKey.windowSize) as List?)
        ?.fromCast<double>();
    if (size != null && size.length >= 2) {
      final width = size[0];
      final height = size[1];
      if (width >= 300 && height >= 300) {
        return Size(width, height);
      }
    }
    return const Size(1180.0, 720.0);
  }

  static List<double>? get windowPosition =>
      (_setting.get(SettingBoxKey.windowPosition) as List?)?.fromCast<double>();

  static bool get isWindowMaximized =>
      _setting.get(SettingBoxKey.isWindowMaximized, defaultValue: false);

  static bool get keyboardControl =>
      _setting.get(SettingBoxKey.keyboardControl, defaultValue: true);

  static bool get pauseOnMinimize =>
      _setting.get(SettingBoxKey.pauseOnMinimize, defaultValue: false);

  static bool get showWindowTitleBar =>
      _setting.get(SettingBoxKey.showWindowTitleBar, defaultValue: true);

  static double get desktopVolume =>
      _setting.get(SettingBoxKey.desktopVolume, defaultValue: 1.0);

  static SkipType get pgcSkipType =>
      _enumAt(
        SkipType.values,
        _setting.get(SettingBoxKey.pgcSkipType) ?? SkipType.skipOnce.index,
      ) ??
      SkipType.skipOnce;

  static PlayRepeat get audioPlayMode =>
      _enumAt(
        PlayRepeat.values,
        _setting.get(SettingBoxKey.audioPlayMode) ?? PlayRepeat.listOrder.index,
      ) ??
      PlayRepeat.listOrder;

  static bool get enablePlayAll =>
      _setting.get(SettingBoxKey.enablePlayAll, defaultValue: true);

  static bool get enableTapDm =>
      _setting.get(SettingBoxKey.enableTapDm, defaultValue: true);

  static bool get showTrayIcon =>
      _setting.get(SettingBoxKey.showTrayIcon, defaultValue: true);

  static bool get setSystemBrightness =>
      _setting.get(SettingBoxKey.setSystemBrightness, defaultValue: false);

  static String? get downloadPath => _setting.get(SettingBoxKey.downloadPath);

  static String? get saveImgPath => _setting.get(SettingBoxKey.saveImgPath);

  static String? get saveScreenshotPath =>
      _setting.get(SettingBoxKey.saveScreenshotPath);

  static String? get imageSavePath => _setting.get(SettingBoxKey.imageSavePath);

  static String? get liveCdnUrl => _setting.get(SettingBoxKey.liveCdnUrl);

  static bool get showBatteryLevel => _setting.get(
    SettingBoxKey.showBatteryLevel,
    defaultValue: PlatformUtils.isMobile,
  );

  static FollowOrderType get followOrderType =>
      _enumAt(
        FollowOrderType.values,
        _setting.get(
          SettingBoxKey.followOrderType,
          defaultValue: FollowOrderType.def.index,
        ),
      ) ??
      FollowOrderType.def;

  static bool get enableImgMenu =>
      _setting.get(SettingBoxKey.enableImgMenu, defaultValue: false);

  static bool get showDynDispute =>
      _setting.get(SettingBoxKey.showDynDispute, defaultValue: false);

  static double get touchSlopH => _setting.get(
    SettingBoxKey.touchSlopH,
    defaultValue: deviceTouchSlop + 6.0,
  );

  static bool get saveReply =>
      _setting.get(SettingBoxKey.saveReply, defaultValue: true);

  static bool get floatingNavBar =>
      _setting.get(SettingBoxKey.floatingNavBar, defaultValue: false);

  static bool get removeSafeArea =>
      _setting.get(SettingBoxKey.removeSafeArea, defaultValue: false);

  static int get angleDegrees =>
      _setting.get(SettingBoxKey.angleDegrees, defaultValue: 30);

  static double get playerVolume => // mobile
      _setting.get(SettingBoxKey.playerVolume, defaultValue: 100.0);

  static double get maxVolume => // desktop
      _setting.get(SettingBoxKey.maxVolume, defaultValue: 2.0);

  static List? get liveStream => _setting.get(SettingBoxKey.liveStream);

  // ===== 图片屏蔽 (Image Block) =====

  static bool get enableImageBlock =>
      _setting.get(SettingBoxKey.enableImageBlock, defaultValue: false);
  static set enableImageBlock(bool value) =>
      _setting.put(SettingBoxKey.enableImageBlock, value);

  static int get imageBlockThreshold =>
      _setting.get(SettingBoxKey.imageBlockThreshold, defaultValue: 10);
  static set imageBlockThreshold(int value) =>
      _setting.put(SettingBoxKey.imageBlockThreshold, value);

  static bool get imageBlockFlipEnabled =>
      _setting.get(SettingBoxKey.imageBlockFlipEnabled, defaultValue: false);
  static set imageBlockFlipEnabled(bool value) =>
      _setting.put(SettingBoxKey.imageBlockFlipEnabled, value);

  static bool get imageBlockRotateEnabled =>
      _setting.get(SettingBoxKey.imageBlockRotateEnabled, defaultValue: false);
  static set imageBlockRotateEnabled(bool value) =>
      _setting.put(SettingBoxKey.imageBlockRotateEnabled, value);

  static bool get imageBlockDisplayMode =>
      _setting.get(SettingBoxKey.imageBlockDisplayMode, defaultValue: false);
  static set imageBlockDisplayMode(bool value) =>
      _setting.put(SettingBoxKey.imageBlockDisplayMode, value);

  static List<Map<String, dynamic>> get imageBlockHashList {
    final raw = _setting.get(
      SettingBoxKey.imageBlockHashList,
      defaultValue: <dynamic>[],
    );
    return (raw as List<dynamic>)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  static set imageBlockHashList(List<Map<String, dynamic>> value) =>
      _setting.put(SettingBoxKey.imageBlockHashList, value);

  /// 网页浏览-常用功能列表（[{title, url}, ...]）
  static List<Map<String, String>> get commonFuncs {
    final raw = _setting.get(SettingBoxKey.commonFuncs, defaultValue: <Map>[]);
    return raw is List
        ? raw.map((e) => Map<String, String>.from(e as Map)).toList()
        : [];
  }

  static set commonFuncs(List<Map<String, String>> value) =>
      _setting.put(SettingBoxKey.commonFuncs, value);

  static bool get enableDocProvider =>
      _setting.get(SettingBoxKey.enableDocProvider, defaultValue: false);

  static bool get enableEmoteTooltip =>
      _setting.get(SettingBoxKey.enableEmoteTooltip, defaultValue: false);

  static Set<MineTabType> get mineTabs =>
      (_setting.get(SettingBoxKey.mineTabs) as List?)
          ?.map(
            (index) => index is int ? _enumAt(MineTabType.values, index) : null,
          )
          .whereType<MineTabType>()
          .toSet() ??
      MineTabType.kDefault;

  static bool get filterIntro =>
      _setting.get(SettingBoxKey.filterIntro, defaultValue: false);

  static int get foldDepth =>
      _setting.get(SettingBoxKey.foldDepth, defaultValue: 0);

  static bool get showRefreshFAB =>
      _setting.get(SettingBoxKey.showRefreshFAB, defaultValue: true);

  static bool get cachePlayInfo =>
      _setting.get(SettingBoxKey.cachePlayInfo, defaultValue: true);

  static bool get autoWearMedal =>
      _setting.get(SettingBoxKey.autoWearMedal, defaultValue: false);
}
