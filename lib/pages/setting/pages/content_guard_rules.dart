import 'package:PiliPlus/common/style.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/pages/setting/widgets/dialog_disposal.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft_transport.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 规则卡片页：建、改、启停、删、清空用户自己写的关键词与作者规则。
///
/// 三处不显然的取舍：
///
/// * 列表列出全部卡片，**含停用项**。只列启用项会让「停用」变成单向门：用户
///   关掉一条之后就再也看不见它，也就没有地方重新打开。
/// * [RuleCardLoadStatus.corrupt] 下不提供任何会走 `upsert` 的入口。仓库对
///   corrupt 的 `upsert` / `setEnabled` / `remove` 一律拒绝，点下去等于什么都
///   没发生——把按钮灰掉，也比让人以为已经写进去好。唯一放行的是 `clear()`：
///   它删的是键本身，正是「清空并重新开始」要的那个动作。
/// * 每次写完都重新 `read()`，页面不留本地卡片列表。写入可能被拒（corrupt、
///   超上限），留一份副本就会把存储里不存在的列表显示给用户。
/// * 「用一句话生成候选」不落任何东西：模型说的只是一份候选，先摆在对话框里
///   让用户逐条勾选，勾中的才走 `upsert`。模型自己写的规则若直接入库，用户就
///   会在评论消失之后才知道有这条规则。
class ContentGuardRulesPage extends StatefulWidget {
  const ContentGuardRulesPage({
    super.key,
    this.draftTransport,
    this.store,
  });

  /// 生成候选用的传输。[null] 时按设置现取（见
  /// [contentGuardRuleDraftTransport]）。
  ///
  /// 留一个注入口是为了让 widget 测试不必联网：真实传输会带着端点与密钥发请求，
  /// 桩传输把这一步换成一段固定的应答文本。它只替换「发一次请求」这一步；仓库
  /// 与账号 scope 仍是页面本来就该读的真实对象，存储那一层另由 [store] 注入。
  final RuleDraftTransport? draftTransport;

  /// 规则卡片的存储。[null] 时读真实的 ContentGuard box。
  ///
  /// 与 [draftTransport] 同一个理由的另一半：页面要替换的只有「数据存在哪」这
  /// 一层，而账号 scope 仍由 [Accounts.main] 解析，所以注进来的 store 得到的
  /// 仍是同一套作用域语义。测试给内存实现即可，不必驱动真实 Hive —— 那条路要
  /// 在 fake-async 与真实事件循环之间来回切换，而 Hive 的写是串行的，切换顺序
  /// 一旦错位就会静默死等。
  final KeyValueStore? store;

  @override
  State<ContentGuardRulesPage> createState() => _ContentGuardRulesPageState();
}

/// 卡片 id 的字面前缀。
///
/// 不用 [RuleCard.ruleIdPrefix]：那个前缀是「卡片 id 再套一层之后的规则 id」
/// （`card.<卡片 id>`），拿它拼卡片 id 会得到 `card.card.1`。
const String _cardIdPrefix = 'card.';

/// 只有整条 id 就是 `card.<数字>` 的卡片参与序号计算。
final RegExp _cardIdPattern = RegExp(r'^card\.(\d+)$');

/// 下一张新卡片的 id：`card.<n>`，`n` 取现有 `card.<数字>` id 的最大值 + 1。
///
/// 异形 id（`card.x`、`my.card.3`）一律忽略：它们不是这张表单写出来的，
/// 让它们参与计算只会把序号推到用户看不懂的地方，而 `card.<n>` 本身已经保证
/// 不会撞上它们。
String nextCardId(List<RuleCard> cards) {
  var highest = 0;
  for (final card in cards) {
    final String? digits = _cardIdPattern.firstMatch(card.id)?.group(1);
    final int? index = digits == null ? null : int.tryParse(digits);
    if (index != null && index > highest) {
      highest = index;
    }
  }
  return '$_cardIdPrefix${highest + 1}';
}

/// 表单里唯一会说「不能保存」的三个原因。
///
/// 与 [RuleCard] 构造里的校验同一套规则，跑在这里是为了在按下保存之前就说清楚，
/// 而不是让构造函数的 [ArgumentError] 抛出去变成一个没人接的异常。
String? _inputProblem({required String value, required String label}) {
  final trimmedValue = value.trim();
  if (trimmedValue.isEmpty) {
    return '内容不能为空';
  }
  if (trimmedValue.runes.length > RuleCard.maxValueRunes) {
    return '内容最多 ${RuleCard.maxValueRunes} 字';
  }
  if (label.trim().runes.length > RuleCard.maxLabelRunes) {
    return '备注最多 ${RuleCard.maxLabelRunes} 字';
  }
  return null;
}

