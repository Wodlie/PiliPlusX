import 'package:PiliPlus/common/style.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/utils/accounts.dart';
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
class ContentGuardRulesPage extends StatefulWidget {
  const ContentGuardRulesPage({super.key});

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
    final repository = contentGuardRuleCardRepository(Accounts.main);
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
                        helperText:
                            '最多 ${RuleCard.maxLabelRunes} 字，只用于显示',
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
    valueController.dispose();
    labelController.dispose();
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
