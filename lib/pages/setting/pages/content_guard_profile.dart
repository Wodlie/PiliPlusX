import 'package:PiliPlus/common/style.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:material_ui/material_ui.dart';

/// 立场画像页：列出、修改、停用、删除、清空读者自己积累的立场短句。
///
/// 三条不显然的取舍：
///
/// * 列表读的是 `atoms(enabledOnly: false)`。只读启用项会让「停用」变成单向门——
///   用户关掉一条之后再也看不见它，也就没有地方重新打开。
/// * 单条删除不弹确认框。它删的是一句话，删错了还能靠后续反馈重新积累；清空是
///   范围操作，才值得拦一次。
/// * 读取发生在 initState 与每次变更之后，`build` 里不扫 box：build 由重建驱动，
///   在里面读会让「刚写下的值」和「正在显示的值」按帧序打架。
class ContentGuardProfilePage extends StatefulWidget {
  const ContentGuardProfilePage({super.key});

  @override
  State<ContentGuardProfilePage> createState() =>
      _ContentGuardProfilePageState();
}

class _ContentGuardProfilePageState extends State<ContentGuardProfilePage> {
  /// 一次解析即可：仓库是 box 上的薄壳，每次重建都重新抓一次账号 scope 没有收益。
  ProfileRepository? _repository;

  List<ProfileAtom> _atoms = const <ProfileAtom>[];

  /// 上一次操作被拒的原因。
  ///
  /// 拒绝（撞文本 / 空白）必须看得见，但它不是可以用一两秒就消失的 toast：
  /// 用户下一步要去改的那句话就在列表里，提示得留到他动手为止。
  String? _rejection;

  @override
  void initState() {
    super.initState();
    final repository = contentGuardProfileRepository(Accounts.main);
    _repository = repository;
    if (repository != null) {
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
    final controller = TextEditingController(text: atom.text);
    final edited = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return AlertDialog(
          constraints: Style.dialogFixedConstraints,
          title: const Text('修改立场'),
          content: TextField(
            key: const Key('contentGuardProfileEditField'),
            controller: controller,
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
              onPressed: () => Navigator.pop(ctx),
              child: Text(
                '取消',
                style: TextStyle(color: theme.colorScheme.outline),
              ),
            ),
            TextButton(
              key: const Key('contentGuardProfileEditSave'),
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    controller.dispose();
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

  /// 极性 + 来源强度 + 重复次数。
  ///
  /// 方向与强度分开写：两者本来就是两条轴，「举报过」不等于「更不想要」。
  String _describe(ProfileAtom atom) {
    final String polarity = switch (atom.polarity) {
      ProfilePolarity.against => '不想要这类',
      ProfilePolarity.inFavor => '喜欢这类',
    };
    final String source = switch (atom.sourceKind) {
      FeedbackKind.report => '举报',
      FeedbackKind.block => '屏蔽',
      FeedbackKind.dislike => '点踩',
      FeedbackKind.like => '点赞',
    };
    final String hits = atom.hits > 1 ? ' ×${atom.hits} 次' : '';
    return '$polarity · $source$hits';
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final repository = _repository;
    final rejection = _rejection;
    return Scaffold(
      appBar: AppBar(
        title: const Text('立场画像'),
        actions: [
          if (repository != null)
            IconButton(
              key: const Key('contentGuardProfileClear'),
              icon: const Icon(Icons.delete_sweep_outlined),
              tooltip: '清空全部',
              onPressed: _atoms.isEmpty ? null : _clear,
            ),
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
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                Expanded(child: _buildBody(theme)),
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
