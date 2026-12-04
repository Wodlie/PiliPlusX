import 'dart:io';

import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/pages/setting/pages/content_guard_rules.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 规则卡片页：列表、启停、删单条、清空、新增、corrupt 恢复，以及 box 打不开时的降级。
///
/// 全部走真实的 Hive box（临时目录）而不是内存 fake：页面本身的输入就是
/// `contentGuardRuleCardRepository(Accounts.main)`，换成 fake 就等于把「读的是哪个
/// box、哪个账号 scope」一起替换掉了。

/// 被测页面用的同一个入口。每次现取：仓库是 box 上的薄壳。
RuleCardRepository _repo() {
  final repository = contentGuardRuleCardRepository(Accounts.main);
  expect(repository, isNotNull, reason: '临时 box 已打开，仓库不该为空');
  return repository!;
}

const String _emptyHint = '还没有规则卡片。加一条关键词，命中的评论会被折叠或隐藏。';
const String _unavailableHint = '独立存储不可用，暂时无法管理规则卡片';
const String _corruptHint = '已保存的规则卡片无法被当前版本读取';
const String _footerHint = '保存后需刷新评论列表才生效；判定在本页之外的流程里完成。';

/// 一个普通的 MaterialApp：页面本身不依赖 GetX（确认框用的是 Navigator.pop），
/// 所以宿主也不需要 GetMaterialApp。
Widget _host(Widget child) => MaterialApp(home: child);

/// 默认 800x600 里几行列表 + AppBar + 底部说明放得下，但显式钉住更稳：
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

/// 走完可能残留的计时器与动画，避免拆树时因为残留 timer 失败。
Future<void> _flushRealAsync(WidgetTester tester) async {
  await _flushShort(tester);
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _settleTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 5));
}

/// 直接写仓库，页面之后再从 box 读回来。
Future<void> _seed(WidgetTester tester, List<RuleCard> cards) =>
    _real(tester, () async {
      final repository = _repo();
      for (final card in cards) {
        await repository.upsert(card);
      }
    });

/// 把一条本版本读不出来的载荷写进本账号的文档键。
///
/// 走的是 [RuleCardRepository] 自己的键构造，而不是在测试里再拼一遍字符串。
Future<void> _corruptStorage(WidgetTester tester) => _real(tester, () async {
  final repository = _repo();
  final raw = HiveKeyValueStore(GStorage.contentGuard!);
  await raw.put(
    ContentGuardStorageKeys.entry(
      RuleCardRepository.domain,
      repository.accountScopeId,
      RuleCardRepository.documentId,
    ),
    '{"schemaVersion": 1, "cards": [{"schemaVersion": 1}]}',
  );
});

Future<void> _pumpPage(WidgetTester tester) async {
  await tester.pumpWidget(_host(const ContentGuardRulesPage()));
  await tester.pump();
}

RuleCard _keyword(String id, String value) =>
    RuleCard(id: id, kind: RuleCardKind.keyword, value: value, action: RuleCardAction.collapse);

