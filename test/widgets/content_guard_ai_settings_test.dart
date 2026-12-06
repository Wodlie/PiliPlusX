import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/content_guard_ai_provider.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/pages/setting/models/block_filter_settings.dart';
import 'package:PiliPlus/pages/setting/models/model.dart';
import 'package:PiliPlus/services/content_guard/storage/ai_credentials.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:hive_ce/hive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 设置页 AI 判定入口：开关、凭证对话框、以及 box 打不开时的禁用分支。
///
/// 全部走真实的 Hive box（临时目录）而不是内存 fake：这里要验的恰是「值到底
/// 存进了哪个 box」，换成 fake 就等于把被测对象替换掉了。

const String _credentialTitle = 'AI 判定服务配置';

/// 合成密钥：任何界面、任何 hint 都不该出现这个串。
const String _secretKey = 'sk-test-hidden-0123456789abcdef';

const Key _endpointField = Key('contentGuardAiEndpointField');
const Key _modelField = Key('contentGuardAiModelField');
const Key _keyField = Key('contentGuardAiKeyField');
const Key _clearKeyButton = Key('contentGuardAiClearKeyButton');
const Key _saveButton = Key('contentGuardAiSaveButton');
const Key _allowNoKeySwitch = Key('contentGuardAiAllowNoKey');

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

NormalModel _normalModelByTitle(String title) => blockFilterSettings
    .whereType<NormalModel>()
    .firstWhere((model) => model.effectiveTitle == title);

SwitchModel _switchModelByKey(String setKey) => blockFilterSettings
    .whereType<SwitchModel>()
    .firstWhere((model) => model.setKey == setKey);

