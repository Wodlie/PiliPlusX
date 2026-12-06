import 'package:PiliPlus/common/style.dart';
import 'package:PiliPlus/common/widgets/custom_icon.dart';
import 'package:PiliPlus/grpc/reply.dart';
import 'package:PiliPlus/http/content_guard_ai_provider.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/dynamics/result.dart' show DynamicsDataModel;
import 'package:PiliPlus/pages/setting/models/model.dart';
import 'package:PiliPlus/pages/setting/widgets/select_dialog.dart';
import 'package:PiliPlus/services/content_guard/storage/ai_credentials.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/recommend_filter.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

Future<void> _showReplyMinLevelDialog(
  BuildContext context,
  VoidCallback setState,
) async {
  final result = await showDialog<int>(
    context: context,
    builder: (context) => SelectDialog<int>(
      title: '评论用户等级过滤',
      value: ReplyGrpc.minLevelForReply,
      values: List.generate(
        7, // lv0..lv6
        (i) => (i, i == 0 ? 'lv0（不过滤）' : 'lv$i'),
      ),
    ),
  );
  if (result != null) {
    ReplyGrpc.minLevelForReply = result;
    await GStorage.setting.put(SettingBoxKey.minLevelForReply, result);
    setState();
  }
}

Future<void> _showContentGuardIntDialog(
  BuildContext context,
  VoidCallback setState, {
  required String title,
  required String key,
  required int value,
  required List<int> values,
  required String unit,
}) async {
  final choices = {...values, value}.toList()..sort();
  final result = await showDialog<int>(
    context: context,
    builder: (context) => SelectDialog<int>(
      title: title,
      value: value,
      values: choices.map((v) => (v, '$v$unit')).toList(),
    ),
  );
  if (result == null) return;
  await GStorage.setting.put(key, result);
  setState();
}

