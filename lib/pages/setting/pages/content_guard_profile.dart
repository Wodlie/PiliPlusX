import 'package:PiliPlus/common/style.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/services/content_guard/feedback/stance_draft.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft_transport.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 立场画像页：列出、修改、停用、删除、清空读者自己积累的立场短句，并从这里
/// 手动添加、或从已有的反馈账本提炼。
///
/// 三处不显然的取舍：
///
/// * 列表读的是 `atoms(enabledOnly: false)`。只读启用项会让「停用」变成单向门——
///   用户关掉一条之后再也看不见它，也就没有地方重新打开。
/// * 单条删除不弹确认框。它删的是一句话，删错了还能靠后续反馈重新积累；清空是
///   范围操作，才值得拦一次。
/// * 读取发生在 initState 与每次变更之后，`build` 里不扫 box：build 由重建驱动，
///   在里面读会让「刚写下的值」和「正在显示的值」按帧序打架。
class ContentGuardProfilePage extends StatefulWidget {
  const ContentGuardProfilePage({
    super.key,
    this.draftTransport,
    this.store,
  });

  /// 提炼立场用的传输。[null] 时按设置现取（见
  /// [contentGuardRuleDraftTransport]）。
  ///
  /// 与规则卡片页同一条注入口，理由也一样：唯一需要替换的是「发一次请求」这
  /// 一步，仓库、box 与账号 scope 都仍是页面本来就该读的真实对象。
  final RuleDraftTransport? draftTransport;

  /// 画像与账本的存储。[null] 时读真实的 ContentGuard box。
  ///
  /// 与 [draftTransport] 同一个理由的另一半：页面要替换的只有「数据存在哪」这
  /// 一层，而账号 scope 仍由 [Accounts.main] 解析，所以注进来的 store 得到的
  /// 仍是同一套作用域语义。测试给内存实现即可，不必驱动真实 Hive —— 那条路要
  /// 在 fake-async 与真实事件循环之间来回切换，而 Hive 的写是串行的，切换顺序
  /// 一旦错位就会静默死等。
  final KeyValueStore? store;

  @override
  State<ContentGuardProfilePage> createState() =>
      _ContentGuardProfilePageState();
}

/// 作用域不一致时说的那一句。
///
/// 画像与根判定读主账号，点赞/点踩/举报写的是回复账号的账本。两者 scope 不同
/// 时读对方账本等于把另一个账号的反馈算进这个账号的画像里，所以这里既不说
/// 「没有反馈」，也不去读——只把原因摆出来。
const String scopeMismatchHint =
    '点赞与举报由另一个账号采集，和主账号不在同一存储作用域；'
    '为避免把那个账号的反馈算进这个账号的画像，这里不提供提炼。';

String _polarityLabel(ProfilePolarity polarity) => switch (polarity) {
  ProfilePolarity.against => '不想要这类',
  ProfilePolarity.inFavor => '喜欢这类',
};

String _sourceKindLabel(FeedbackKind kind) => switch (kind) {
  FeedbackKind.report => '举报',
  FeedbackKind.block => '屏蔽',
  FeedbackKind.dislike => '点踩',
  FeedbackKind.like => '点赞',
};

const String _httpCodePrefix = 'http_';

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

/// 账本为空时的那一句。AI 未配置的提示由 [contentGuardAiUnconfiguredHint]
/// 提供，规则卡片页与本页共用，避免两处文案漂移。
const String _noFeedbackHint = '还没有可提炼的反馈';

class _ContentGuardProfilePageState extends State<ContentGuardProfilePage> {
  /// 一次解析即可：仓库是 box 上的薄壳，每次重建都重新抓一次账号 scope 没有收益。
  ProfileRepository? _repository;

  /// 与 [_repository] 同一账号作用域的账本读取口。
  ///
  /// 两个都从 [Accounts.main] 构造，所以 scope 天然一致；分开只是因为读事件与
  /// 写立场各有各的对象。
  FeedbackRecorder? _recorder;

  List<ProfileAtom> _atoms = const <ProfileAtom>[];