String _kindLabel(RuleCardKind kind) => switch (kind) {
  RuleCardKind.keyword => '关键词',
  RuleCardKind.author => '作者',
};

String _actionLabel(RuleCardAction action) => switch (action) {
  RuleCardAction.collapse => '折叠',
  RuleCardAction.hide => '隐藏',
};

/// 把 [RuleDraftException.code] 翻成一句用户能照做的话。
///
/// 只认稳定 code，从不拼接远端给出的文本：Dio 的 message 里带端点与状态行，
/// 响应体里带模型对用户原话的复述。`http_<status>` 一族把数字取出来单独说，
/// 其余未知 code 原样显示——它比一句含糊的「生成失败」更能指出该改哪。
String _draftErrorText(RuleDraftException error) {
  final String code = error.code;
  if (code.startsWith(_httpCodePrefix)) {
    return '服务返回 ${code.substring(_httpCodePrefix.length)}';
  }
  return switch (code) {
    RuleDraftException.missingApiKey => '未配置 API Key（若端点无需鉴权，请在服务配置里打开无鉴权开关）',
    RuleDraftException.timeout => '请求超时',
    RuleDraftException.network => '网络错误',
    RuleDraftException.empty => '服务返回了空内容',
    _ => code,
  };
}

const String _httpCodePrefix = 'http_';

class _ContentGuardRulesPageState extends State<ContentGuardRulesPage> {
  /// 一次解析即可：仓库是 box 上的薄壳，每次重建都重新抓一遍账号 scope 没有收益。
  RuleCardRepository? _repository;

  /// 上一次读到的文档，含它的状态。
  ///
  /// 状态必须留在页面上：corrupt 与 absent 的卡片列表都是空的，只有
  /// [RuleCardDocument.status] 能分开「一条没存」和「存了但读不出来」。
  RuleCardDocument _document = const RuleCardDocument(
    cards: <RuleCard>[],
    status: RuleCardLoadStatus.absent,
  );

  @override
  void initState() {
    super.initState();
    final repository = contentGuardRuleCardRepository(
      Accounts.main,
      injectedStore: widget.store,
    );
    _repository = repository;
    if (repository != null) {
      // 首帧之前没有可标脏的树，直接赋值。
      _document = repository.read();
    }
  }

  void _reload() {
    final repository = _repository;
    if (repository == null || !mounted) {
      return;
    }
    setState(() => _document = repository.read());
  }

  bool get _isCorrupt => _document.status == RuleCardLoadStatus.corrupt;

  /// corrupt 下新增也走 `upsert`，会被拒；到上限后 `write` 会抛上限错误。
  /// 两种都不给按。
  bool get _canAdd => !_isCorrupt && _document.cards.length < RuleCard.maxCards;