/// 端点 / 模型 / 密钥三项一起录入，因为它们只有一起配齐才会生效。
///
/// 已保存的密钥永不回显：只显示「已配置（留空则不修改）」。把存量密钥填回
/// 输入框，等于每次打开设置都把明文摆在屏幕上（可截屏、可被输入法记住），
/// 而这里唯一需要判断的只是「有没有值」。
Future<void> _showContentGuardAiCredentialsDialog(
  BuildContext context,
  VoidCallback setState,
) async {
  final box = GStorage.contentGuard;
  // 入口在 box 为 null 时已不可点，这里再挡一次：这是全文件唯一会写密钥的地方，
  // 绝不能因为换了调用方就回退到 setting 或 localCache —— 那两个 box 会被导出
  // 和 WebDAV 备份带走密钥。
  if (box == null) {
    SmartDialog.showToast('独立存储不可用，暂时无法保存 AI 服务密钥');
    return;
  }
  final store = HiveKeyValueStore(box);
  String endpoint = Pref.contentGuardAiEndpoint;
  final String initialEndpoint = endpoint;
  String model = Pref.contentGuardAiModel;
  String apiKey = '';
  bool hasKey = AiCredentials.isConfigured(store);
  bool allowNoKey = Pref.contentGuardAiAllowNoKey;
  // 非空端点必须先过安全边界才允许保存；空端点仍按「未配置」放行。
  String? endpointError;

  final saved = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        final theme = Theme.of(ctx);
        return AlertDialog(
          constraints: Style.dialogFixedConstraints,
          // 与设置行标题不同，避免「同一串同时指入口和对话框」的歧义。
          title: const Text('配置 AI 判定服务'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '需要你自己的 OpenAI 兼容服务。端点或模型留空即视为未配置，AI 判定不会启用。',
                  style: theme.textTheme.labelMedium!.copyWith(
                    color: theme.colorScheme.outline,
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('contentGuardAiEndpointField'),
                  initialValue: initialEndpoint,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  onChanged: (value) {
                    endpoint = value;
                    // 用户开始改端点就把上一次的保存错误收起来，别让一条已经
                    // 不再成立的提示压在正在输入的内容上。
                    if (endpointError != null) {
                      setDialogState(() => endpointError = null);
                    }
                  },
                  decoration: InputDecoration(
                    labelText: '端点 URL',
                    hintText: 'https://example.com/v1/chat/completions',
                    errorText: endpointError,
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('contentGuardAiModelField'),
                  initialValue: model,
                  autocorrect: false,
                  enableSuggestions: false,
                  onChanged: (value) => model = value,
                  decoration: const InputDecoration(
                    labelText: '模型名',
                    hintText: '如 gpt-4o-mini',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('contentGuardAiKeyField'),
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  onChanged: (value) => apiKey = value,
                  decoration: InputDecoration(
                    labelText: 'API 密钥',
                    // 没存密钥时提示必须和当前开关一致：开关打开后「留空表示
                    // 不发送密钥」才是合法配置；关着时留空等于没有凭据策略。
                    hintText: hasKey
                        ? '已配置（留空则不修改）'
                        : allowNoKey
                        ? '无需鉴权，留空即可'
                        : '需填写 API 密钥',
                    border: const OutlineInputBorder(),
                  ),
                ),
                // 这条 hint 只有在下面那把开关打开时才是真的：空密钥 + 未声明
                // 无需鉴权仍会被拦。开关本身就是「凭什么可以不填密钥」的答案，
                // 所以它必须紧挨着输入框，而不是藏在别处。
                SwitchListTile(
                  key: const Key('contentGuardAiAllowNoKey'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('端点无需鉴权（Ollama / vLLM 等）'),
                  subtitle: const Text('开启后不发送 Authorization 头；仅对你自己控制的端点使用'),
                  value: allowNoKey,
                  onChanged: (value) =>
                      setDialogState(() => allowNoKey = value),
                ),
                if (hasKey)
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      key: const Key('contentGuardAiClearKeyButton'),
                      onPressed: () async {
                        await AiCredentials.clear(store);
                        if (ctx.mounted) setDialogState(() => hasKey = false);
                      },
                      child: const Text('清除已保存的密钥'),
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '当前未保存密钥',
                      style: theme.textTheme.labelMedium!.copyWith(
                        color: theme.colorScheme.outline,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(
                '取消',
                style: TextStyle(color: theme.colorScheme.outline),
              ),
            ),
            TextButton(
              key: const Key('contentGuardAiSaveButton'),
              onPressed: () async {
                // 三项都 trim：纯空白与留空必须落到同一个「未配置」上。
                final endpointValue = endpoint.trim();
                // 留空 = 未配置，仍然允许保存；非空但不安全/不合法则拦住。
                if (endpointValue.isNotEmpty) {
                  final problem = validateContentGuardAiEndpoint(endpointValue);
                  if (problem != null) {
                    setDialogState(() => endpointError = problem);
                    return;
                  }
                }
                await GStorage.setting.put(
                  SettingBoxKey.contentGuardAiEndpoint,
                  endpointValue,
                );
                await GStorage.setting.put(
                  SettingBoxKey.contentGuardAiModel,
                  model.trim(),
                );
                // 空输入框 = 「不修改」，不是「清除」：清除只有那个按钮能做。
                final typedKey = apiKey.trim();
                if (typedKey.isNotEmpty) {
                  await AiCredentials.write(store, typedKey);
                }
                // 开关是独立布尔，每次保存都写：它描述的是「这个端点要不要
                // 鉴权」，与「这次有没有敲密钥」无关，所以不能跟着上面那个
                // 「留空即不修改」一起被跳过。
                await GStorage.setting.put(
                  SettingBoxKey.contentGuardAiAllowNoKey,
                  allowNoKey,
                );
                if (ctx.mounted) Navigator.pop(ctx, true);
              },
              child: const Text('保存'),
            ),
          ],
        );
      },
    ),
  );
  // 只认「保存」这一条返回路径，取消（null）什么都不做。
  if (saved ?? false) {
    setState();
    // 装配复用发生在下一次 syncContentGuard，所以现在说「立即生效」就是假的。
    SmartDialog.showToast('已保存，下次刷新评论区生效');
  }
}