  /// 上一次操作被拒的原因。
  ///
  /// 拒绝（撞文本 / 空白 / 作用域不一致）必须看得见，但它不是可以用一两秒就
  /// 消失的 toast：用户下一步要去改的那句话就在列表里，提示得留到他动手为止。
  String? _rejection;

  @override
  void initState() {
    super.initState();
    final repository = contentGuardProfileRepository(
      Accounts.main,
      injectedStore: widget.store,
    );
    _repository = repository;
    if (repository != null) {
      _recorder = contentGuardFeedbackRecorder(
        Accounts.main,
        injectedStore: widget.store,
      );
      // 首帧之前没有可标脏的树，直接赋值。
      _atoms = repository.atoms(enabledOnly: false);
    }
  }

  void _reload() {
    final repository = _repository;
    if (repository == null || !mounted) {
      return;
    }
    setState(() {
      _atoms = repository.atoms(enabledOnly: false);
      _rejection = null;
    });
  }

  void _reject(String reason) {
    if (!mounted) {
      return;
    }
    setState(() => _rejection = reason);
  }

  /// 采集作用域是否就是画像作用域。
  ///
  /// 只比较 scope，不调用 `events()`：真要读另一个账号账本的动作，正是这里
  /// 要拦下的那一步。
  bool _collectorSharesScope(ProfileRepository repository) {
    final collector = contentGuardFeedbackRecorder(
      Accounts.reply,
      injectedStore: widget.store,
    );
    return collector != null &&
        collector.accountScopeId == repository.accountScopeId;
  }

