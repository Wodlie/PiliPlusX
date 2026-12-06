import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/pages/setting/pages/content_guard_rules.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft_transport.dart';
import 'package:PiliPlus/services/content_guard/storage/ai_credentials.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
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
///
/// 挂上 FlutterSmartDialog 的 builder：未配置 AI 时页面用 toast 说明该去哪儿填，
/// 没有这个 builder 那条提示就只会是一段没人接的调用。
Widget _host(Widget child) =>
    MaterialApp(builder: FlutterSmartDialog.init(), home: child);

/// 默认 800x600 里几行列表 + AppBar + 底部说明放得下，但显式钉住更稳：
/// 逻辑尺寸 = physicalSize / dpr，只改前者会有宿主机差异。
void _useTallSurface(WidgetTester tester) {
  tester.view
    ..physicalSize = const Size(1200, 2400)
    ..devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// 给真实事件循环一次时间片，再把这个用例 fake-async 里的微任务推完。
///
/// 点击回调发起的 Hive 写分两段：先在内存 keystore 里同步生效，再 await 真实
/// 文件 I/O。第二段的续体排在本用例的 fake-async zone 里，只有 `pump()` 能推进；
/// 真实 I/O 本身只在 `runAsync()` 开着的时间片里跑。所以两者必须交替。
///
/// 顺序不能反。进了真实 zone 就没有 pump 了，而 hive_ce 的
/// `ReadWriteSync.syncWrite` 会先 await 上一笔写的 completer：box 的写队列里
/// 只要还压着一笔「fake zone 发起、续体没跑完」的写，真实 zone 里发出的下一笔就
/// 永远等不到它——整个用例挂死到 dart_test 的 10 分钟上限，随后同一文件里每个用例
/// 都撞上 `Reentrant call to runAsync() denied`。
/// 把 Hive 的写队列推完。
///
/// 这个文件用真实 Hive（规则卡片仓库没有注入口），而 `hive_ce` 的写是串行的：
/// `syncWrite` 先 await 上一笔写的 completer。点击回调发起的写落在本用例的
/// fake-async zone，续体只有 `pump()` 能推进；真实文件 I/O 只在 `runAsync`
/// 的时间片里跑。两者必须交替，且轮数要够——不足会留下一笔没跑完的写，下一笔
/// 永远等不到它。
Future<void> _settleWrites(WidgetTester tester) async {
  // 探针写在真实 zone 里连续发几笔：它们与之前遗留的写共用同一条
  // `syncWrite` 队列，所以这一批返回就意味着队列排空了。
  //
  // 带上超时很重要：如果有一笔写真的卡在 fake zone，这里的 await 会永远等下去，
  // 表现就是整个用例 10 分钟超时、而同文件后续用例全部撞 `Reentrant`。
  // 超时让它变成一条指名道姓的失败。
  try {
    await tester
        .runAsync(() async {
          for (var i = 0; i < 8; i++) {
            await GStorage.setting.put('test.settleProbe', i);
          }
          await GStorage.setting.delete('test.settleProbe');
        })
        .timeout(const Duration(seconds: 20));
  } on TimeoutException {
    fail('settle 超时：Hive 写队列没能在 20s 内排空');
  }
  await tester.pump();
}

/// 在真实事件循环里跑一次真实 I/O：widget 测试体处于 fake-async，
/// 直接 await 一次 Hive 读写会把用例挂住。
///
/// 进真实 zone 之前先把上一笔遗留的写推完，理由见 [_settleWrites]。
Future<void> _real(WidgetTester tester, Future<void> Function() body) async {
  await _settleWrites(tester);
  await tester.runAsync(body);
}

/// 让写盘跑完再把结果 pump 回界面。
Future<void> _flushShort(WidgetTester tester) async {
  // 顺序要紧：`tap` 只是在 fake zone 里排下了对话框的 pop 与随后的异步写，
  // 先 pump 一帧让它们真正开始，再让真实 I/O 跑完（`_settleWrites`），最后
  // 再 pump 把 `_reload()` 的 setState 应用到界面上。
  //
  // 先 `_settleWrites` 再 pump 是错的：那一刻回调还没运行，队列本来就是空的，
  // 等到的只是空转；而写真正发生后却没人推 fake zone，界面于是停在旧数据上。
  await tester.pump();
  // 页面在对话框 pop 之后要等退出过渡走完（300ms）才销毁控制器，所以这段真实
  // 时间必须推过去，否则退场中的 TextField 会读一个已销毁的控制器。
  await tester.pump(const Duration(milliseconds: 350));
  await _settleWrites(tester);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

/// 走完可能残留的计时器与动画，避免拆树时因为残留 timer 失败。
///
/// 末尾的 5 秒既走完对话框的退场动画，也越过提示自己的 2 秒显示时长：提示的
/// 计时器在点击回调里创建，因此跑在假时钟上，推这一段就会到点。
Future<void> _flushRealAsync(WidgetTester tester) async {
  await _flushShort(tester);
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _settleTimers(WidgetTester tester) async {
  // 拆树前把写队列推干净：留下半笔写会毒化这个 box，后面的用例全都挂死。
  await _settleWrites(tester);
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

/// 一条请求都出不了这个进程。
///
/// dio 的适配器是唯一的出网口（本工程 http/init.dart 的 Dio 就装在这里），所以
/// 换掉它即可截住全部请求，不依赖 HttpOverrides。finger/spi 照实应答一份
/// 服务端 buvid，其余路径回一个不触发重试的业务错误码——重试会留真实定时器。
final class _OfflineAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    final bool fingerprint = options.path.contains('/x/frontend/finger/spi');
    return Future<ResponseBody>.value(
      ResponseBody.fromString(
        fingerprint
            ? '{"code":0,"data":{"b_3":"offline-buvid3","b_4":"offline-buvid4"}}'
            : '{"code":-1,"message":"offline test stub"}',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      ),
    );
  }

  @override
  void close({bool force = false}) {}
}

/// 生成候选用的桩传输：测试里不联网，也不读设置里的端点与密钥。
///
/// 只替换这一条通道：页面其余部分（仓库、box、账号 scope）仍然是真实对象，
/// 因为「候选有没有真的写进那个 box」正是要验的东西。
final class _StubDraftTransport implements RuleDraftTransport {
  _StubDraftTransport({required this.raw, this.error});

  /// 原样交给解码器的应答文本（页面自己调 `RuleDraftResult.decode`）。
  final String raw;

  /// 非空时直接抛出去，模拟传输失败。
  final RuleDraftException? error;

  /// 调用次数：用来证明出错之后仍然能再发一次。
  int calls = 0;

  @override
  Future<String> draftRules(String prompt) async {
    calls++;
    final failure = error;
    if (failure != null) throw failure;
    return raw;
  }
}

/// 两条候选 + 一条无法识别的应答：摘要里两个数字都要出现。
const String _twoCandidateAnswer =
    '[{"kind":"keyword","value":"剧透","action":"collapse",'
    '"rationale":"剧透影响观看体验"},'
    '{"kind":"keyword","value":"引战","action":"hide"},'
    '{"kind":"nonsense","value":"x","action":"collapse"}]';

Future<void> _pumpDraftPage(
  WidgetTester tester,
  RuleDraftTransport transport,
) => tester.pumpWidget(
  _host(ContentGuardRulesPage(draftTransport: transport)),
);

RuleCard _keyword(String id, String value) => RuleCard(
  id: id,
  kind: RuleCardKind.keyword,
  value: value,
  action: RuleCardAction.collapse,
);

Switch _rowSwitch(WidgetTester tester, String id) => tester.widget<Switch>(
  find.byKey(ValueKey<String>('contentGuardRulesSwitch-$id')),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late HttpClientAdapter originalAdapter;
  late _OfflineAdapter offlineAdapter;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_guard_rules_page_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
    // 必须早于下面第一次读 `Accounts.main`：游客身份第一次解析时，
    // `AnonymousAccount` 的构造函数就发 /x/frontend/finger/spi
    // （lib/utils/accounts/account.dart）。换上内存 adapter 之后那条请求由本文件
    // 就地应答，一个字节也出不了这个进程。
    // `Request.dio` is a `late` field assigned by the singleton's constructor,
    // so touching it before the first `Request()` throws LateInitializationError
    // rather than creating it. Build the singleton first, then swap its adapter.
    Request();
    originalAdapter = Request.dio.httpClientAdapter;
    offlineAdapter = _OfflineAdapter();
    Request.dio.httpClientAdapter = offlineAdapter;
    // 先把整条入口路径热一遍：页面在 initState 里就会读 `Accounts.main` 的 scope，
    // 而首次解析游客身份会顺带生成 buvid 并写 localCache。放在 setUpAll 的
    // 真实事件循环里跑完，别让那次写盘落进某个用例的 fake-async。
    expect(contentGuardRuleCardRepository(Accounts.main), isNotNull);
  });

  tearDownAll(() async {
    Request.dio.httpClientAdapter = originalAdapter;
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

  testWidgets('corrupt_document_shows_a_warning_not_an_empty_list', (
    tester,
  ) async {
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
    expect(
      find.byKey(const Key('contentGuardRulesDelete-card.1')),
      findsNothing,
    );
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

  /// 干净的门禁状态：三项设置键与密钥都清空，等于「用户从没配过 AI」。
  Future<void> resetAi(WidgetTester tester) => _real(tester, () async {
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiEnabled);
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiEndpoint);
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiModel);
    final box = GStorage.contentGuard;
    if (box != null) {
      await AiCredentials.clear(HiveKeyValueStore(box));
    }
  });

  test('draft_transport_is_null_without_ai_settings', () async {
    // 纯门禁：不需要页面。与 `_buildAiTransport()` 的五项一一对应地验一遍，
    // 每一项单独缺失都必须给出 null —— 门禁少读一项，页面就会拿半套配置发请求。
    final box = GStorage.contentGuard;
    final store = box == null ? null : HiveKeyValueStore(box);

    Future<void> setAll() async {
      await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, true);
      await GStorage.setting.put(
        SettingBoxKey.contentGuardAiEndpoint,
        'https://example.invalid/v1/chat/completions',
      );
      await GStorage.setting.put(
        SettingBoxKey.contentGuardAiModel,
        'stub-model',
      );
      if (store != null) await AiCredentials.write(store, 'stub-key');
    }

    Future<void> clearAll() async {
      await GStorage.setting.delete(SettingBoxKey.contentGuardAiEnabled);
      await GStorage.setting.delete(SettingBoxKey.contentGuardAiEndpoint);
      await GStorage.setting.delete(SettingBoxKey.contentGuardAiModel);
      if (store != null) await AiCredentials.clear(store);
    }

    try {
      // 起点：用户从没配过，五项全空。
      await clearAll();
      expect(Pref.contentGuardAiEnabled, isFalse);
      expect(contentGuardRuleDraftTransport(), isNull);

      // 齐备时才有传输。
      await setAll();
      expect(contentGuardRuleDraftTransport(), isNotNull);

      // 开关关掉。
      await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, false);
      expect(contentGuardRuleDraftTransport(), isNull);
      await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, true);

      // 端点空。
      await GStorage.setting.put(SettingBoxKey.contentGuardAiEndpoint, '');
      expect(contentGuardRuleDraftTransport(), isNull);
      await GStorage.setting.put(
        SettingBoxKey.contentGuardAiEndpoint,
        'https://example.invalid/v1/chat/completions',
      );

      // 模型空。
      await GStorage.setting.put(SettingBoxKey.contentGuardAiModel, '');
      expect(contentGuardRuleDraftTransport(), isNull);
      await GStorage.setting.put(
        SettingBoxKey.contentGuardAiModel,
        'stub-model',
      );

      // 密钥空。
      if (store != null) {
        await AiCredentials.write(store, '   ');
        expect(contentGuardRuleDraftTransport(), isNull);
      }
    } finally {
      await clearAll();
    }
  });

  testWidgets('draft_button_prompts_configuration_when_unconfigured', (
    tester,
  ) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await resetAi(tester);

    // 不注入传输：页面走真实门禁，此刻五项里没有一项齐备。
    await tester.pumpWidget(_host(const ContentGuardRulesPage()));
    await tester.pump();

    await tester.tap(find.byKey(const Key('contentGuardRulesDraft')));
    await tester.pump();
    // 提示的入场动画走完（默认 200ms）。
    await tester.pump(const Duration(milliseconds: 300));

    // 关键：没有打开输入框，而是直接指路。
    expect(find.byKey(const Key('contentGuardRulesDraftInput')), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.text('请先在「AI 判定服务配置」里填写端点、模型与 Key'),
      findsOneWidget,
    );

    // 提示按时消失：把它自己的显示计时器与退场动画走完，残留 timer 也会让
    // 用例在拆树时失败，这一条同时把两件事一起验了。
    await _flushRealAsync(tester);
    expect(
      find.text('请先在「AI 判定服务配置」里填写端点、模型与 Key'),
      findsNothing,
    );
    await _settleTimers(tester);
  });

  /// 注入桩传输并渲染页面，返回它供调用方断言调用次数。
  Future<_StubDraftTransport> runDraft(
    WidgetTester tester, {
    required String raw,
    RuleDraftException? error,
  }) async {
    final transport = _StubDraftTransport(raw: raw, error: error);
    await _pumpDraftPage(tester, transport);
    await tester.pump();
    return transport;
  }

  Future<void> generate(WidgetTester tester, String preference) async {
    await tester.tap(find.byKey(const Key('contentGuardRulesDraft')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(
      find.byKey(const Key('contentGuardRulesDraftInput')),
      preference,
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('contentGuardRulesDraftGenerate')));
    await _flushShort(tester);
  }

  testWidgets('draft_shows_candidates_and_accepts_selected', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await resetAi(tester);

    await runDraft(tester, raw: _twoCandidateAnswer);
    await generate(tester, '不想看剧透和引战的评论');

    // 摘要里两个数字都在：2 条识别出来，1 条识别不了。
    expect(
      find.textContaining('识别出 2 条候选'),
      findsOneWidget,
    );
    expect(find.textContaining('无法识别'), findsOneWidget);
    expect(
      find.byKey(const ValueKey<String>('contentGuardRulesCandidate-0')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('contentGuardRulesCandidate-1')),
      findsOneWidget,
    );

    // 默认全选，所以按钮上写的是 2 条。
    expect(find.text('采纳选中的 2 条'), findsOneWidget);

    // 取消第一条之后只剩一条，id 也互不相同。
    await tester.tap(
      find.byKey(const ValueKey<String>('contentGuardRulesCandidate-0')),
    );
    await tester.pump();
    expect(find.text('采纳选中的 1 条'), findsOneWidget);

    await tester.tap(find.byKey(const Key('contentGuardRulesAccept')));
    await _flushRealAsync(tester);

    final stored = _repo().read();
    expect(stored.cards, hasLength(1));
    expect(stored.cards.single.value, '引战');
    expect(stored.cards.single.enabled, isTrue);
    expect(find.text('关键词 引战'), findsOneWidget);

    await _settleTimers(tester);
  });

  testWidgets('accepted_cards_get_distinct_ids', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await resetAi(tester);

    await runDraft(tester, raw: _twoCandidateAnswer);
    await generate(tester, '不想看剧透和引战的评论');

    await tester.tap(find.byKey(const Key('contentGuardRulesAccept')));
    await _flushRealAsync(tester);

    final stored = _repo().read().cards;
    expect(stored, hasLength(2));
    // 同一批里两张卡片必须拿到不同的 id：upsert 按 id 覆盖，同 id 会互相顶掉。
    expect(stored.map((card) => card.id).toSet(), hasLength(2));
    for (final card in stored) {
      expect(card.id, matches(RegExp(r'^card\.\d+$')));
      expect(card.enabled, isTrue);
    }
    // label 取 rationale（第二条没有 rationale，不作备注）。
    expect(
      stored.firstWhere((card) => card.value == '剧透').label,
      '剧透影响观看体验',
    );
    expect(stored.firstWhere((card) => card.value == '引战').label, isNull);

    await _settleTimers(tester);
  });

  testWidgets('empty_candidates_offer_no_accept', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await resetAi(tester);

    await runDraft(tester, raw: '[]');
    await generate(tester, '不想看没意思的评论');

    expect(find.text('没能从这句话里归纳出规则'), findsOneWidget);
    // 没有候选就没有可采纳的东西：采纳按钮整个不出现。
    expect(find.byKey(const Key('contentGuardRulesAccept')), findsNothing);
    expect(find.text('关闭'), findsOneWidget);

    await tester.tap(find.text('关闭'));
    await _flushShort(tester);
    expect(_repo().read().cards, isEmpty);

    await _settleTimers(tester);
  });

  testWidgets('missing_key_error_offers_no_retry', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await resetAi(tester);

    // missing_api_key 是不可重试的：同一个空密钥必然同样失败。
    await runDraft(
      tester,
      raw: '[]',
      error: const RuleDraftException(
        RuleDraftException.missingApiKey,
        retryable: false,
      ),
    );
    await generate(tester, '不想看剧透');

    expect(find.textContaining('未配置 API Key'), findsOneWidget);
    expect(
      find.byKey(const Key('contentGuardRulesDraftError')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('contentGuardRulesDraftRetry')), findsNothing);
    // 输入框还在，用户可以改一句话再来一次。
    expect(
      find.byKey(const Key('contentGuardRulesDraftInput')),
      findsOneWidget,
    );

    await _settleTimers(tester);
  });

  testWidgets('timeout_error_offers_retry', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await resetAi(tester);

    // timeout 默认 retryable：同一个请求换个时机可能就过去了。
    final transport = await runDraft(
      tester,
      raw: '[]',
      error: const RuleDraftException(RuleDraftException.timeout),
    );
    await generate(tester, '不想看剧透');

    expect(find.text('请求超时'), findsOneWidget);
    final retry = find.byKey(const Key('contentGuardRulesDraftRetry'));
    expect(retry, findsOneWidget);

    // 重试真的是再发一次，而不是复用上次的结果。
    await tester.tap(retry);
    await _flushShort(tester);
    expect(transport.calls, 2);
    expect(find.text('请求超时'), findsOneWidget);

    await _settleTimers(tester);
  });

  testWidgets('draft_button_disabled_when_corrupt', (tester) async {
    _useTallSurface(tester);
    await resetCards(tester);
    await resetAi(tester);
    await _corruptStorage(tester);

    await _pumpPage(tester);

    // 采纳走的也是 upsert，corrupt 下仓库会拒：入口不给按，与「添加」同一道门禁。
    expect(
      tester
          .widget<IconButton>(find.byKey(const Key('contentGuardRulesDraft')))
          .onPressed,
      isNull,
    );

    await _settleTimers(tester);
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
