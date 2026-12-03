import 'dart:io';

import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/pages/setting/pages/content_guard_profile.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 立场画像页：列表、停用、删单条、清空、改文本、以及 box 打不开时的降级。
///
/// 全部走真实的 Hive box（临时目录）而不是内存 fake：页面本身的输入就是
/// `contentGuardProfileRepository(Accounts.main)`，换成 fake 就等于把「读的是哪个
/// box、哪个账号 scope」一起替换掉了。

/// 被测页面用的同一个入口。每次现取：仓库是 box 上的薄壳。
ProfileRepository _repo() {
  final repository = contentGuardProfileRepository(Accounts.main);
  expect(repository, isNotNull, reason: '临时 box 已打开，仓库不该为空');
  return repository!;
}

const String _emptyHint = '还没有积累任何立场。你点踩、举报或屏蔽的评论会慢慢沉淀成一句话。';
const String _unavailableHint = '独立存储不可用，暂时无法显示立场画像';

/// 一个普通的 MaterialApp：页面本身不依赖 GetX（确认框用的是 Navigator.pop），
/// 所以宿主也不需要 GetMaterialApp。
Widget _host(Widget child) => MaterialApp(home: child);

/// 默认 800x600 里几行列表 + AppBar 放得下，但显式钉住更稳：
/// 逻辑尺寸 = physicalSize / dpr，只改前者会有宿主机差异。
void _useTallSurface(WidgetTester tester) {
  tester.view
    ..physicalSize = const Size(1200, 2400)
    ..devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// 在真实事件循环里跑一次真实 I/O：widget 测试体处于 fake-async，
/// 直接 await 一次 Hive 读写会把用例挂住。
Future<void> _real(WidgetTester tester, Future<void> Function() body) async {
  await tester.runAsync(body);
}

/// 让写盘跑完再把结果 pump 回界面。第二轮是因为写入由点击回调发起，
/// 只在第一轮 flush 时断言可能早于落盘。
Future<void> _flushShort(WidgetTester tester) async {
  for (var i = 0; i < 2; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 150)),
    );
    await tester.pump();
  }
  // 对话框的退场动画走完，否则「对话框已关」的断言会撞上还在树上的旧面板。
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
}

/// 提示还有 2 秒的显示计时器，所以在断言提示之后单独收尾，别在这里走完它。
Future<void> _flushRealAsync(WidgetTester tester) async {
  await _flushShort(tester);
  // 走完提示的显示计时器与退场动画，残留 timer 会让用例在拆树时失败。
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _settleTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 5));
}

/// 直接写仓库，跟 2B 的产物同一条路径（页面之后再从 box 读回来）。
Future<void> _seed(
  WidgetTester tester,
  List<(String, ProfilePolarity, FeedbackKind)> entries,
) => _real(tester, () async {
  final repository = _repo();
  for (final entry in entries) {
    await repository.add(
      text: entry.$1,
      polarity: entry.$2,
      sourceKind: entry.$3,
    );
  }
});

Future<void> _pumpPage(WidgetTester tester) async {
  await tester.pumpWidget(_host(const ContentGuardProfilePage()));
  await tester.pump();
}