  Future<void> _setEnabled(ProfileAtom atom, bool enabled) async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    await repository.setEnabled(atom.id, enabled);
    _reload();
  }

  Future<void> _remove(ProfileAtom atom) async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    await repository.remove(atom.id);
    _reload();
  }

  Future<void> _clear() async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    // 用 Navigator 直返而不是 showConfirmDialog：后者的确认按钮走 Get.back，
    // 而这里要的是一个确定会关掉这个对话框的布尔值。
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        constraints: Style.dialogFixedConstraints,
        title: const Text('确认清空'),
        content: const Text('确定清空全部立场短句？此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              '取消',
              style: TextStyle(color: Theme.of(ctx).colorScheme.outline),
            ),
          ),
          TextButton(
            key: const Key('contentGuardProfileClearConfirm'),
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

  Future<void> _editText(ProfileAtom atom) async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    final edited = await showDialog<String>(
      context: context,
      builder: (ctx) => _ProfileEditDialog(initialText: atom.text),
    );
    if (edited == null) {
      return;
    }
    // 空白和「与另一条撞文本」是两个原因，不能共用一句提示。
    final canonical = ProfileRepository.normalize(edited);
    if (canonical.isEmpty) {
      _reject('立场不能为空');
      return;
    }
    if (canonical == atom.text) {
      return;
    }
    if (!await repository.updateText(atom.id, edited)) {
      // 撞文本时 updateText 拒绝写入，所以这里只有一句话要说，不需要回滚。
      _reject('已有相同的立场');
      return;
    }
    _reload();
  }

  /// 手动添加一条立场。
  ///
  /// [FeedbackKind.like] 只是没有反馈事件时的来源记录；真正的「手动」由
  /// [ProfileAtom.isManual] 标记，权重与淘汰排序另按这个标记抬高，所以负向
  /// 手动立场既不会显示成「点赞」，也不会在满额时先被丢掉。同文同向不是错误——
  /// 仓库按文本去重，第二次只会 `hits+1`——所以这里既不弹二次确认也不拦。
  Future<void> _openAdd() async {
    final repository = _repository;
    if (repository == null) {
      return;
    }
    final added = await showDialog<(String, ProfilePolarity)>(
      context: context,
      builder: (ctx) => const _ProfileAddDialog(),
    );
    if (added == null) {
      return;
    }
    final (String text, ProfilePolarity chosen) = added;
    await repository.add(
      text: text,
      polarity: chosen,
      sourceKind: FeedbackKind.like,
      isManual: true,
    );
    _reload();
  }

  /// 「从反馈提炼」的整条流程。
  ///
  /// 只读、只写同一个账号作用域：画像和根判定读主账号，而点赞/点踩/举报写的是
  /// 回复账号的账本，两者 scope 不同时读对方账本会把另一个账号的反馈算进这个人
  /// 的画像里，所以直接拦下并说明原因。
  ///
  /// 候选全程只活在对话框里，采纳之前不写仓库：模型推测出来的一句话若直接入库，
  /// 它会参与后续每一次评论判定，而用户从没看过它。
  Future<void> _openDistill() async {
    final repository = _repository;
    final recorder = _recorder;
    if (repository == null || recorder == null) {
      return;
    }
    final String scopeAtStart = repository.accountScopeId;
    if (!_collectorSharesScope(repository)) {
      _reject(scopeMismatchHint);
      return;
    }
    // 先看有没有东西可提炼，再问 AI 是否配置：账本为空时把人引去配置 AI，
    // 配完回来这里仍然没有可提炼的反馈。
    final List<StanceSourceEvent> evidence = selectStanceEvidence(
      recorder.events(),
    );
    if (evidence.isEmpty) {
      SmartDialog.showToast(_noFeedbackHint);
      return;
    }
    final transport = widget.draftTransport ?? contentGuardRuleDraftTransport();
    if (transport == null) {
      // 没有端点/模型/密钥就没有可以发出去的东西：直接说清楚该去哪儿填，
      // 而不是摆一个必然失败的对话框。
      SmartDialog.showToast(contentGuardAiUnconfiguredHint);
      return;
    }

    final String prompt = StanceDraftPrompt.build(
      evidence: evidence,
      existing: repository.atoms(enabledOnly: false),
    );

    var generating = true;
    var retryable = true;
    String? errorText;
    StanceDraftResult? result;
    final Set<int> picked = <int>{};
    var started = false;

    /// 作用域在这一刻是否仍然是发起时的那个。
    ///
    /// 主账号必须现读：`repository` 是页面初始化时按当时主账号构造的薄壳，
    /// 它的 `accountScopeId` 不会随后台切号而变，拿它和 `scopeAtStart` 比是
    /// 永真式。切号后继续读旧仓库，就会把旧账号的画像写进新账号的作用域。
    bool sameScope() {
      final current = contentGuardProfileRepository(
        Accounts.main,
        injectedStore: widget.store,
      );
      return current != null &&
          current.accountScopeId == scopeAtStart &&
          _collectorSharesScope(current);
    }

    final List<StanceDraftCandidate>? accepted =
        await showDialog<List<StanceDraftCandidate>>(
          context: context,
          builder: (ctx) {
            return StatefulBuilder(
              builder: (ctx, setLocal) {
                Future<void> generate() async {
                  // 重试走同一个入口，所以这两个字段在这里复位：不清掉上一次
                  // 的错误文案，重试期间屏幕上还会挂着那句已经过期的提示。
                  setLocal(() {
                    generating = true;
                    errorText = null;
                    // A retry after a failed decode must not leave the previous
                    // (possibly empty) draft on screen while the new request is
                    // in flight.
                    result = null;
                    picked.clear();
                  });
                  try {
                    // 提示词、回答与候选都不进日志：三者都含用户的评论内容。
                    final raw = await transport.draftRules(prompt);
                    if (!ctx.mounted) {
                      return;
                    }
                    // 生成途中换了账号：这份回答属于另一个 scope，既不能显示
                    // 也不能保存。
                    if (!sameScope()) {
                      setLocal(() {
                        generating = false;
                        retryable = false;
                        errorText = scopeMismatchHint;
                      });
                      return;
                    }
                    final decoded = StanceDraftResult.decode(
                      raw,
                      evidence: evidence,
                      existing: repository.atoms(enabledOnly: false),
                    );
                    setLocal(() {
                      generating = false;
                      retryable = true;
                      result = decoded;
                      // A parse failure is not "the model found nothing": say
                      // what happened and keep the retry button, because a
                      // second answer may well be well-formed.
                      errorText = decoded.parseFailed ? '模型返回格式无法解析' : null;
                      // 默认全选：候选是就着这批反馈生成的，逐条取消比逐条勾选
                      // 更接近「这些都是我要的，除了这一条」。
                      picked
                        ..clear()
                        ..addAll(
                          List<int>.generate(
                            decoded.candidates.length,
                            (index) => index,
                          ),
                        );
                    });
                  } on RuleDraftException catch (error) {
                    if (!ctx.mounted) {
                      return;
                    }
                    setLocal(() {
                      generating = false;
                      errorText = _draftErrorText(error);
                      retryable = error.retryable;
                    });
                  } on Object {
                    // 契约上传输只抛 [RuleDraftException]；真漏出一种别的异常时，
                    // 也不能让它冒到页面之外变成一次没有解释的崩溃。
                    if (!ctx.mounted) {
                      return;
                    }
                    setLocal(() {
                      generating = false;
                      errorText = '生成失败';
                      retryable = true;
                    });
                  }
                }

                if (!started) {
                  started = true;
                  // 请求在对话框建好之后才发：build 期间调 setLocal 会撞上
                  // 「setState() called during build」，微任务正好落在本帧之后。
                  Future<void>.microtask(generate);
                }

                // 外层变量被两个闭包共用，dart 不会对它们做非空提升；先拷成
                // final 局部量，下面才拿得到非空类型。
                final draft = result;
                final bool formatFailed = draft?.parseFailed == true;
                final String? message = errorText;
                final theme = Theme.of(ctx);
                return AlertDialog(
                  constraints: Style.dialogFixedConstraints,
                  title: Text(
                    draft == null || formatFailed ? '从反馈提炼立场' : '候选立场',
                  ),
                  content: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (draft == null || formatFailed) ...[
                          if (generating) const Text('正在把这些反馈归纳成一句话的立场…'),
                          if (message != null) ...[
                            if (generating) const SizedBox(height: 8),
                            Text(
                              message,
                              key: const Key('contentGuardProfileDistillError'),
                              style: TextStyle(color: theme.colorScheme.error),
                            ),
                          ],
                        ] else ...[
                          Text(
                            draft.rejectedCount > 0
                                ? '归纳出 ${draft.candidates.length} 条候选，'
                                      '${draft.rejectedCount} 条无法识别已跳过'
                                : '归纳出 ${draft.candidates.length} 条候选',
                            style: theme.textTheme.titleSmall,
                          ),
                          const SizedBox(height: 8),
                          if (draft.candidates.isEmpty)
                            Text(
                              '没能从这些反馈里归纳出新的立场',
                              style: TextStyle(
                                color: theme.colorScheme.outline,
                              ),
                            )
                          else
                            for (
                              var index = 0;
                              index < draft.candidates.length;
                              index++
                            )
                              CheckboxListTile(
                                key: ValueKey<String>(
                                  'contentGuardProfileCandidate-$index',
                                ),
                                dense: true,
                                value: picked.contains(index),
                                onChanged: (value) => setLocal(() {
                                  if (value == true) {
                                    picked.add(index);
                                  } else {
                                    picked.remove(index);
                                  }
                                }),
                                title: Text(draft.candidates[index].text),
                                subtitle: Text(
                                  _describeCandidate(draft.candidates[index]),
                                ),
                              ),
                        ],
                      ],
                    ),
                  ),
                  actions: draft == null || formatFailed
                      ? [
                          TextButton(
                            onPressed: generating
                                ? null
                                : () => Navigator.pop(ctx),
                            child: Text(
                              '关闭',
                              style: TextStyle(
                                color: theme.colorScheme.outline,
                              ),
                            ),
                          ),
                          // 不可重试的错误不给「重试」：同一个请求带着同一份设置
                          // 必然同样失败，摆一个必然失败的按钮只会让用户以为是自己
                          // 没点对。解析失败则一定可重试：换一份回答可能就合法了。
                          if (message != null && retryable)
                            TextButton(
                              key: const Key('contentGuardProfileDistillRetry'),
                              onPressed: () {
                                started = true;
                                generate();
                              },
                              child: const Text('重试'),
                            ),
                        ]
                      : [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(
                              '关闭',
                              style: TextStyle(
                                color: theme.colorScheme.outline,
                              ),
                            ),
                          ),
                          if (draft.candidates.isNotEmpty)
                            TextButton(
                              key: const Key('contentGuardProfileAccept'),
                              onPressed: picked.isEmpty
                                  ? null
                                  : () {
                                      final List<int> ordered = picked.toList()
                                        ..sort();
                                      Navigator.pop(ctx, <StanceDraftCandidate>[
                                        for (final index in ordered)
                                          draft.candidates[index],
                                      ]);
                                    },
                              child: Text('采纳选中的 ${picked.length} 条'),
                            ),
                        ],
                );
              },
            );
          },
        );

    if (accepted == null || accepted.isEmpty) {
      return;
    }
    // 保存前再复核一次：生成可能刚刚跨过了一次切号。
    if (!sameScope()) {
      _reject(scopeMismatchHint);
      return;
    }
    for (final candidate in accepted) {
      // 来源强度来自本地回查，不来自模型；同文同向只会 hits+1，不会新增一行。
      await repository.add(
        text: candidate.text,
        polarity: candidate.polarity,
        sourceKind: candidate.sourceKind,
      );
    }
    _reload();
  }

  /// 候选的副标题：极性 + 本地回查得到的最强来源 + 证据条数。
  String _describeCandidate(StanceDraftCandidate candidate) {
    final String polarity = _polarityLabel(candidate.polarity);
    final String kind = _sourceKindLabel(candidate.sourceKind);
    return '$polarity · $kind · ${candidate.evidence.length} 条证据';
  }

  /// 极性 + 来源强度 + 重复次数。
  ///
  /// 方向与强度分开写：两者本来就是两条轴，「举报过」不等于「更不想要」。
  String _describe(ProfileAtom atom) {
    final String hits = atom.hits > 1 ? ' ×${atom.hits} 次' : '';
    final String source = atom.isManual
        ? '手动添加'
        : _sourceKindLabel(atom.sourceKind);
    return '${_polarityLabel(atom.polarity)} · $source$hits';
  }

  Widget _buildAtomRow(ThemeData theme, ProfileAtom atom) {
    // 点击区只包住正文，不包整行：整行 InkWell 会和里面 Switch / 删除按钮争同一个
    // 点击手势，改文本的对话框可能在拨开关时一起弹出来。
    return Row(
      children: [
        Expanded(
          child: InkWell(
            key: ValueKey<String>('contentGuardProfileRow-${atom.id}'),
            onTap: () => _editText(atom),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 0, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 原文照显示是对的：这是用户自己写下的话，不是别人的正文。
                  Text(atom.text, style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 2),
                  Text(
                    _describe(atom),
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
          key: ValueKey<String>('contentGuardProfileSwitch-${atom.id}'),
          value: atom.enabled,
          onChanged: (value) => _setEnabled(atom, value),
        ),
        IconButton(
          key: ValueKey<String>('contentGuardProfileDelete-${atom.id}'),
          icon: const Icon(Icons.delete_outline),
          tooltip: '删除这条立场',
          onPressed: () => _remove(atom),
        ),
        const SizedBox(width: 4),
      ],
    );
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

  /// 固定在底部的一段说明。
  ///
  /// 画像不是即时生效的开关：句子要到下一次判定时才被读进 prompt。说「立即
  /// 生效」就是骗人，所以这句常驻而不是弹一次 toast。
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
              '保存后，下一次评论判定会带上这些立场。',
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
    final rejection = _rejection;
    return Scaffold(
      appBar: AppBar(
        title: const Text('立场画像'),
        actions: [
          if (repository != null) ...[
            IconButton(
              key: const Key('contentGuardProfileAdd'),
              icon: const Icon(Icons.add),
              tooltip: '手动添加立场',
              onPressed: _openAdd,
            ),
            IconButton(
              key: const Key('contentGuardProfileDistill'),
              icon: const Icon(Icons.auto_fix_high),
              tooltip: '从反馈提炼立场',
              onPressed: _openDistill,
            ),
            IconButton(
              key: const Key('contentGuardProfileClear'),
              icon: const Icon(Icons.delete_sweep_outlined),
              tooltip: '清空全部',
              onPressed: _atoms.isEmpty ? null : _clear,
            ),
          ],
        ],
      ),
      // 仓库拿不到时页面整体降级：不是提示，是不提供任何会读写的入口。
      body: repository == null
          ? _buildNotice(theme, '独立存储不可用，暂时无法显示立场画像')
          : Column(
              children: [
                if (rejection != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Text(
                      rejection,
                      key: const Key('contentGuardProfileRejection'),
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                Expanded(child: _buildBody(theme)),
                _buildFooter(theme),
              ],
            ),
    );
  }

  Widget _buildBody(ThemeData theme) {
    if (_atoms.isEmpty) {
      return _buildNotice(
        theme,
        '还没有积累任何立场。你点踩、举报或屏蔽的评论会慢慢沉淀成一句话。',
      );
    }
    return ListView(
      children: [
        for (final atom in _atoms) ...[
          _buildAtomRow(theme, atom),
          const Divider(height: 1),
        ],
        const SizedBox(height: 24),
      ],
    );
  }
}

/// 修改立场文本的对话框。
///
/// 控制器是 State 的字段，`dispose()` 在对话框被真正拆除时自然释放，不再需要
/// 在 `showDialog` 返回后等 300ms 退场动画。
class _ProfileEditDialog extends StatefulWidget {
  const _ProfileEditDialog({required this.initialText});

  final String initialText;

  @override
  State<_ProfileEditDialog> createState() => _ProfileEditDialogState();
}

class _ProfileEditDialogState extends State<_ProfileEditDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialText,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      constraints: Style.dialogFixedConstraints,
      title: const Text('修改立场'),
      content: TextField(
        key: const Key('contentGuardProfileEditField'),
        controller: _controller,
        autofocus: true,
        minLines: 1,
        maxLines: 3,
        decoration: const InputDecoration(
          hintText: '一句话说明你不想要或喜欢哪类内容',
          border: OutlineInputBorder(),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            '取消',
            style: TextStyle(color: theme.colorScheme.outline),
          ),
        ),
        TextButton(
          key: const Key('contentGuardProfileEditSave'),
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

/// 手动添加立场的对话框：文本与极性同属一个 State。
class _ProfileAddDialog extends StatefulWidget {
  const _ProfileAddDialog();

  @override
  State<_ProfileAddDialog> createState() => _ProfileAddDialogState();
}

class _ProfileAddDialogState extends State<_ProfileAddDialog> {
  final TextEditingController _controller = TextEditingController();
  ProfilePolarity _polarity = ProfilePolarity.against;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final String text = _controller.text.trim();
    final int runes = text.runes.length;
    final bool tooLong = runes > ProfileAtom.textMaxLength;
    return AlertDialog(
      constraints: Style.dialogFixedConstraints,
      title: const Text('手动添加立场'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const Key('contentGuardProfileAddInput'),
              controller: _controller,
              autofocus: true,
              minLines: 1,
              maxLines: 3,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: '一句话说明你不想要或喜欢哪类内容',
                border: const OutlineInputBorder(),
                helperText: '$runes/${ProfileAtom.textMaxLength}',
                errorText: tooLong ? '最多 ${ProfileAtom.textMaxLength} 字' : null,
              ),
            ),
            const SizedBox(height: 12),
            RadioGroup<ProfilePolarity>(
              groupValue: _polarity,
              onChanged: (value) {
                if (value != null) {
                  setState(() => _polarity = value);
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final option in ProfilePolarity.values)
                    RadioListTile<ProfilePolarity>(
                      key: ValueKey<String>(
                        'contentGuardProfileAddPolarity-${option.name}',
                      ),
                      dense: true,
                      value: option,
                      title: Text(_polarityLabel(option)),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            '取消',
            style: TextStyle(color: theme.colorScheme.outline),
          ),
        ),
        TextButton(
          key: const Key('contentGuardProfileAddConfirm'),
          onPressed: text.isEmpty || tooLong
              ? null
              : () => Navigator.pop(context, (text, _polarity)),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
