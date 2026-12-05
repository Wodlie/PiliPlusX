import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show FoldCard, FoldListResp, MainListReply, ReplyInfo;
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/grpc/reply.dart';
import 'package:PiliPlus/http/content_guard_ai_provider.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models_new/dynamic/dyn_mention/item.dart';
import 'package:PiliPlus/pages/common/reply/reply_controller.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_mixin.dart';
import 'package:PiliPlus/pages/common/reply_fold_mixin.dart';
import 'package:PiliPlus/pages/common/reply/vote/reply_vote_mixin.dart';
import 'package:PiliPlus/pages/common/root_reply_controller.dart';
import 'package:PiliPlus/pages/video/controller.dart';
import 'package:PiliPlus/pages/video/reply_reply/view.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/storage/ai_credentials.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/id_utils.dart';
import 'package:PiliPlus/utils/reply_scheme_helper.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart' show BoxConstraints, WidgetsBinding;
import 'package:get/get.dart';

class VideoReplyController extends RootReplyController
    with
        ReplyVoteMixin,
        ReplyFoldMixin<MainListReply>,
        // Guard presentation lifecycle. Must sit AFTER ReplyFoldMixin so its
        // queryData/onRefresh wrap the fold mixin's own overrides: the projection
        // has to be rebuilt from the list that survived folding, and the list
        // revision has to advance before the fold mixin re-queries.
        ReplyGuardListMixin<MainListReply>,
        GetSingleTickerProviderStateMixin,
        ReplyLocateMixin<MainListReply>,
        MainReplyLocateMixin {
  VideoReplyController({
    this.aid,
    this.videoType,
    required this.heroTag,
  });

  /// Optional overrides kept for tests and pre-merge call sites;
  /// the live path reads them from [videoCtr].
  final int? aid;
  final VideoType? videoType;

  /// The video type in effect: an explicit override wins over videoCtr.
  VideoType get effectiveVideoType => videoType ?? videoCtr.videoType;

  late final isPugv = effectiveVideoType == .pugv;

  @override
  int get oid => aid ?? (isPugv ? videoCtr.epId! : videoCtr.aid);

  @override
  int get replyType => videoCtr.videoType.replyType;

  final String heroTag;
  late final videoCtr = Get.find<VideoDetailController>(tag: heroTag);

  MentionItem? get mentionItem {
    if (videoCtr.isUgc) {
      try {
        return videoCtr.ugcIntroCtr.videoDetail.value.owner?.mentionItem;
      } catch (_) {
        if (kDebugMode) rethrow;
      }
    }
    return null;
  }

  @override
  int get rootOid => isPugv ? videoCtr.epId! : videoCtr.aid;

  @override
  int get rootReplyType => effectiveVideoType.replyType;

  // ===== 官方折叠评论（根评论区）：mixed_cards[27] -> FoldCard -> Reply/FoldList =====
  // 折叠卡的解码、状态与拉取流程在 ReplyFoldMixin 里（与楼中楼共用同一套），
  // 这里只提供「从哪个接口取」和「按 display_rank 插回根列表」两处差异。
  @override
  final foldCard = Rxn<FoldCard>();

  @override
  Future<LoadingState<FoldListResp>> fetchFoldList(String offset) =>
      ReplyGrpc.foldList(
        type: videoCtr.videoType.replyType,
        oid: rootOid,
        offset: offset,
        // Same rule as the root fetch: only the guard keeps the hit rows.
        retainBlockedReplies: retainBlockedReplies,
      );

  /// Insert subsequent fold pages after the already inserted folded replies.
  @override
  bool insertFoldedReplies(FoldListResp response) {
    final existing = loadingState.value.dataOrNull;
    if (existing == null) return false;
    final lastFoldIndex = existing.lastIndexWhere(
      (reply) => foldedIds.contains(reply.id.toInt()),
    );
    final index = lastFoldIndex >= 0
        ? lastFoldIndex + 1
        : foldRank.clamp(0, existing.length).toInt();
    return absorbFoldedReplies(response, (existing, added) {
      existing.insertAll(index, added);
    });
  }

  @override
  dynamic get sourceId => IdUtils.av2bv(videoCtr.aid);

  // ===== AI 远程判定（切片 1C-5b）：按设置构造真实传输 =====
  // 这里是唯一读取 endpoint/key/model 的地方：三者都只用于构造 provider，
  // 不写进任何日志、异常消息或 toString —— 本地文件与崩溃报告都不该出现它们。

  /// 判定用的模型名。来源固定为设置项，与 [syncContentGuard] 的复用比较同源：
  /// 列表若用 A 模型判定，owner 就必须是按 A 模型装配的那一份。
  @override
  String get aiModelId => Pref.contentGuardAiModel;

  // ===== 判定上下文：标题与简介（切片 1C-5c）=====
  // 只读页面已经加载好的数据，绝不为判定多发一次请求：拿不到就是 null，
  // AiBatchRequest 因此省略字段，而不是让判定为上下文付一次网络往返。

  @override
  String? get aiMediaTitle => _loadedSubjectTitle;

  /// 简介摘要：优先 descV2 的纯文本（desc 为富文本时它是唯一可读的那份），
  /// 否则退回 desc。两个字段都是这个页面在加载详情时已经取回的。
  @override
  String? get aiMediaSummary => _loadedSubjectSummary;

  String? get _loadedSubjectTitle {
    if (videoCtr.isUgc) {
      try {
        return videoCtr.ugcIntroCtr.videoDetail.value.title;
      } catch (_) {
        return null;
      }
    }
    try {
      return videoCtr.pgcIntroCtr.pgcItem.title;
    } catch (_) {
      return null;
    }
  }

  String? get _loadedSubjectSummary {
    if (videoCtr.isUgc) {
      try {
        final detail = videoCtr.ugcIntroCtr.videoDetail.value;
        final descV2 = detail.descV2;
        if (descV2 != null) {
          final text = <String>[
            for (final item in descV2) item.rawText ?? '',
          ].where((String raw) => raw.isNotEmpty).join(' ');
          if (text.isNotEmpty) return text;
        }
        return detail.desc;
      } catch (_) {
        return null;
      }
    }
    try {
      return videoCtr.pgcIntroCtr.pgcItem.evaluate;
    } catch (_) {
      return null;
    }
  }

  AiVerdictTransport? _aiTransport;
  String? _aiTransportKey;

  @override
  AiVerdictTransport? get aiVerdictTransport => _buildAiTransport();

  /// 五项门禁齐备时返回 provider，否则 null。
  ///
  /// 同步方法而不是 Future：[aiGuardEnabled] 是同步 getter，读本 getter 两次
  /// 判断门禁；[syncContentGuard] 又在 `await owner.rebuild` 之前读取它来决定
  /// 是否挂上 AI 规则。读设置本身没有任何异步部分，包成 Future 只会让这几处
  /// 调用各自变成两拍，门禁在 await 边界前后给出的答案就可能不同。
  ///
  /// 实例缓存：一次列表提交会连读几次（[syncContentGuard] 的门禁判定、
  /// `_scheduleAiVerdicts` 的门禁与取用），每次取 getter 都新建一个 provider
  /// 就是纯浪费。缓存键含 endpoint/key/model —— 任一变化都丢弃旧实例：旧实例
  /// 仍带着旧端点与旧密钥，复用它等于用过期凭证发请求。
  AiVerdictTransport? _buildAiTransport() {
    final endpoint = Pref.contentGuardAiEndpoint;
    final model = Pref.contentGuardAiModel;
    final box = GStorage.contentGuard;
    if (!Pref.contentGuardAiEnabled || endpoint.isEmpty || model.isEmpty) {
      return null;
    }
    if (box == null) return null;
    // The key lives in the dedicated ContentGuard box, not in `Pref`: that box
    // is outside `exportAllSettings`, so a WebDAV backup cannot carry it off
    // the device.
    final key = AiCredentials.read(HiveKeyValueStore(box));
    if (key == null || key.isEmpty) return null;
    final cacheKey = endpoint + '|' + model + '|' + key;
    if (_aiTransport != null && _aiTransportKey == cacheKey) {
      return _aiTransport;
    }
    _aiTransportKey = cacheKey;
    return _aiTransport = ContentGuardAiProvider(
      endpoint: endpoint,
      apiKey: key,
      model: model,
    );
  }

  @override
  void onAnimRootReply(ReplyInfo rootReply) {
    if (args[secondRpIdKey] case final int secondRpId) {
      clearTargetRootRpId();
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => replyReply(rootReply, secondRpId),
      );
    } else {
      super.onAnimRootReply(rootReply);
    }
  }

  void replyReply(ReplyInfo replyItem, int? id) {
    videoCtr.childKey.currentState?.showBottomSheet(
      constraints: const BoxConstraints(),
      (context) => VideoReplyReplyPanel(
        id: id,
        oid: replyItem.oid.toInt(),
        rpid: replyItem.id.toInt(),
        firstFloor: replyItem.replyControl.isNote ? null : replyItem,
        replyType: videoCtr.videoType.replyType,
        isVideoDetail: true,
        isNested: videoCtr.scrollKey.currentContext != null,
        upMid: upMid,
      ),
    );
  }
}
