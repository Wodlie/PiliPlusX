import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/pages/setting/pages/content_guard_profile.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft_transport.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/account_health.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:dio/dio.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 立场画像页：列表、启停、删单条、清空、改文本、手动添加、从反馈提炼，以及
/// box 打不开时的降级。
///
/// 存储走内存实现，经页面自己的注入口传进去（`ContentGuardProfilePage.store`）。
/// 页面从真实 box 读写的版本会让每个「点一下 → 页面异步写盘 → 断言」的用例都要
/// 在 fake-async zone 与真实事件循环之间来回切换；hive_ce 的写是串行的，切换顺
/// 序一旦错位就静默死等，表现为 10 分钟超时。注入 store 之后这条路径根本不存在。
///
/// 账号 scope 仍是真实解析（`Accounts.main`），所以作用域语义没有被替换掉 ——
/// 这也正是注入口只替换「数据存在哪」这一层的意思。

/// 一个进程内的 [KeyValueStore]：行为与 box 一致，只是不落盘。
final class _MemStore implements KeyValueStore {
  final Map<String, Object?> values = <String, Object?>{};

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }

  @override
  Iterable<String> keys() => values.keys.toList();

  @override
  bool containsKey(String key) => values.containsKey(key);
}

/// 本文件共享的存储。每个用例前清空，等价于原来的「临时 box 每次重建」。
final _MemStore _store = _MemStore();

/// 被测页面用的同一个入口，喂的是上面那个内存 store。
ProfileRepository _repo() {
  final repository = contentGuardProfileRepository(
    Accounts.main,
    injectedStore: _store,
  );
  expect(repository, isNotNull, reason: '账号有 scope，仓库不该为空');
  return repository!;
}

FeedbackRecorder _recorder() {
  final recorder = contentGuardFeedbackRecorder(
    Accounts.main,
    injectedStore: _store,
  );
  expect(recorder, isNotNull, reason: '账号有 scope，账本不该为空');
  return recorder!;
}

const String _emptyHint = '还没有积累任何立场。你点踩、举报或屏蔽的评论会慢慢沉淀成一句话。';
const String _unavailableHint = '独立存储不可用，暂时无法显示立场画像';
const String _footerHint = '保存后，下一次评论判定会带上这些立场。';
const String _noFeedbackHint = '还没有可提炼的反馈';
const String _unconfiguredHint = '请先在「AI 判定服务配置」里填写端点、模型与 Key';

/// 一个普通的 MaterialApp：页面本身不依赖 GetX（确认框用的是 Navigator.pop），
/// 所以宿主也不需要 GetMaterialApp。
///
/// 挂上 FlutterSmartDialog 的 builder：账本为空/未配置 AI 时页面用 toast 说明，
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

/// 把点击回调排下的微任务推完。
///
/// store 是内存实现，写不经过任何真实 I/O，所以这里只需要 `pump`：不再有
/// 「在 fake-async zone 与真实事件循环之间来回切换」这一步，也就没有
/// hive_ce `syncWrite` 先 await 上一笔写、而上一笔的续体被冻结在 fake zone 里
/// 的那种死等。此前这处用 `runAsync`，正是 10 分钟挂死的来源。
Future<void> _flushShort(WidgetTester tester) async {
  // 页面在 `showDialog` 返回后要等退出过渡走完才销毁对话框用过的
  // `TextEditingController`，所以这里必须把那段真实时间（300ms）推过去；
  // 少推一次，对话框退场到一半重建时就会读一个已销毁的控制器。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 350));
}

/// 提示还有 2 秒的显示计时器，所以在断言提示之后单独收尾，别在这里走完它。
Future<void> _flushRealAsync(WidgetTester tester) async {
  await _flushShort(tester);
  // 走完提示的显示计时器与退场动画，残留 timer 会让用例在拆树时失败。
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> _settleTimers(WidgetTester tester) async {
  // 先让最后那帧的重建落地，再拆树：直接换成一个 SizedBox 会让还在构建中的
  // 子树带着已 dispose 的控制器被拆除（`_FocusInheritedScope` 那类断言）。
  await tester.pump();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 5));
  await tester.pump();
}