Switch _rowSwitch(WidgetTester tester, String id) => tester.widget<Switch>(
  find.byKey(ValueKey<String>('contentGuardRulesSwitch-$id')),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_guard_rules_page_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
    // 先把整条入口路径热一遍：页面在 initState 里就会读 `Accounts.main` 的 scope，
    // 而首次解析游客身份会顺带生成 buvid 并写 localCache。放在 setUpAll 的
    // 真实事件循环里跑完，别让那次写盘落进某个用例的 fake-async。
    expect(contentGuardRuleCardRepository(Accounts.main), isNotNull);
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  /// 每个用例都从空文档开始：所有用例共用同一个 guest 持久 bucket。
  Future<void> resetCards(WidgetTester tester) =>
      _real(tester, () => _repo().clear());

  testWidgets('lists_enabled_and_disabled_cards', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await _seed(tester, [
      _keyword('card.1', '抽奖'),
      RuleCard(
        id: 'card.2',
        kind: RuleCardKind.author,
        value: '12345',
        action: RuleCardAction.hide,
        label: '惯犯',
      ),
    ]);

    // 停用一条：列表仍必须把它列出来，否则用户没有地方重新启用。
    await _real(tester, () => _repo().setEnabled('card.1', false));

    await _pumpPage(tester);

    expect(find.text('关键词 抽奖'), findsOneWidget);
    expect(find.text('作者 12345'), findsOneWidget);
    // 副标题是动作 + 可选备注；停用不写进副标题。
    expect(find.text('折叠'), findsOneWidget);
    expect(find.text('隐藏 · 惯犯'), findsOneWidget);
    expect(find.byType(Switch), findsNWidgets(2));
    expect(_rowSwitch(tester, 'card.1').value, isFalse);
    expect(_rowSwitch(tester, 'card.2').value, isTrue);
    expect(find.text(_emptyHint), findsNothing);
    expect(find.text(_footerHint), findsOneWidget);

    await _settleTimers(tester);
  });

  testWidgets('empty_state_explains_the_feature', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);

    await _pumpPage(tester);

    expect(find.text(_emptyHint), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    // 空文档下清空没有意义：按钮在，但不可点。
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contentGuardRulesClear')))
          .onPressed,
      isNull,
    );
    // 空态下「添加」仍然可用：这是唯一的写入路径。
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contentGuardRulesAdd')))
          .onPressed,
      isNotNull,
    );
    expect(find.text(_footerHint), findsOneWidget);

    await _settleTimers(tester);
  });

  testWidgets('adding_a_card_persists_it', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);

    await _pumpPage(tester);
    await tester.tap(find.byKey(const Key('contentGuardRulesAdd')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 内容为空时确定不可按。
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('contentGuardRulesSave')))
          .onPressed,
      isNull,
    );

    await tester.enterText(
      find.byKey(const Key('contentGuardRulesValueField')),
      '抽奖',
    );
    await tester.pump();

    // 填上内容之后才放开。
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('contentGuardRulesSave')))
          .onPressed,
      isNotNull,
    );

    await tester.tap(find.byKey(const Key('contentGuardRulesSave')));
    await _flushRealAsync(tester);

    final stored = _repo().read();
    expect(stored.status, RuleCardLoadStatus.ok);
    expect(stored.cards, hasLength(1));
    // 空表时新 id 从 card.1 开始。
    expect(stored.cards.single.id, 'card.1');
    expect(stored.cards.single.value, '抽奖');
    expect(stored.cards.single.kind, RuleCardKind.keyword);
    expect(stored.cards.single.enabled, isTrue);
    expect(find.text('关键词 抽奖'), findsOneWidget);
    expect(find.text(_emptyHint), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('toggling_switch_persists', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await _seed(tester, [
      _keyword('card.1', '抽奖'),
      _keyword('card.2', '刷屏'),
    ]);

    await _pumpPage(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('contentGuardRulesSwitch-card.1')),
    );
    await _flushRealAsync(tester);

    // 断言读的是仓库本身，不是界面：页面重建后的 Switch 也一并核对。
    final readBack = _repo().read().cards;
    expect(readBack.firstWhere((c) => c.id == 'card.1').enabled, isFalse);
    expect(readBack.firstWhere((c) => c.id == 'card.2').enabled, isTrue);
    expect(_rowSwitch(tester, 'card.1').value, isFalse);
    expect(_rowSwitch(tester, 'card.2').value, isTrue);

    await _settleTimers(tester);
  });

  testWidgets('deleting_one_keeps_the_others', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await _seed(tester, [
      _keyword('card.1', '抽奖'),
      _keyword('card.2', '刷屏'),
    ]);

    await _pumpPage(tester);
    await tester.tap(
      find.byKey(const ValueKey<String>('contentGuardRulesDelete-card.1')),
    );
    await _flushRealAsync(tester);

    final remaining = _repo().read().cards;
    expect(remaining, hasLength(1));
    expect(remaining.single.id, 'card.2');
    expect(remaining.single.value, '刷屏');
    expect(find.text('关键词 抽奖'), findsNothing);
    expect(find.text('关键词 刷屏'), findsOneWidget);

    await _settleTimers(tester);
  });

  testWidgets('clear_empties_the_list', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await _seed(tester, [
      _keyword('card.1', '抽奖'),
      _keyword('card.2', '刷屏'),
    ]);

    await _pumpPage(tester);
    await tester.tap(find.byKey(const Key('contentGuardRulesClear')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 清空是范围操作，必须先确认；对话框里的「确认」才真正清。
    expect(find.text('确认清空'), findsOneWidget);
    await tester.tap(find.byKey(const Key('contentGuardRulesClearConfirm')));
    await _flushRealAsync(tester);

    final readBack = _repo().read();
    expect(readBack.cards, isEmpty);
    // 清空删的是键本身，所以状态回到 absent 而不是留一个空文档。
    expect(readBack.status, RuleCardLoadStatus.absent);
    expect(find.text(_emptyHint), findsOneWidget);
    expect(find.byType(Switch), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('corrupt_document_shows_a_warning_not_an_empty_list', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await _corruptStorage(tester);
    expect(_repo().read().status, RuleCardLoadStatus.corrupt);

    await _pumpPage(tester);

    expect(find.text(_corruptHint), findsOneWidget);
    // 关键：不是空列表。空态文案会让用户以为卡片已经被删光。
    expect(find.text(_emptyHint), findsNothing);
    expect(find.byType(Switch), findsNothing);
    expect(find.byType(ListView), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('corrupt_document_offers_no_write_controls', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await _corruptStorage(tester);

    await _pumpPage(tester);

    // upsert / setEnabled / remove 对 corrupt 一律拒绝，所以这三类入口都不给。
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contentGuardRulesAdd')))
          .onPressed,
      isNull,
    );
    expect(find.byKey(const Key('contentGuardRulesClear')), findsNothing);
    expect(find.byKey(const Key('contentGuardRulesDelete-card.1')), findsNothing);
    // clear() 是唯一的例外，它删的是键本身。
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const Key('contentGuardRulesCorruptClear')),
          )
          .onPressed,
      isNotNull,
    );

    await tester.tap(find.byKey(const Key('contentGuardRulesCorruptClear')));
    await _flushRealAsync(tester);

    final recovered = _repo().read();
    expect(recovered.cards, isEmpty);
    expect(recovered.status, RuleCardLoadStatus.absent);
    // 恢复之后回到正常空态，添加入口重新可用。
    expect(find.text(_corruptHint), findsNothing);
    expect(find.text(_emptyHint), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contentGuardRulesAdd')))
          .onPressed,
      isNotNull,
    );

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
      expect(find.byKey(const Key('contentGuardRulesAdd')), findsNothing);
      expect(find.byKey(const Key('contentGuardRulesClear')), findsNothing);
      expect(find.text(_emptyHint), findsNothing);
    } finally {
      GStorage.contentGuard = savedBox;
      await _settleTimers(tester);
    }
  });

  // 纯逻辑：不需要页面，也不需要 box。
  test('next_card_id_skips_gaps_and_foreign_ids', () {
    expect(nextCardId(const <RuleCard>[]), 'card.1');
    expect(
      nextCardId([_keyword('card.1', 'a'), _keyword('card.3', 'b')]),
      'card.4',
    );
    // 异形 id 一律忽略：最大值仍然来自 card.<数字> 这一族。
    expect(
      nextCardId([
        _keyword('card.1', 'a'),
        _keyword('card.x', 'b'),
        _keyword('mine', 'c'),
        _keyword('my.card.9', 'd'),
      ]),
      'card.2',
    );
    // card.0 不是这张表单写出来的（新 id 从 1 起），让它参与计算只会把序号退回 1。
  });
}