Widget _host(Widget child) => MaterialApp(
  builder: FlutterSmartDialog.init(),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

/// 默认 800x600 装不下三个输入框 + 按钮，点到不可见的控件等于没测。
/// dpr 也显式钉住：逻辑尺寸 = physicalSize / dpr，只改前者会有宿主机差异。
void _useTallSurface(WidgetTester tester) {
  tester.view
    ..physicalSize = const Size(1200, 2400)
    ..devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

/// 把对话框回调发起的 Hive 写排空。
///
/// 这个文件必须用真实 Hive：被测的是设置对话框，它的读写都走 `Pref` /
/// `GStorage.setting` 与 ContentGuard box，没有注入口可换
/// （`ContentGuardProfilePage.store` 只覆盖画像页那一层）。
///
/// `hive_ce` 的写是串行的：`ReadWriteSync.syncWrite` 先 await 上一笔写的
/// completer。点击回调发起的写落在本用例的 fake-async zone，真实文件 I/O 只在
/// `runAsync` 的时间片里跑，而 I/O 完成后的续体又要靠 `pump()` 才能推进。因此
/// 不能一上来就在真实 zone 里 await 探针写：那等于在队列尚未排空时又排到队尾，
/// 而队首还冻在 fake zone 里——那是死锁，不是收敛。
///
/// 这里先用 fake-zone 的探针（两个 box 各写一批再删掉）排在页面遗留的写后面，
/// 再交替推进两个 zone：每轮先给真实 I/O 一个时间片，再 pump 一次让 fake-zone
/// 的续体跑起来。探针返回说明两个队列都排空了。
///
/// 超时必须放在 `runAsync` 内部：放到外面会让超时后的 future 还挂在
/// `_runningAsyncTasks` 上，污染后续用例（`Reentrant call to runAsync() denied`）。
/// 超时让它变成一条指名道姓的失败，而不是整个用例 10 分钟静默挂死。
Future<void> _settleWrites(WidgetTester tester) async {
  var drained = false;
  Object? failure;
  final probe = () async {
    try {
      for (var i = 0; i < 8; i++) {
        await GStorage.setting.put('test.settleProbe', i);
      }
      await GStorage.setting.delete('test.settleProbe');
      final guard = GStorage.contentGuard;
      if (guard != null) {
        for (var i = 0; i < 8; i++) {
          await guard.put('test.settleProbe', i);
        }
        await guard.delete('test.settleProbe');
      }
    } catch (error) {
      failure = error;
    } finally {
      drained = true;
    }
  }();
  unawaited(probe);

  // Alternate the zones: give the real file I/O a slice, then pump so the
  // fake-zone continuation of that write can run and queue the next one.
  final stopwatch = Stopwatch()..start();
  while (!drained && stopwatch.elapsed < const Duration(seconds: 20)) {
    await tester.runAsync(
      () => Future<void>.delayed(
        const Duration(milliseconds: 10),
      ).timeout(const Duration(seconds: 2)),
    );
    await tester.pump();
  }

  if (!drained) {
    fail('settle 超时：Hive 写队列没能在 20s 内排空');
  }
  if (failure != null) {
    fail('settle 失败：$failure');
  }

  await tester.pump();
}

/// 在本用例的 fake-zone 里跑一次 Hive 写，并交替推进真实 I/O 与 fake 续体。
///
/// 不能把写放进 `tester.runAsync`：上一笔写（可能来自上一个用例）完成后留下的
/// `ReadWriteSync._writeTask` future 是在 fake-zone 里创建的，真实 zone 里 await
/// 它时它的完成通知仍排在 fake-zone 的微任务队列里，没有 `pump()` 就永远等不到。
/// 所以这里让写继续留在 fake-zone，每轮 `runAsync` 给文件 I/O 一个时间片，
/// 再 `pump()` 推进写的续体。
Future<void> _real(WidgetTester tester, Future<void> Function() body) async {
  var done = false;
  Object? failure;
  final run = () async {
    try {
      await body();
    } catch (error) {
      failure = error;
    } finally {
      done = true;
    }
  }();
  unawaited(run);

  final stopwatch = Stopwatch()..start();
  while (!done && stopwatch.elapsed < const Duration(seconds: 20)) {
    await tester.runAsync(
      () => Future<void>.delayed(
        const Duration(milliseconds: 10),
      ).timeout(const Duration(seconds: 2)),
    );
    await tester.pump();
  }

  if (!done) {
    fail('真实 I/O 超时：Hive 写队列没能在 20s 内排空');
  }
  if (failure != null) {
    fail('真实 I/O 失败：$failure');
  }
  await tester.pump();
}

/// 清掉三个设置键与已存密钥，让每个用例都从"用户从没配过"开始。
Future<void> _resetState(WidgetTester tester) => _real(tester, () async {
  await GStorage.setting.delete(SettingBoxKey.contentGuardAiEnabled);
  await GStorage.setting.delete(SettingBoxKey.contentGuardAiEndpoint);
  await GStorage.setting.delete(SettingBoxKey.contentGuardAiModel);
  await GStorage.setting.delete(SettingBoxKey.contentGuardAiAllowNoKey);
  final box = GStorage.contentGuard;
  if (box != null) {
    await AiCredentials.clear(HiveKeyValueStore(box));
  }
});

/// 让真实 I/O（Hive 写盘）跑完，再把结果 pump 回界面。
Future<void> _flushRealAsync(WidgetTester tester) async {
  // 顺序要紧：`tap` 只是排下了对话框的 pop 与随后的异步写，先 pump 一帧让它们
  // 真正开始，再让真实 I/O 跑完，最后 pump 把结果应用到界面上。反过来先
  // `_settleWrites` 是空转——那一刻队列还是空的。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await _settleWrites(tester);
  await tester.pump();
  // 把提示的显示计时器走完，再走完它的退场动画：残留的 timer 会让用例在拆树时
  // 以 "A Timer is still pending" 失败。
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(const Duration(milliseconds: 500));
}

/// 收尾：拆树并把提示的计时器走完，否则用例会以 "A Timer is still pending" 结束。
Future<void> _settleTimers(WidgetTester tester) async {
  await _settleWrites(tester);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 5));
}

/// 输入框本体：decoration 挂在 TextFormField 内部的 TextField 上。
TextField _textFieldOf(WidgetTester tester, Key fieldKey) =>
    tester.widget<TextField>(
      find.descendant(
        of: find.byKey(fieldKey),
        matching: find.byType(TextField),
      ),
    );