Switch _rowSwitch(WidgetTester tester, String id) => tester.widget<Switch>(
  find.byKey(ValueKey<String>('contentGuardProfileSwitch-$id')),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_guard_profile_page_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
    // 先把整条入口路径热一遍：页面在 initState 里就会读 `Accounts.main` 的 scope，
    // 而首次解析游客身份会顺带生成 buvid 并写 localCache。放在 setUpAll 的
    // 真实事件循环里跑完，别让那次写盘落进某个用例的 fake-async。
    expect(contentGuardProfileRepository(Accounts.main), isNotNull);
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  /// 每个用例都从空画像开始：所有用例共用同一个 guest 持久 bucket。
  Future<void> resetProfile(WidgetTester tester) =>
      _real(tester, () => _repo().clear());

  testWidgets('lists_enabled_and_disabled_atoms', (tester) async {
    _useTallSurface(tester);
    await resetProfile(tester);
    await _seed(tester, [
      ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
      ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
    ]);

    // 停用一条：列表仍必须把它列出来，否则用户没有地方重新启用。
    final target = _repo().atoms(enabledOnly: false).last;
    await _real(tester, () => _repo().setEnabled(target.id, false));

    await _pumpPage(tester);

    expect(find.text('抽奖评论'), findsOneWidget);
    expect(find.text('钓鱼标题'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));
    expect(_rowSwitch(tester, target.id).value, isFalse);
    // 次数字样只在 hits > 1 时出现，这里每条都只出现一次。
    expect(find.textContaining('次'), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('toggling_switch_persists', (tester) async {
    _useTallSurface(tester);
    await resetProfile(tester);
    await _seed(tester, [
      ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
    ]);

    final atom = _repo().atoms(enabledOnly: false).single;
    expect(atom.enabled, isTrue);

    await _pumpPage(tester);
    await tester.tap(
      find.byKey(ValueKey<String>('contentGuardProfileSwitch-$atom.id')),
    );
    await _flushRealAsync(tester);

    // 断言读的是仓库本身，不是界面：页面重建后的 Switch 也一并核对。
    final readBack = _repo().atoms(enabledOnly: false).single;
    expect(readBack.enabled, isFalse);
    expect(_repo().atoms(), isEmpty);
    expect(_rowSwitch(tester, atom.id).value, isFalse);

    await _settleTimers(tester);
  });

  testWidgets('deleting_one_keeps_the_others', (tester) async {
    _useTallSurface(tester);
    await resetProfile(tester);
    await _seed(tester, [
      ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
      ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
    ]);

    final doomed = _repo().atoms(enabledOnly: false).first;
    final survivor = _repo().atoms(enabledOnly: false).last;
    expect(doomed.text, isNot(survivor.text));

    await _pumpPage(tester);
    await tester.tap(
      find.byKey(ValueKey<String>('contentGuardProfileDelete-${doomed.id}')),
    );
    await _flushRealAsync(tester);

    final remaining = _repo().atoms(enabledOnly: false);
    expect(remaining, hasLength(1));
    expect(remaining.single.id, survivor.id);
    expect(remaining.single.text, survivor.text);
    expect(find.text(doomed.text), findsNothing);
    expect(find.text(survivor.text), findsOneWidget);

    await _settleTimers(tester);
  });

  testWidgets('clear_empties_the_list', (tester) async {
    _useTallSurface(tester);
    await resetProfile(tester);
    await _seed(tester, [
      ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
      ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
    ]);

    await _pumpPage(tester);
    await tester.tap(find.byKey(const Key('contentGuardProfileClear')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 清空是范围操作，必须先确认；对话框里的「确认」才真正清。
    expect(find.text('确认清空'), findsOneWidget);
    await tester.tap(
      find.byKey(const Key('contentGuardProfileClearConfirm')),
    );
    await _flushRealAsync(tester);

    expect(_repo().atoms(enabledOnly: false), isEmpty);
    expect(find.text(_emptyHint), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('empty_profile_shows_the_explanation', (tester) async {
    _useTallSurface(tester);
    await resetProfile(tester);

    await _pumpPage(tester);

    expect(find.text(_emptyHint), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    // 空画像下清空没有意义：按钮在，但不可点。
    expect(
      tester
          .widget<IconButton>(
            find.byKey(const Key('contentGuardProfileClear')),
          )
          .onPressed,
      isNull,
    );

    await _settleTimers(tester);
  });

  testWidgets('edit_collision_shows_a_message_and_changes_nothing', (
    tester,
  ) async {
    _useTallSurface(tester);
    await resetProfile(tester);
    await _seed(tester, [
      ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
      ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
    ]);

    final edited = _repo().atoms(enabledOnly: false).first;
    final other = _repo().atoms(enabledOnly: false).last;
    expect(other.text, isNot(edited.text));

    await _pumpPage(tester);
    await tester.tap(find.text(edited.text));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 改成另一条已经存在的文本：updateText 拒绝写入。
    await tester.enterText(
      find.byKey(const Key('contentGuardProfileEditField')),
      other.text,
    );
    await tester.tap(find.byKey(const Key('contentGuardProfileEditSave')));
    await _flushShort(tester);

    // 提示只在拒绝写入时出现；撞文本时 updateText 返回 false。
    expect(find.text('已有相同的立场'), findsWidgets);
    final after = _repo().atoms(enabledOnly: false);
    expect(after, hasLength(2));
    expect(
      after.map((atom) => atom.text).toSet(),
      <String>{'抽奖评论', '钓鱼标题'},
    );

    await _settleTimers(tester);
  });

  testWidgets('editing_successfully_rewrites_the_sentence', (tester) async {
    _useTallSurface(tester);
    await resetProfile(tester);
    await _seed(tester, [
      ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
    ]);

    final atom = _repo().atoms(enabledOnly: false).single;
    await _pumpPage(tester);
    await tester.tap(find.text(atom.text));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    await tester.enterText(
      find.byKey(const Key('contentGuardProfileEditField')),
      '机器人刷评论',
    );
    await tester.tap(find.byKey(const Key('contentGuardProfileEditSave')));
    await _flushRealAsync(tester);

    final readBack = _repo().atoms(enabledOnly: false).single;
    expect(readBack.id, atom.id);
    expect(readBack.text, '机器人刷评论');
    // 编辑不是新增：次数与停用状态都原样带过去。
    expect(readBack.hits, atom.hits);
    expect(readBack.enabled, atom.enabled);
    expect(find.text('机器人刷评论'), findsOneWidget);
    expect(find.text(atom.text), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('degrades_without_the_box', (tester) async {
    _useTallSurface(tester);

    final savedBox = GStorage.contentGuard;
    GStorage.contentGuard = null;
    try {
      await _pumpPage(tester);

      expect(find.text(_unavailableHint), findsOneWidget);
      // 不是提示后照常提供入口：这里根本没有可读写的入口。
      expect(find.byType(Switch), findsNothing);
      expect(find.byKey(const Key('contentGuardProfileClear')), findsNothing);
      expect(find.text(_emptyHint), findsNothing);
    } finally {
      GStorage.contentGuard = savedBox;
      await _settleTimers(tester);
    }
  });
}