List<SettingsModel> get blockFilterSettings => [
  // 评论过滤组
  SwitchModel(
    title: '评论过滤记录与建议',
    subtitle: '仅视频评论、通用评论和动态评论三处根评论列表，复用既有静态过滤并记录结果；更改后刷新评论生效；关闭保留本地记录及建议处理状态',
    leading: const Icon(Icons.fact_check_outlined),
    setKey: SettingBoxKey.contentGuardEnabled,
    defaultVal: false,
  ),
  SwitchModel(
    title: '生成本地黑名单建议',
    subtitle: '仅统计合格违规评论生成建议，当前仅计入有明确归因的带货命中，其他过滤不计入；仅在你同意后加入本地黑名单；更改后刷新评论生效',
    leading: const Icon(Icons.playlist_add_check_outlined),
    setKey: SettingBoxKey.contentGuardSuggestionsEnabled,
    defaultVal: false,
  ),
  NormalModel(
    title: '黑名单建议触发次数',
    leading: const Icon(Icons.numbers_outlined),
    getSubtitle: () =>
        '同一作者在窗口内至少 ${Pref.contentGuardSuggestionThreshold} 条不同的合格违规评论时建议',
    onTap: (context, setState) => _showContentGuardIntDialog(
      context,
      setState,
      title: '黑名单建议触发次数',
      key: SettingBoxKey.contentGuardSuggestionThreshold,
      value: Pref.contentGuardSuggestionThreshold,
      values: const [1, 2, 3, 5, 10, 20, 50, 100],
      unit: ' 次',
    ),
  ),
  NormalModel(
    title: '黑名单建议统计窗口',
    leading: const Icon(Icons.date_range_outlined),
    getSubtitle: () => '统计最近 ${Pref.contentGuardSuggestionWindowDays} 天的合格违规评论',
    onTap: (context, setState) => _showContentGuardIntDialog(
      context,
      setState,
      title: '黑名单建议统计窗口',
      key: SettingBoxKey.contentGuardSuggestionWindowDays,
      value: Pref.contentGuardSuggestionWindowDays,
      values: const [1, 7, 14, 30, 60, 90, 180, 365],
      unit: ' 天',
    ),
  ),
  SwitchModel(
    title: 'AI 判定（远程模型）',
    subtitle: '默认关闭。开启后，评论正文会被发送到你自己填写的第三方 AI 服务做判定；端点或模型未填写时不会启用；更改后刷新评论生效',
    leading: const Icon(Icons.memory_outlined),
    setKey: SettingBoxKey.contentGuardAiEnabled,
    defaultVal: false,
  ),
  NormalModel(
    title: 'AI 判定服务配置',
    leading: const Icon(Icons.key_outlined),
    getSubtitle: () {
      final box = GStorage.contentGuard;
      if (box == null) return '独立存储不可用，无法保存 API 密钥，暂不可用';
      final endpoint = Pref.contentGuardAiEndpoint;
      final model = Pref.contentGuardAiModel;
      final hasKey = AiCredentials.isConfigured(HiveKeyValueStore(box));
      if (endpoint.isEmpty || model.isEmpty) {
        return '未填写端点或模型，AI 判定不会启用；点击填写';
      }
      final credential = hasKey
          ? '密钥已配置'
          : Pref.contentGuardAiAllowNoKey
          ? '密钥未配置，但已声明端点无需鉴权'
          : '密钥未配置（AI 判定不会发起请求）';
      return '端点与模型已填写，$credential；点击修改';
    },
    // 专用 box 打不开就没有可写密钥的存储，入口直接不可点：这不是提示，
    // 是不提供任何回退写入路径。
    onTap: GStorage.contentGuard == null
        ? null
        : _showContentGuardAiCredentialsDialog,
  ),
  NormalModel(
    title: '立场画像',
    leading: const Icon(Icons.notes_outlined),
    // 与「AI 判定服务配置」同款：box 打不开就整条入口不可点，提示里直接说
    // 不可用，而不是让用户点进去看一个空页面。
    getSubtitle: () => GStorage.contentGuard == null
        ? '独立存储不可用，暂时无法查看立场画像'
        : '查看、修改或删除系统为你积累的立场短句；AI 判定会把它作为你的偏好参考',
    onTap: GStorage.contentGuard == null
        ? null
        : (context, setState) => Get.toNamed('/contentGuardProfile'),
  ),
  NormalModel(
    title: '规则卡片',
    leading: const Icon(Icons.filter_alt_outlined),
    // 与上面两条同款：box 打不开就整条入口不可点，而不是让用户点进去看一个
    // 只会显示「独立存储不可用」的页面。
    getSubtitle: () => GStorage.contentGuard == null
        ? '独立存储不可用，暂时无法管理规则卡片'
        : '维护你自己写的关键词与作者规则：命中的评论折叠或隐藏；保存后需刷新评论列表才生效',
    onTap: GStorage.contentGuard == null
        ? null
        : (context, setState) => Get.toNamed('/contentGuardRules'),
  ),
  getBanWordModel(
    title: '评论关键词过滤',
    key: SettingBoxKey.banWordForReply,
    onChanged: (value) {
      ReplyGrpc.replyRegExp = value;
      ReplyGrpc.enableFilter = value.pattern.isNotEmpty;
    },
  ),
  NormalModel(
    title: '评论用户等级过滤',
    leading: const Icon(Icons.person_off_outlined),
    getSubtitle: () => ReplyGrpc.minLevelForReply == 0
        ? '不过滤'
        : '屏蔽低于 lv${ReplyGrpc.minLevelForReply} 的评论',
    onTap: _showReplyMinLevelDialog,
  ),
  SwitchModel(
    title: '自动展示官方折叠评论',
    subtitle: '开启后自动按当前排序插入 B 站官方折叠的评论并标记来源；关闭则在底部显示入口',
    leading: const Icon(Icons.unfold_more_outlined),
    setKey: SettingBoxKey.autoShowFoldedReply,
    defaultVal: true,
  ),
  SplitModel(
    normalModel: const NormalModel.split(
      title: '@评论过滤',
      subtitle: '低质量 @ 评论过滤，点击配置',
      leading: Icon(Icons.alternate_email),
    ),
    switchModel: SwitchModel.split(
      defaultVal: false,
      setKey: SettingBoxKey.enableAtFilter,
      onTap: (context) => Get.toNamed('/atFilterSetting'),
    ),
  ),
  SwitchModel(
    title: '屏蔽带货评论',
    leading: const Icon(CustomIcons.shopping_bag_not_interested),
    setKey: SettingBoxKey.antiGoodsReply,
    defaultVal: false,
    onChanged: (value) => ReplyGrpc.antiGoodsReply = value,
  ),
  SwitchModel(
    title: '显示被屏蔽评论提示',
    subtitle: '被屏蔽的评论显示为提示横幅而非直接移除',
    leading: const Icon(Icons.block_outlined),
    setKey: SettingBoxKey.showBlockedReplyBanner,
    defaultVal: true,
    onChanged: (value) => ReplyGrpc.showBlockedReplyBanner = value,
  ),
  SplitModel(
    normalModel: const NormalModel.split(
      title: '屏蔽图片',
      subtitle: '屏蔽评论中的图片，点击配置',
      leading: Icon(Icons.image_not_supported_outlined),
    ),
    switchModel: SwitchModel.split(
      defaultVal: false,
      setKey: SettingBoxKey.enableImageBlock,
      onTap: (context) => Get.toNamed('/imageBlockSetting'),
    ),
  ),
  // 动态过滤组
  getBanWordModel(
    title: '动态关键词过滤',
    key: SettingBoxKey.banWordForDyn,
    onChanged: (value) {
      DynamicsDataModel.banWordForDyn = value;
      DynamicsDataModel.enableFilter = value.pattern.isNotEmpty;
    },
  ),
  SwitchModel(
    title: '屏蔽带货动态',
    leading: const Icon(CustomIcons.shopping_bag_not_interested),
    setKey: SettingBoxKey.antiGoodsDyn,
    defaultVal: false,
    onChanged: (value) => DynamicsDataModel.antiGoodsDyn = value,
  ),

  // 推荐过滤组
  getBanWordModel(
    title: '标题关键词过滤',
    key: SettingBoxKey.banWordForRecommend,
    onChanged: (value) {
      RecommendFilter.rcmdRegExp = value;
      RecommendFilter.enableFilter = value.pattern.isNotEmpty;
    },
  ),
  getBanWordModel(
    title: 'App推荐/热门/排行榜: 视频分区关键词过滤',
    key: SettingBoxKey.banWordForZone,
    onChanged: (value) {
      VideoHttp.zoneRegExp = value;
      VideoHttp.enableFilter = value.pattern.isNotEmpty;
    },
  ),
];