/// 直接写仓库，跟 2B 的产物同一条路径（页面之后再从 store 读回来）。
///
/// 内存 store 的读写都是同步兑现的，所以不需要 `runAsync`；保留这个签名是为了
/// 让调用点读起来仍有「先准备好数据，再挂页面」的顺序。
Future<void> _seed(
  WidgetTester tester,
  List<(String, ProfilePolarity, FeedbackKind)> entries,
) async {
  final repository = _repo();
  for (final entry in entries) {
    await repository.add(
      text: entry.$1,
      polarity: entry.$2,
      sourceKind: entry.$3,
    );
  }
}

/// 跑一段仓库操作。
///
/// 内存 store 不需要真实事件循环，所以这里只 await；保留这个名字是因为调用点
/// 表达的是「先改存储，再断言界面」这一顺序，而不是「需要 runAsync」。
Future<void> _real(WidgetTester tester, Future<void> Function() body) => body();

/// 直接写账本，页面之后再从 box 读到同一批事件。
Future<void> _seedEvents(
  WidgetTester tester,
  List<FeedbackEvent> events,
) => _real(tester, () async {
  final recorder = _recorder();
  for (final event in events) {
    await recorder.record(event);
  }
});

/// 一条把常见字段都填上的反馈事件。
FeedbackEvent _event(
  String id,
  FeedbackKind kind, {
  String? text,
  int at = 0,
}) => FeedbackEvent(
  accountScopeId: _recorder().accountScopeId,
  target: FeedbackTarget.comment,
  targetId: id,
  kind: kind,
  occurredAtMs: at,
  targetText: text,
);

/// 提炼用的桩传输：测试里不联网，也不读设置里的端点与密钥。
///
/// 只替换这一条通道：页面其余部分（仓库、box、账号 scope）仍然是真实对象，
/// 因为「采纳有没有真的写进那个 box」正是要验的东西。
final class _StubDraftTransport implements RuleDraftTransport {
  _StubDraftTransport({required this.raw, this.error});

  final String raw;
  final RuleDraftException? error;

  /// 调用次数：用来证明提示只发一次、重试是真的再发一次。
  int calls = 0;

  /// 收到的最后一整份提示，用来断言它不含可定位到人的内容。
  String? lastPrompt;