  Future<void> _setEnabled(RuleCard card, bool enabled) async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    await repository.setEnabled(card.id, enabled);
    _reload();
  }

  Future<void> _remove(RuleCard card) async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    await repository.remove(card.id);
    _reload();
  }

  /// 正常状态下的清空。
  ///
  /// 用 Navigator 直返而不是 showConfirmDialog：后者的确认按钮走 Get.back，
  /// 而这里要的是一个确定会关掉这个对话框的布尔值。
  Future<void> _clear() async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        constraints: Style.dialogFixedConstraints,
        title: const Text('确认清空'),
        content: const Text('确定清空全部规则卡片？此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              '取消',
              style: TextStyle(color: Theme.of(ctx).colorScheme.outline),
            ),
          ),
          TextButton(
            key: const Key('contentGuardRulesClearConfirm'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认'),
          ),
        ],
      ),
    );
    if (confirmed != true) {
      return;
    }
    await repository.clear();
    _reload();
  }

  /// corrupt 下的「清空并重新开始」不再二次确认。
  ///
  /// 这个按钮只在存储读不出来的时候出现，按钮文案本身就是「清空并重新开始」，
  /// 再叠一层确认框只是把唯一的出口又锁上一道。
  Future<void> _clearCorrupt() async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    await repository.clear();
    _reload();
  }

  /// [RuleCard.label] 的上限（60 字）比候选的 rationale 上限（80 字）小。
  ///
  /// 原样透传会让 [RuleCard] 的构造在采纳那一刻抛 [ArgumentError]，把一次已经
  /// 成功的生成变成崩溃。按 rune 截断而不是按 UTF-16 下标，否则会切出半个代理对。
  String? _labelOf(String? rationale) {
    if (rationale == null) return null;
    if (rationale.runes.length <= RuleCard.maxLabelRunes) return rationale;
    final StringBuffer buffer = StringBuffer();
    var written = 0;
    for (final int rune in rationale.runes) {
      if (written >= RuleCard.maxLabelRunes) break;
      buffer.writeCharCode(rune);
      written++;
    }
    return buffer.toString();
  }

  /// 「用一句话生成候选」的整条流程。
  ///
  /// 输入与候选在同一个对话框里换页，而不是先关输入框再开候选框：生成失败时
  /// 用户要能就着那句话改一个词再试，换一个对话框就得重敲一遍，而且中间那一
  /// 帧页面上什么也没有，看起来像什么都没发生。
  ///
  /// 候选全程只活在对话框里，采纳之前不写仓库：一条由模型推测出来的规则若直接
  /// 入库，用户会在评论忽然消失之后才发现有这条规则，而那时没有任何地方解释它
  /// 是从哪来的。
  Future<void> _openDraft() async {
    final repository = _repository;
    if (repository == null || !_canAdd) {
      return;
    }
    final transport = widget.draftTransport ?? contentGuardRuleDraftTransport();
    if (transport == null) {
      // 没有端点/模型/凭据就没有可以发出去的东西：直接说清楚该去哪儿填，
      // 而不是先摆一个输入框，再让用户敲完才在提交时撞上 missing_api_key。
      SmartDialog.showToast('请先在「AI 判定服务配置」里填写端点、模型与 Key');
      return;
    }
    final inputController = TextEditingController();
    var generating = false;
    // 不可重试的错误没有「重试」：同一个请求带着同一份设置必然同样失败。
    var retryable = true;
    String? errorText;
    RuleDraftResult? result;
    final selected = <int>{};

    final accepted = await showDialog<List<RuleDraftCandidate>>(
      context: context,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            Future<void> generate() async {
              if (generating) return;
              final preference = inputController.text.trim();
              if (preference.isEmpty) return;
              setLocal(() {
                generating = true;
                errorText = null;
              });
              final existing = repository.read().cards;
              final prompt = RuleDraftPrompt.buildPrompt(
                preference: preference,
                existing: existing,
              );
              try {
                // 提示词、回答与候选都不进日志：三者都含用户自己写的那句话。
                final raw = await transport.draftRules(prompt);
                final decoded = RuleDraftResult.decode(raw, existing: existing);
                if (!ctx.mounted) return;
                setLocal(() {
                  generating = false;
                  retryable = true;
                  result = decoded;
                  // 默认全选：候选来自用户刚写的那句话，逐条取消比逐条勾选
                  // 更接近「这些都是我要的，除了这一条」。
                  selected
                    ..clear()
                    ..addAll(
                      List<int>.generate(
                        decoded.candidates.length,
                        (index) => index,
                      ),
                    );
                });
              } on RuleDraftException catch (error) {
                if (!ctx.mounted) return;
                setLocal(() {
                  generating = false;
                  errorText = _draftErrorText(error);
                  retryable = error.retryable;
                });
              } on Object {
                // 契约上传输只抛 [RuleDraftException]；真漏出一种别的异常时，
                // 也不能让它冒到页面之外变成一次没有解释的崩溃。
                if (!ctx.mounted) return;
                setLocal(() {
                  generating = false;
                  errorText = '生成失败';
                  retryable = true;
                });
              }
            }

            // 外层变量被两个闭包共用，dart 不会对它们做非空提升；先拷成 final
            // 局部量，下面才拿得到非空类型。
            final draft = result;
            final String? message = errorText;
            return AlertDialog(
              constraints: Style.dialogFixedConstraints,
              title: Text(draft == null ? '用一句话生成候选' : '候选规则'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (draft == null) ...[
                      TextField(
                        key: const Key('contentGuardRulesDraftInput'),
                        controller: inputController,
                        minLines: 2,
                        maxLines: 4,
                        enabled: !generating,
                        decoration: const InputDecoration(
                          labelText: '你不想看到什么',
                          border: OutlineInputBorder(),
                          hintText: '例如：不想看剧透和引战的评论',
                        ),
                      ),
                      if (message != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          message,
                          key: const Key('contentGuardRulesDraftError'),
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                      ],
                    ] else ...[
                      Text(
                        draft.rejectedCount > 0
                            ? '识别出 ${draft.candidates.length} 条候选，'
                                  '${draft.rejectedCount} 条无法识别已跳过'
                            : '识别出 ${draft.candidates.length} 条候选',
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      if (draft.candidates.isEmpty)
                        Text(
                          '没能从这句话里归纳出规则',
                          style: TextStyle(color: theme.colorScheme.outline),
                        )
                      else
                        for (
                          var index = 0;
                          index < draft.candidates.length;
                          index++
                        )
                          CheckboxListTile(
                            key: ValueKey<String>(
                              'contentGuardRulesCandidate-$index',
                            ),
                            dense: true,
                            value: selected.contains(index),
                            onChanged: (value) => setLocal(() {
                              if (value == true) {
                                selected.add(index);
                              } else {
                                selected.remove(index);
                              }
                            }),
                            title: Text(
                              '${_kindLabel(draft.candidates[index].kind)} '
                              '${draft.candidates[index].value}',
                            ),
                            subtitle: Text(
                              _describeCandidate(draft.candidates[index]),
                            ),
                          ),
                    ],
                  ],
                ),
              ),
              actions: draft == null
                  ? [
                      TextButton(
                        onPressed: generating ? null : () => Navigator.pop(ctx),
                        child: Text(
                          '取消',
                          style: TextStyle(color: theme.colorScheme.outline),
                        ),
                      ),
                      // 不可重试的错误不给「重试」：同一个请求带着同一份设置必然
                      // 同样失败，摆一个必然失败的按钮只会让用户以为是自己没点对。
                      if (message != null && retryable)
                        TextButton(
                          key: const Key('contentGuardRulesDraftRetry'),
                          onPressed: generate,
                          child: const Text('重试'),
                        ),
                      TextButton(
                        key: const Key('contentGuardRulesDraftGenerate'),
                        // generating 期间按钮连回调都不挂：这是「不允许重复提交」
                        // 唯一不需要靠额外状态位维持的写法。
                        onPressed: generating ? null : generate,
                        child: generating
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Text('生成'),
                      ),
                    ]
                  : [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: Text(
                          '关闭',
                          style: TextStyle(color: theme.colorScheme.outline),
                        ),
                      ),
                      if (draft.candidates.isNotEmpty)
                        TextButton(
                          key: const Key('contentGuardRulesAccept'),
                          onPressed: selected.isEmpty
                              ? null
                              : () {
                                  final picked = selected.toList()..sort();
                                  Navigator.pop(ctx, <RuleDraftCandidate>[
                                    for (final index in picked)
                                      draft.candidates[index],
                                  ]);
                                },
                          child: Text('采纳选中的 ${selected.length} 条'),
                        ),
                    ],
            );
          },
        );
      },
    );
    await disposeAfterDialogExit(inputController);
    if (accepted == null || accepted.isEmpty) {
      return;
    }
    // 同一批里每张卡片的 id 必须互不相同：upsert 按 id 覆盖，两张同 id 的卡片
    // 会互相顶掉，用户勾了 3 条却只剩 2 条。所以每采纳一条就把它也放进已用集合
    // （cards），下一条的 id 从这上面继续往后算。
    final cards = repository.read().cards.toList();
    var skipped = 0;
    for (final candidate in accepted) {
      // 到上限时 write 会抛 ArgumentError。截断而不是让异常冒出去，但截断掉的
      // 是用户刚刚勾中的一条，所以必须说出来：静默少写一张卡片，用户只会以为
      // 自己没勾上。
      if (cards.length >= RuleCard.maxCards) {
        skipped++;
        continue;
      }
      final card = RuleCard(
        id: nextCardId(cards),
        // 用户刚刚逐条确认过的候选，采纳一律按启用写入。
        enabled: true,
        kind: candidate.kind,
        value: candidate.value,
        action: candidate.action,
        label: _labelOf(candidate.rationale),
      );
      await repository.upsert(card);
      cards.add(card);
    }
    if (skipped > 0) {
      SmartDialog.showToast('已达 ${RuleCard.maxCards} 条上限，$skipped 条未采纳');
    }
    _reload();
  }

  /// 候选的副标题：动作 + 可选理由，与列表行的 [_describe] 同一副口径。
  String _describeCandidate(RuleDraftCandidate candidate) {
    final rationale = candidate.rationale;
    return rationale == null
        ? _actionLabel(candidate.action)
        : '${_actionLabel(candidate.action)} · $rationale';
  }

  Future<void> _openForm({RuleCard? existing}) async {
    final repository = _repository;
    if (repository == null || _isCorrupt) {
      return;
    }
    // id 在对话框打开时就定下来：新增的两次确定不能写出两张同 id 的卡片。
    final id = existing?.id ?? nextCardId(_document.cards);
    final valueController = TextEditingController(
      text: existing?.value ?? '',
    );
    final labelController = TextEditingController(text: existing?.label ?? '');
    // 类型与动作由外层变量承载，StatefulBuilder 重建时读的就是这里的最新值。
    var kind = existing?.kind ?? RuleCardKind.keyword;
    var action = existing?.action ?? RuleCardAction.collapse;
    // 刚打开的对话框不急着报「内容不能为空」：那会让一个还没输入的表单一开始
    // 就是红字。用户动过之后（或内容超长）才提示，确定按钮则始终跟着校验走。
    var touched = false;
    final card = await showDialog<RuleCard>(
      context: context,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            final problem = _inputProblem(
              value: valueController.text,
              label: labelController.text,
            );
            final valueRunes = valueController.text.trim().runes.length;
            return AlertDialog(
              constraints: Style.dialogFixedConstraints,
              title: Text(existing == null ? '添加规则卡片' : '修改规则卡片'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    RadioGroup<RuleCardKind>(
                      groupValue: kind,
                      onChanged: (value) {
                        if (value != null) {
                          setLocal(() => kind = value);
                        }
                      },
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final option in RuleCardKind.values)
                            RadioListTile<RuleCardKind>(
                              key: ValueKey<String>(
                                'contentGuardRulesKind-${option.name}',
                              ),
                              dense: true,
                              value: option,
                              title: Text(_kindLabel(option)),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const Key('contentGuardRulesValueField'),
                      controller: valueController,
                      minLines: 1,
                      maxLines: 3,
                      onChanged: (_) => setLocal(() => touched = true),
                      decoration: InputDecoration(
                        labelText: '内容',
                        border: const OutlineInputBorder(),
                        hintText: kind == RuleCardKind.keyword
                            ? '评论正文里包含这段文字就命中'
                            : '作者的 uid（数字）',
                        helperText: '$valueRunes/${RuleCard.maxValueRunes}',
                        errorText: touched ? problem : null,
                      ),
                    ),
                    const SizedBox(height: 12),
                    RadioGroup<RuleCardAction>(
                      groupValue: action,
                      onChanged: (value) {
                        if (value != null) {
                          setLocal(() => action = value);
                        }
                      },
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final option in RuleCardAction.values)
                            RadioListTile<RuleCardAction>(
                              key: ValueKey<String>(
                                'contentGuardRulesAction-${option.name}',
                              ),
                              dense: true,
                              value: option,
                              title: Text(_actionLabel(option)),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const Key('contentGuardRulesLabelField'),
                      controller: labelController,
                      minLines: 1,
                      maxLines: 2,
                      onChanged: (_) => setLocal(() {}),
                      decoration: InputDecoration(
                        labelText: '备注（可选）',
                        border: const OutlineInputBorder(),
                        helperText: '最多 ${RuleCard.maxLabelRunes} 字，只用于显示',
                        errorText:
                            labelController.text.trim().runes.length >
                                RuleCard.maxLabelRunes
                            ? '备注最多 ${RuleCard.maxLabelRunes} 字'
                            : null,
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
                  key: const Key('contentGuardRulesSave'),
                  onPressed: problem == null
                      ? () => Navigator.pop(
                          ctx,
                          RuleCard(
                            id: id,
                            // 编辑时原样带过启用状态：改文本不是把它重新打开。
                            enabled: existing?.enabled ?? true,
                            kind: kind,
                            value: valueController.text,
                            action: action,
                            label: labelController.text,
                          ),
                        )
                      : null,
                  child: const Text('保存'),
                ),
              ],
            );
          },
        );
      },
    );
    await disposeAllAfterDialogExit(<TextEditingController>[
      valueController,
      labelController,
    ]);
    if (card == null) {
      return;
    }
    await repository.upsert(card);
    _reload();
  }

  /// 动作 + 可选备注。两者本来就是两条轴，停用走 Switch，不写进这里。
  String _describe(RuleCard card) {
    final label = card.label;
    return label == null
        ? _actionLabel(card.action)
        : '${_actionLabel(card.action)} · $label';
  }

  Widget _buildNotice(ThemeData theme, String text) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(color: theme.colorScheme.outline),
        ),
      ),
    );
  }

  Widget _buildCardRow(ThemeData theme, RuleCard card) {
    // 点击区只包住正文，不包整行：整行 InkWell 会和里面 Switch / 删除按钮争同一个
    // 点击手势，编辑对话框可能在拨开关时一起弹出来。
    return Row(
      children: [
        Expanded(
          child: InkWell(
            key: ValueKey<String>('contentGuardRulesRow-${card.id}'),
            onTap: () => _openForm(existing: card),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 0, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${_kindLabel(card.kind)} ${card.value}',
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _describe(card),
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        Switch(
          key: ValueKey<String>('contentGuardRulesSwitch-${card.id}'),
          value: card.enabled,
          onChanged: (value) => _setEnabled(card, value),
        ),
        IconButton(
          key: ValueKey<String>('contentGuardRulesDelete-${card.id}'),
          icon: const Icon(Icons.delete_outline),
          tooltip: '删除这条规则卡片',
          onPressed: () => _remove(card),
        ),
        const SizedBox(width: 4),
      ],
    );
  }

  Widget _buildCorrupt(ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, color: theme.colorScheme.error),
            const SizedBox(height: 12),
            Text(
              '已保存的规则卡片无法被当前版本读取',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            Text(
              '它们还留在存储里。清空之后可以从零重新开始。',
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.outline),
            ),
            const SizedBox(height: 16),
            FilledButton(
              key: const Key('contentGuardRulesCorruptClear'),
              onPressed: () => _clearCorrupt(),
              child: const Text('清空并重新开始'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(ThemeData theme) {
    if (_isCorrupt) {
      return _buildCorrupt(theme);
    }
    final cards = _document.cards;
    if (cards.isEmpty) {
      return _buildNotice(
        theme,
        '还没有规则卡片。加一条关键词，命中的评论会被折叠或隐藏。',
      );
    }
    return ListView(
      children: [
        for (final card in cards) ...[
          _buildCardRow(theme, card),
          const Divider(height: 1),
        ],
        const SizedBox(height: 24),
      ],
    );
  }

  /// 固定在底部的一段说明。
  ///
  /// 规则集在绑定时冻结，保存不会立刻改变屏幕上已经渲染的评论；说「立即生效」
  /// 就是骗人，所以这句话常驻而不是弹一次 toast。
  Widget _buildFooter(ThemeData theme) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Divider(height: 1),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: Text(
              '保存后需刷新评论列表才生效；判定在本页之外的流程里完成。',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final repository = _repository;
    return Scaffold(
      appBar: AppBar(
        title: const Text('规则卡片'),
        actions: [
          if (repository != null) ...[
            IconButton(
              key: const Key('contentGuardRulesAdd'),
              icon: const Icon(Icons.add),
              tooltip: '添加规则卡片',
              onPressed: _canAdd ? () => _openForm() : null,
            ),
            // 与「添加」同一道门禁：采纳走的也是 upsert，corrupt 下仓库会拒。
            IconButton(
              key: const Key('contentGuardRulesDraft'),
              icon: const Icon(Icons.auto_fix_high),
              tooltip: '用一句话生成候选',
              onPressed: _canAdd ? () => _openDraft() : null,
            ),
            // corrupt 时「清空」不在 AppBar 里：恢复入口是正文里的
            // 「清空并重新开始」，那里才是用户会去找的地方。
            if (!_isCorrupt)
              IconButton(
                key: const Key('contentGuardRulesClear'),
                icon: const Icon(Icons.delete_sweep_outlined),
                tooltip: '清空全部',
                onPressed: _document.cards.isEmpty ? null : () => _clear(),
              ),
          ],
        ],
      ),
      // 仓库拿不到时页面整体降级：不是提示，是不提供任何会读写的入口。
      body: repository == null
          ? _buildNotice(theme, '独立存储不可用，暂时无法管理规则卡片')
          : Column(
              children: [
                Expanded(child: _buildBody(theme)),
                _buildFooter(theme),
              ],
            ),
    );
  }
}