Future<void> _openCredentialDialog(WidgetTester tester) async {
  await tester.tap(find.text(_credentialTitle));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late HttpClientAdapter originalAdapter;
  late _OfflineAdapter offlineAdapter;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_guard_ai_settings_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
    // 这个文件本身不碰 `Accounts`，但 `GStorage.init()` 之后的任何一次游客身份
    // 解析都会发 /x/frontend/finger/spi（lib/utils/accounts/account.dart）。
    // 先换掉 dio 的适配器，请求就出不了这个进程；顺带也不必再依赖
    // flutter_test 的 HttpOverrides 兜底。
    // `Request.dio` is a `late` field assigned by the singleton's constructor,
    // so touching it before the first `Request()` throws LateInitializationError
    // rather than creating it. Build the singleton first, then swap its adapter.
    Request();
    originalAdapter = Request.dio.httpClientAdapter;
    offlineAdapter = _OfflineAdapter();
    Request.dio.httpClientAdapter = offlineAdapter;
  });

  var boxSeq = 0;
  setUp(() async {
    // Hive's write lock future is created in the zone that starts the write. A
    // widget test writes from its own fake-async zone, so a shared box would
    // leave the next test awaiting a future from a zone that no longer gets
    // pumped. Give each test its own boxes; the old ones are left open and die
    // with the test process.
    final seq = boxSeq++;
    GStorage.setting = await Hive.openBox<dynamic>('settings_widget_$seq');
    GStorage.contentGuard = await Hive.openBox<dynamic>(
      'contentGuard_widget_$seq',
    );
  });

  tearDownAll(() {
    Request.dio.httpClientAdapter = originalAdapter;
    // The Hive close future was scheduled from the widget-test fake-async zone;
    // awaiting it here can never resume. Let it finish in the background, then
    // remove the temporary box directory.
    unawaited(
      GStorage.close()
          .then((_) async {
            if (tempDir.existsSync()) {
              await tempDir.delete(recursive: true);
            }
          })
          .catchError((Object _) {}),
    );
  });

  testWidgets('ai_toggle_is_off_by_default_and_persists', (tester) async {
    _useTallSurface(tester);
    await _resetState(tester);

    // 默认关闭：没有键、Pref 读成 false。
    expect(GStorage.setting.get(SettingBoxKey.contentGuardAiEnabled), isNull);
    expect(Pref.contentGuardAiEnabled, isFalse);

    final model = _switchModelByKey(SettingBoxKey.contentGuardAiEnabled);
    await tester.pumpWidget(_host(model.widget));
    await tester.pump();

    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(model.effectiveSubtitle, contains('第三方 AI 服务'));
    expect(model.effectiveSubtitle, contains('默认关闭'));

    await tester.tap(find.byType(Switch));
    await _flushRealAsync(tester);

    // 落库先断言：写入在内存里同步生效，不受事件循环影响。
    expect(GStorage.setting.get(SettingBoxKey.contentGuardAiEnabled), isTrue);
    expect(Pref.contentGuardAiEnabled, isTrue);
    await tester.pump();
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);

    await _settleTimers(tester);
  });

  testWidgets('key_is_never_rendered_from_storage', (tester) async {
    _useTallSurface(tester);
    await _resetState(tester);

    final store = HiveKeyValueStore(GStorage.contentGuard!);
    await _real(tester, () => AiCredentials.write(store, _secretKey));
    expect(AiCredentials.read(store), _secretKey);

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    // 已配置只表现为一句提示，密钥本身既不在 Text 里，也不在输入框里。
    final keyInput = _textFieldOf(tester, _keyField);
    expect(keyInput.decoration!.hintText, contains('已配置'));
    expect(keyInput.decoration!.hintText, contains('留空则不修改'));
    // 输入框本身是空的（已配置时不回填），所以光标里没有那个串。
    expect(keyInput.controller?.text ?? '', isEmpty);

    // 这一条才是断言的全部：textContaining 同时匹配 Text 与 EditableText 的
    // 当前内容，界面任何位置出现密钥都会被它抓到。
    expect(find.textContaining(_secretKey), findsNothing);
    for (final text in tester.widgetList<Text>(find.byType(Text))) {
      expect(text.data ?? '', isNot(contains(_secretKey)));
    }

    // 留空保存不覆盖：密钥仍在，且输入框依旧不回填。
    await tester.tap(find.byKey(_saveButton));
    await _flushRealAsync(tester);
    expect(AiCredentials.read(store), _secretKey);

    await _settleTimers(tester);
  });

  testWidgets('blank_endpoint_or_model_is_saved_as_unconfigured', (
    tester,
  ) async {
    _useTallSurface(tester);
    await _resetState(tester);

    // 先存一份非空配置，才能证明「用户改成了空白」而不是「本来就空」。
    await _real(tester, () async {
      await GStorage.setting.put(
        SettingBoxKey.contentGuardAiEndpoint,
        'https://old.example/v1/chat/completions',
      );
      await GStorage.setting.put(
        SettingBoxKey.contentGuardAiModel,
        'old-model',
      );
    });

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    await tester.enterText(find.byKey(_endpointField), '   ');
    await tester.enterText(find.byKey(_modelField), '   ');
    await tester.tap(find.byKey(_saveButton));
    await _flushRealAsync(tester);

    expect(Pref.contentGuardAiEndpoint, isEmpty);
    expect(Pref.contentGuardAiModel, isEmpty);
    expect(GStorage.setting.get(SettingBoxKey.contentGuardAiEndpoint), '');
    expect(GStorage.setting.get(SettingBoxKey.contentGuardAiModel), '');

    // 对话框已关闭：保存走的是「下次刷新评论区生效」，不是本页残留状态。
    expect(find.byKey(_saveButton), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('clearing_the_key_removes_it', (tester) async {
    _useTallSurface(tester);
    await _resetState(tester);

    final store = HiveKeyValueStore(GStorage.contentGuard!);
    await _real(tester, () => AiCredentials.write(store, _secretKey));
    expect(AiCredentials.read(store), _secretKey);

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    expect(find.byKey(_clearKeyButton), findsOneWidget);
    await tester.tap(find.byKey(_clearKeyButton));
    await _flushRealAsync(tester);

    expect(AiCredentials.read(store), isNull);
    expect(
      GStorage.contentGuard!.get(ContentGuardStorageKeys.aiApiKey),
      isNull,
    );
    expect(find.byKey(_clearKeyButton), findsNothing);
    expect(find.text('当前未保存密钥'), findsOneWidget);

    await _settleTimers(tester);
  });

  testWidgets('allow_no_key_switch_is_off_by_default_and_persists', (
    tester,
  ) async {
    _useTallSurface(tester);
    await _resetState(tester);

    // 缺键等同于 false：旧备份里没有这个键，恢复后必须仍然是「要密钥」。
    expect(
      GStorage.setting.get(SettingBoxKey.contentGuardAiAllowNoKey),
      isNull,
    );
    expect(Pref.contentGuardAiAllowNoKey, isFalse);

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    // 默认不勾选，也不在打开时就把设置写脏。
    final tile = tester.widget<SwitchListTile>(find.byKey(_allowNoKeySwitch));
    expect(tile.value, isFalse);
    expect(find.text('端点无需鉴权（Ollama / vLLM 等）'), findsOneWidget);
    expect(
      GStorage.setting.get(SettingBoxKey.contentGuardAiAllowNoKey),
      isNull,
    );

    // 勾选只在对话框本地翻转，保存才落库。
    await tester.tap(find.byKey(_allowNoKeySwitch));
    await tester.pump();
    expect(
      tester.widget<SwitchListTile>(find.byKey(_allowNoKeySwitch)).value,
      isTrue,
    );
    expect(
      GStorage.setting.get(SettingBoxKey.contentGuardAiAllowNoKey),
      isNull,
    );

    await tester.tap(find.byKey(_saveButton));
    await _flushRealAsync(tester);

    expect(
      GStorage.setting.get(SettingBoxKey.contentGuardAiAllowNoKey),
      isTrue,
    );
    expect(Pref.contentGuardAiAllowNoKey, isTrue);

    await _settleTimers(tester);
  });

  testWidgets('key_hint_follows_the_no_auth_declaration', (tester) async {
    _useTallSurface(tester);
    await _resetState(tester);

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    // 没有已存密钥、开关关闭：留空不是一种凭据策略。
    expect(
      _textFieldOf(tester, _keyField).decoration!.hintText,
      '需填写 API 密钥',
    );

    await tester.tap(find.byKey(_allowNoKeySwitch));
    await tester.pump();
    expect(
      _textFieldOf(tester, _keyField).decoration!.hintText,
      '无需鉴权，留空即可',
    );

    // 开关关回去，hint 必须跟着回去，而不是停留在上一种状态。
    await tester.tap(find.byKey(_allowNoKeySwitch));
    await tester.pump();
    expect(
      _textFieldOf(tester, _keyField).decoration!.hintText,
      '需填写 API 密钥',
    );

    // 未保存即取消：两个开关值都不该落库。
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(
      GStorage.setting.get(SettingBoxKey.contentGuardAiAllowNoKey),
      isNull,
    );

    await _settleTimers(tester);
  });

  testWidgets('unsafe_public_http_endpoint_is_rejected_by_the_dialog', (
    tester,
  ) async {
    _useTallSurface(tester);
    await _resetState(tester);

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    await tester.enterText(
      find.byKey(_endpointField),
      'http://example.com/v1/chat/completions',
    );
    await tester.enterText(find.byKey(_modelField), 'public-model');
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();

    // 保存被拦在对话框里：错误文案明确，三项都没有落库。
    expect(find.byKey(_saveButton), findsOneWidget);
    expect(find.text(contentGuardAiPublicHttpMessage), findsOneWidget);
    expect(Pref.contentGuardAiEndpoint, isEmpty);
    expect(GStorage.setting.get(SettingBoxKey.contentGuardAiEndpoint), isNull);
    expect(GStorage.setting.get(SettingBoxKey.contentGuardAiModel), isNull);

    // 改成私网明文端点后同一次打开即可保存：边界放行的是地址，不是协议。
    const String privateEndpoint = 'http://127.0.0.1:11434/v1/chat/completions';
    await tester.enterText(find.byKey(_endpointField), privateEndpoint);
    await tester.pump();
    expect(find.text(contentGuardAiPublicHttpMessage), findsNothing);
    await tester.tap(find.byKey(_saveButton));
    await _flushRealAsync(tester);

    expect(Pref.contentGuardAiEndpoint, privateEndpoint);
    expect(Pref.contentGuardAiModel, 'public-model');
    expect(find.byKey(_saveButton), findsNothing);

    await _settleTimers(tester);
  });

  testWidgets('unsafe_non_http_endpoint_is_rejected_by_the_dialog', (
    tester,
  ) async {
    _useTallSurface(tester);
    await _resetState(tester);

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    await tester.enterText(
      find.byKey(_endpointField),
      'ftp://localhost/v1/chat/completions',
    );
    await tester.tap(find.byKey(_saveButton));
    await tester.pump();

    expect(find.byKey(_saveButton), findsOneWidget);
    expect(
      find.text(contentGuardAiEndpointSchemeMessage),
      findsOneWidget,
    );
    expect(GStorage.setting.get(SettingBoxKey.contentGuardAiEndpoint), isNull);

    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await _settleTimers(tester);
  });

  testWidgets('blank_key_with_the_switch_on_keeps_the_stored_key', (
    tester,
  ) async {
    _useTallSurface(tester);
    await _resetState(tester);

    final store = HiveKeyValueStore(GStorage.contentGuard!);
    await _real(tester, () => AiCredentials.write(store, _secretKey));
    expect(AiCredentials.read(store), _secretKey);

    await tester.pumpWidget(
      _host(_normalModelByTitle(_credentialTitle).widget),
    );
    await tester.pump();
    await _openCredentialDialog(tester);

    // 密钥输入框留空 + 开关打开 + 保存：留空仍是「不修改」，而开关照写。
    // 这两件事必须同时成立 —— 把它们接到同一个分支上是最容易写坏的地方。
    await tester.enterText(find.byKey(_keyField), '   ');
    await tester.tap(find.byKey(_allowNoKeySwitch));
    await tester.pump();
    await tester.tap(find.byKey(_saveButton));
    await _flushRealAsync(tester);

    expect(AiCredentials.read(store), _secretKey, reason: '留空不覆盖已存密钥');
    expect(Pref.contentGuardAiAllowNoKey, isTrue);

    await _settleTimers(tester);
  });

  testWidgets('entry_is_disabled_without_the_dedicated_box', (tester) async {
    _useTallSurface(tester);
    await _resetState(tester);

    final savedBox = GStorage.contentGuard;
    GStorage.contentGuard = null;
    try {
      final model = _normalModelByTitle(_credentialTitle);
      // 不可点：没有任何 onTap，也就不存在回退到 setting/localCache 的写入路径。
      expect(model.onTap, isNull);
      expect(model.effectiveSubtitle, contains('独立存储不可用'));

      await tester.pumpWidget(_host(model.widget));
      await tester.pump();
      // 入口不可点，点击不该有任何反应：命中警告是预期内的，别让它当失败。
      await tester.tap(find.text(_credentialTitle), warnIfMissed: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byKey(_saveButton), findsNothing);
    } finally {
      GStorage.contentGuard = savedBox;
      await _settleTimers(tester);
    }
  });
}