  @override
  Future<String> draftRules(String prompt) async {
    calls++;
    lastPrompt = prompt;
    final failure = error;
    if (failure != null) {
      throw failure;
    }
    return raw;
  }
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

/// 两条候选：一条 against、一条 inFavor，各自的证据来源不同。
const String _twoCandidateAnswer =
    '[{"text":"不想看剧透","polarity":"against","evidence":[0]},'
    '{"text":"喜欢科普","polarity":"inFavor","evidence":[2]}]';

Future<void> _pumpPage(
  WidgetTester tester, {
  RuleDraftTransport? transport,
  bool injectStore = true,
}) => tester.pumpWidget(
  _host(
    ContentGuardProfilePage(
      draftTransport: transport,
      // 降级用例要证明「没有存储」时的样子，所以它必须走真实的 null box
      // 而不是被注入的内存 store。
      store: injectStore ? _store : null,
    ),
  ),
);

Switch _rowSwitch(WidgetTester tester, String id) => tester.widget<Switch>(
  find.byKey(ValueKey<String>('contentGuardProfileSwitch-$id')),
);

/// 切到一个与主账号不同 scope 的回复账号。
///
/// 用真实的 [Accounts] 注册表（页面自己也是从那里取 `Accounts.reply`）：
/// 换成假对象就等于把「作用域一致 / 不一致」这个判断一起替换掉了。
void _useDistinctReplyAccount() {
  final main = Accounts.main;
  final mainScope = AccountHealthIdentity.capture(main);
  // 主账号同一个 mid 会给出同一个 durableId，所以这里必须换一个 mid。
  final otherMid = mainScope.mid + 9001;
  final other = LoginAccount(
    BiliCookieJar.fromJson({
      'DedeUserID': '$otherMid',
      'bili_jct': 'csrf_$otherMid',
      'SESSDATA': 'sess_$otherMid',
    }),
    'ACCESS_KEY_$otherMid',
    'REFRESH_$otherMid',
  )..activated = true;
  Accounts.accountMode[AccountType.reply.index] = other;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late HttpClientAdapter originalAdapter;
  late _OfflineAdapter offlineAdapter;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_guard_profile_page_');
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
    expect(contentGuardProfileRepository(Accounts.main), isNotNull);
  });

  tearDownAll(() async {
    Request.dio.httpClientAdapter = originalAdapter;
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  /// 每个用例都从空画像、空账本开始：所有用例共用同一个内存 store。
  Future<void> resetAll(WidgetTester tester) async {
    _store.values.clear();
    await _repo().clear();
    await _recorder().clear();
  }

  /// 干净的门禁状态：三项设置键与密钥都清空，等于「用户从没配过 AI」。
  Future<void> resetAi(WidgetTester tester) => _real(tester, () async {
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiEnabled);
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiEndpoint);
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiModel);
  });

  /// 仓库层是「同文本第二次 hits+1 而非新增」，与解码层的静默丢弃是两件事：
  /// 前者是 add 的语义，后者是「重跑不该给同一批证据加权」。
  test('re_adding_the_same_text_is_hits_plus_one_not_a_new_row', () async {
    await _repo().clear();
    await _repo().add(
      text: '不想看剧透',
      polarity: ProfilePolarity.against,
      sourceKind: FeedbackKind.like,
    );
    await _repo().add(
      text: '不想看剧透',
      polarity: ProfilePolarity.against,
      sourceKind: FeedbackKind.like,
    );

    final atoms = _repo().atoms(enabledOnly: false);
    expect(atoms, hasLength(1));
    expect(atoms.single.hits, 2);
  });

  group('list', () {
    testWidgets('lists_enabled_and_disabled_atoms', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await _seed(tester, [
        ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
        ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
      ]);

      // 停用一条：列表仍必须把它列出来，否则用户没有地方重新启用。
      final target = _repo().atoms(enabledOnly: false).last;
      await _real(tester, () => _repo().setEnabled(target.id, false));

      await _pumpPage(tester);
      await tester.pump();

      expect(find.text('抽奖评论'), findsOneWidget);
      expect(find.text('钓鱼标题'), findsOneWidget);
      expect(find.byType(Switch), findsNWidgets(2));
      expect(_rowSwitch(tester, target.id).value, isFalse);
      // The hit suffix（` ×N 次`，页面 :653）只在 hits > 1 时出现。不能用
      // `textContaining('次')`：页脚本身就是「保存后，下一次评论判定会带上这些
      // 立场。」，含「次」，所以那条断言与下面一条（页脚必须存在）互相矛盾，
      // 永远不可能同时成立。匹配乘号加数字，指的就是那个后缀。
      expect(find.textContaining(RegExp(r'×\s*\d+\s*次')), findsNothing);
      expect(find.text(_footerHint), findsOneWidget);

      await _settleTimers(tester);
    });

    testWidgets('empty_profile_shows_the_explanation', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);

      await _pumpPage(tester);
      await tester.pump();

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
      // 空画像下两条写入口都仍然可用：它们就是唯一的写入路径。
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('contentGuardProfileAdd')))
            .onPressed,
        isNotNull,
      );
      expect(
        tester
            .widget<IconButton>(
              find.byKey(const Key('contentGuardProfileDistill')),
            )
            .onPressed,
        isNotNull,
      );
      expect(find.text(_footerHint), findsOneWidget);

      await _settleTimers(tester);
    });

    testWidgets('toggling_switch_persists', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await _seed(tester, [
        ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
      ]);

      final atom = _repo().atoms(enabledOnly: false).single;
      expect(atom.enabled, isTrue);

      await _pumpPage(tester);
      await tester.pump();
      await tester.tap(
        find.byKey(ValueKey<String>('contentGuardProfileSwitch-${atom.id}')),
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
      await resetAll(tester);
      await _seed(tester, [
        ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
        ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
      ]);

      final doomed = _repo().atoms(enabledOnly: false).first;
      final survivor = _repo().atoms(enabledOnly: false).last;
      expect(doomed.text, isNot(survivor.text));

      await _pumpPage(tester);
      await tester.pump();
      await tester.tap(
        find.byKey(
          ValueKey<String>('contentGuardProfileDelete-${doomed.id}'),
        ),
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
      await resetAll(tester);
      await _seed(tester, [
        ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
        ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
      ]);

      await _pumpPage(tester);
      await tester.pump();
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

    testWidgets('edit_collision_shows_a_message_and_changes_nothing', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await _seed(tester, [
        ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
        ('钓鱼标题', ProfilePolarity.against, FeedbackKind.report),
      ]);

      final edited = _repo().atoms(enabledOnly: false).first;
      final other = _repo().atoms(enabledOnly: false).last;
      expect(other.text, isNot(edited.text));

      await _pumpPage(tester);
      await tester.pump();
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
      expect(after.map((atom) => atom.text).toSet(), <String>{
        '抽奖评论',
        '钓鱼标题',
      });

      await _settleTimers(tester);
    });

    testWidgets('editing_successfully_rewrites_the_sentence', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await _seed(tester, [
        ('抽奖评论', ProfilePolarity.against, FeedbackKind.dislike),
      ]);

      final atom = _repo().atoms(enabledOnly: false).single;
      await _pumpPage(tester);
      await tester.pump();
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
        await _pumpPage(tester, injectStore: false);
        await tester.pump();

        expect(find.text(_unavailableHint), findsOneWidget);
        // 不是提示后照常提供入口：这里根本没有可读写的入口。
        expect(find.byType(Switch), findsNothing);
        expect(find.byKey(const Key('contentGuardProfileClear')), findsNothing);
        expect(
          find.byKey(const Key('contentGuardProfileAdd')),
          findsNothing,
        );
        expect(
          find.byKey(const Key('contentGuardProfileDistill')),
          findsNothing,
        );
        expect(find.text(_emptyHint), findsNothing);
        expect(find.text(_footerHint), findsNothing);
      } finally {
        GStorage.contentGuard = savedBox;
        await _settleTimers(tester);
      }
    });
  });

  group('add_manually', () {
    testWidgets('adds_an_atom_with_the_chosen_polarity', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);

      await _pumpPage(tester);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileAdd')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 空输入不能确定。
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const Key('contentGuardProfileAddConfirm')),
            )
            .onPressed,
        isNull,
      );

      await tester.enterText(
        find.byKey(const Key('contentGuardProfileAddInput')),
        '不想看剧透',
      );
      await tester.pump();
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const Key('contentGuardProfileAddConfirm')),
            )
            .onPressed,
        isNotNull,
      );

      await tester.tap(find.byKey(const Key('contentGuardProfileAddConfirm')));
      await _flushRealAsync(tester);

      final atoms = _repo().atoms(enabledOnly: false);
      expect(atoms, hasLength(1));
      expect(atoms.single.text, '不想看剧透');
      expect(atoms.single.polarity, ProfilePolarity.against);
      // 手动条目没有证据支撑，来源仍记为最弱的 kind；「手动」是独立标记，
      // 不靠 kind 表达，所以负向立场不会被显示成「点赞」。
      expect(atoms.single.sourceKind, FeedbackKind.like);
      expect(atoms.single.isManual, isTrue);
      expect(atoms.single.hits, 1);
      expect(find.text('不想看剧透'), findsOneWidget);
      expect(find.text('不想要这类 · 手动添加'), findsOneWidget);
      expect(find.text(_emptyHint), findsNothing);

      await _settleTimers(tester);
    });

    testWidgets('the_inFavor_option_is_honoured', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);

      await _pumpPage(tester);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileAdd')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.enterText(
        find.byKey(const Key('contentGuardProfileAddInput')),
        '喜欢科普区',
      );
      await tester.tap(
        find.byKey(
          const ValueKey<String>('contentGuardProfileAddPolarity-inFavor'),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('contentGuardProfileAddConfirm')));
      await _flushRealAsync(tester);

      final atom = _repo().atoms(enabledOnly: false).single;
      expect(atom.polarity, ProfilePolarity.inFavor);
      expect(atom.text, '喜欢科普区');
      expect(atom.sourceKind, FeedbackKind.like);
      expect(atom.isManual, isTrue);
      expect(find.text('喜欢这类 · 手动添加'), findsOneWidget);

      await _settleTimers(tester);
    });

    testWidgets('a_blank_input_never_reaches_the_repository', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);

      await _pumpPage(tester);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileAdd')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.enterText(
        find.byKey(const Key('contentGuardProfileAddInput')),
        '   ',
      );
      await tester.pump();
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const Key('contentGuardProfileAddConfirm')),
            )
            .onPressed,
        isNull,
      );

      await tester.tap(find.text('取消'));
      await _flushShort(tester);
      expect(_repo().atoms(enabledOnly: false), isEmpty);

      await _settleTimers(tester);
    });

    testWidgets('a_repeat_of_the_same_text_is_hits_plus_one_not_a_new_row', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      await _seed(tester, [
        ('不想看剧透', ProfilePolarity.against, FeedbackKind.like),
      ]);

      await _pumpPage(tester);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileAdd')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(
        find.byKey(const Key('contentGuardProfileAddInput')),
        '不想看剧透',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('contentGuardProfileAddConfirm')));
      await _flushRealAsync(tester);

      final atoms = _repo().atoms(enabledOnly: false);
      // 同文同向不是错误：仓库按文本去重，第二次只加 hits。
      expect(atoms, hasLength(1));
      expect(atoms.single.hits, 2);
      expect(atoms.single.polarity, ProfilePolarity.against);

      await _settleTimers(tester);
    });
  });

  group('distill', () {
    testWidgets('prompts_configuration_when_the_transport_is_null', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了'),
      ]);

      // 不注入传输：页面走真实门禁，此刻三项设置全空。
      await _pumpPage(tester);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 关键：没有打开对话框，而是直接指路。
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        find.byKey(const Key('contentGuardProfileCandidate-0')),
        findsNothing,
      );
      expect(find.text(_unconfiguredHint), findsOneWidget);
      expect(_repo().atoms(enabledOnly: false), isEmpty);

      await _flushRealAsync(tester);
      expect(find.text(_unconfiguredHint), findsNothing);
      await _settleTimers(tester);
    });

    testWidgets('says_there_is_nothing_to_distill_on_an_empty_ledger', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);

      final transport = _StubDraftTransport(raw: _twoCandidateAnswer);
      await _pumpPage(tester, transport: transport);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text(_noFeedbackHint), findsOneWidget);
      // 空账本不配置 AI 也不连网：一次请求都不该发出去。
      expect(transport.calls, 0);

      await _flushRealAsync(tester);
      await _settleTimers(tester);
    });

    testWidgets('shows_candidates_and_writes_the_selected_ones', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      // 证据下标与 _twoCandidateAnswer 对应：0 = report，2 = like。
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了', at: 100),
        _event('r2', FeedbackKind.dislike, text: '又是抽奖', at: 200),
        _event('r3', FeedbackKind.like, text: '这个科普不错', at: 300),
      ]);

      final transport = _StubDraftTransport(raw: _twoCandidateAnswer);
      await _pumpPage(tester, transport: transport);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await _flushShort(tester);

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(transport.calls, 1);
      expect(find.text('不想看剧透'), findsOneWidget);
      expect(find.text('喜欢科普'), findsOneWidget);
      // 副标题：极性 + 本地回查的来源 + 证据条数。
      expect(find.text('不想要这类 · 举报 · 1 条证据'), findsOneWidget);
      expect(find.text('喜欢这类 · 点赞 · 1 条证据'), findsOneWidget);
      // 默认全选。
      expect(find.text('采纳选中的 2 条'), findsOneWidget);

      // 取消第二条之后只剩一条。
      await tester.tap(
        find.byKey(const ValueKey<String>('contentGuardProfileCandidate-1')),
      );
      await tester.pump();
      expect(find.text('采纳选中的 1 条'), findsOneWidget);

      await tester.tap(find.byKey(const Key('contentGuardProfileAccept')));
      await _flushRealAsync(tester);

      final atoms = _repo().atoms(enabledOnly: false);
      expect(atoms, hasLength(1));
      expect(atoms.single.text, '不想看剧透');
      expect(atoms.single.polarity, ProfilePolarity.against);
      // 来源是本地回查出来的 report，不是模型说的那个。
      expect(atoms.single.sourceKind, FeedbackKind.report);
      expect(find.text('不想看剧透'), findsOneWidget);

      await _settleTimers(tester);
    });

    testWidgets('the_prompt_carries_no_identifier', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了', at: 100),
        _event('r2', FeedbackKind.dislike, text: '又是抽奖', at: 200),
      ]);

      final transport = _StubDraftTransport(raw: _twoCandidateAnswer);
      await _pumpPage(tester, transport: transport);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await _flushShort(tester);

      final prompt = transport.lastPrompt;
      expect(prompt, isNotNull);
      // 请求里只有评论正文这类素材，没有评论 id、账号 scope 或举报理由。
      for (final needle in <String>[
        'r1',
        'r2',
        'targetId',
        'accountScopeId',
        'reasonDesc',
        _recorder().accountScopeId,
      ]) {
        expect(prompt!.contains(needle), isFalse, reason: needle);
      }

      await tester.tap(find.text('关闭'));
      await _flushShort(tester);
      await _settleTimers(tester);
    });

    testWidgets('accepting_the_same_batch_twice_does_not_double_count', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了', at: 100),
      ]);
      // 让桩永远回同一条候选。
      final transport = _StubDraftTransport(
        raw: '[{"text":"不想看剧透","polarity":"against","evidence":[0]}]',
      );

      await _pumpPage(tester, transport: transport);
      await tester.pump();

      Future<void> runOnce() async {
        await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
        await _flushShort(tester);
        final accept = find.byKey(const Key('contentGuardProfileAccept'));
        // 第二轮同文本候选在解码阶段就被丢掉，一条都不剩，也就没有可采纳的按钮。
        if (accept.evaluate().isNotEmpty) {
          await tester.tap(accept);
        }
        await _flushRealAsync(tester);
      }

      await runOnce();
      expect(_repo().atoms(enabledOnly: false), hasLength(1));

      await runOnce();

      // 第二次：同文本候选在解码阶段就被静默丢弃（不计入 rejected），
      // 所以一条也没采纳，画像没有 double count。
      final atoms = _repo().atoms(enabledOnly: false);
      expect(atoms, hasLength(1));
      expect(atoms.single.hits, 1);

      await _settleTimers(tester);
    });

    testWidgets('a_transport_error_is_shown_and_leaves_the_profile_alone', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了', at: 100),
      ]);

      final transport = _StubDraftTransport(
        raw: '[]',
        error: const RuleDraftException(RuleDraftException.timeout),
      );
      await _pumpPage(tester, transport: transport);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await _flushShort(tester);

      expect(find.text('请求超时'), findsOneWidget);
      expect(
        find.byKey(const Key('contentGuardProfileDistillError')),
        findsOneWidget,
      );
      // timeout 默认可重试，所以重试按钮在，且输入区（这里是候选区）还没出现。
      expect(
        find.byKey(const Key('contentGuardProfileAccept')),
        findsNothing,
      );

      await tester.tap(find.text('关闭'));
      await _flushShort(tester);
      expect(_repo().atoms(enabledOnly: false), isEmpty);

      await _settleTimers(tester);
    });

    testWidgets('a_format_error_is_named_and_the_retry_button_stays', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了', at: 100),
      ]);

      final transport = _StubDraftTransport(raw: 'not json at all');
      await _pumpPage(tester, transport: transport);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await _flushShort(tester);

      // 解析失败不是「模型没归纳出东西」：要指名格式问题，且不能把重试藏掉。
      expect(find.text('模型返回格式无法解析'), findsOneWidget);
      expect(
        find.byKey(const Key('contentGuardProfileDistillError')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('contentGuardProfileDistillRetry')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('contentGuardProfileAccept')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const Key('contentGuardProfileDistillRetry')),
      );
      await _flushShort(tester);
      expect(transport.calls, 2);
      expect(find.text('模型返回格式无法解析'), findsOneWidget);

      await tester.tap(find.text('关闭'));
      await _flushShort(tester);
      expect(_repo().atoms(enabledOnly: false), isEmpty);
      await _settleTimers(tester);
    });

    testWidgets('a_fenced_json_answer_is_read_normally', (tester) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了', at: 100),
        _event('r2', FeedbackKind.dislike, text: '又是抽奖', at: 200),
        _event('r3', FeedbackKind.like, text: '这个科普不错', at: 300),
      ]);

      final transport = _StubDraftTransport(
        raw: '```json\n$_twoCandidateAnswer\n```',
      );
      await _pumpPage(tester, transport: transport);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await _flushShort(tester);

      // Common model formatting must not be mistaken for an unreadable answer.
      expect(find.text('不想看剧透'), findsOneWidget);
      expect(find.text('喜欢科普'), findsOneWidget);
      expect(find.text('采纳选中的 2 条'), findsOneWidget);

      await tester.tap(find.text('关闭'));
      await _flushShort(tester);
      await _settleTimers(tester);
    });

    testWidgets('a_scope_mismatch_writes_nothing_and_explains_why', (
      tester,
    ) async {
      _useTallSurface(tester);
      await resetAll(tester);
      await resetAi(tester);
      // 账本里有东西，但它可能属于另一个 scope；这里先把采集账号切成另一个号。
      await _seedEvents(tester, [
        _event('r1', FeedbackKind.report, text: '剧透狗别发了', at: 100),
      ]);
      await _real(tester, () async {
        _useDistinctReplyAccount();
      });
      addTearDown(() {
        Accounts.accountMode[AccountType.reply.index] = AnonymousAccount();
      });

      final transport = _StubDraftTransport(raw: _twoCandidateAnswer);
      await _pumpPage(tester, transport: transport);
      await tester.pump();

      await tester.tap(find.byKey(const Key('contentGuardProfileDistill')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 作用域不一致：不读对方账本（一次请求都不发），不写画像，把原因说清楚。
      expect(transport.calls, 0);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text(scopeMismatchHint), findsOneWidget);
      expect(_repo().atoms(enabledOnly: false), isEmpty);
      expect(_recorder().events(), isNotEmpty, reason: '账本本身没被清空');

      await _settleTimers(tester);
    });
  });
}
