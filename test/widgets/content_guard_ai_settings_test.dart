import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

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

/// 给真实事件循环一次时间片，再把这个用例 fake-async 里的微任务推完。
///
/// 对话框回调发起的 Hive 写分两段：先在内存 keystore 里同步生效，再 await 真实
/// 文件 I/O。第二段的续体排在本用例的 fake-async zone 里，只有 `pump()` 能推进；
/// 真实 I/O 本身只在 `runAsync()` 开着的时间片里跑。所以两者必须交替。
///
/// 顺序不能反。进了真实 zone 就没有 pump 了，而 hive_ce 的
/// `ReadWriteSync.syncWrite` 会先 await 上一笔写的 completer：box 的写队列里
/// 只要还压着一笔「fake zone 发起、续体没跑完」的写，真实 zone 里发出的下一笔就
/// 永远等不到它——整个用例挂死到 dart_test 的 10 分钟上限，随后同一文件里每个用例
/// 都撞上 `Reentrant call to runAsync() denied`。
/// 把 Hive 的写队列排空。
///
/// 这个文件必须用真实 Hive：被测的是设置对话框，它的读写都走 `Pref` /
/// `GStorage.setting`，没有注入口可换（`ContentGuardProfilePage.store` 只覆盖
/// 画像页那一层）。
///
/// `hive_ce` 的写是串行的：`ReadWriteSync.syncWrite` 先 await 上一笔写的
/// completer。点击回调发起的写落在本用例的 fake-async zone，续体只有 `pump()`
/// 能推进，而真实文件 I/O 只在 `runAsync` 的时间片里跑——两者必须交替。
///
/// 关掉的写不能靠「跑几轮应该够了」：轮数不足会留下一笔没跑完的写，下一笔永远
/// 等不到它，表现为 10 分钟超时。这里让队列自己走完：每轮先把 fake zone 的微任务
/// 推完（`pump`），再给真实事件循环一个时间片（`runAsync`），交替到没有新的
/// 写产生。轮数上限只是防止真的死循环时给出可读的失败，而不是靠它「跑够」。
Future<void> _settleWrites(WidgetTester tester) async {
  // 交替推进两个 zone：先 pump 把 fake zone 里那些写的续体放出去，再给真实
  // 文件 I/O 一个时间片。这不是「跑几轮应该够了」——每一轮的 `runAsync` 都
  // 会真实地往前推进队列，轮数上限只是在真的卡死时给出可读的失败信息，而不是
  // 靠它凑够次数。
  //
  // 不能用探针写判断队列是否为空：`runAsync` 不可重入，探针本身占着那个槽，
  // 循环里就再没机会 pump，探针永远等不到前面写的续体——那是死锁，不是收敛。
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

/// 在真实事件循环里跑一次真实 I/O：widget 测试体处于 fake-async，直接 await
/// 一次 Hive 读写会把用例挂住，必须走 runAsync。
///
/// 进真实 zone 之前先把上一笔遗留的写推完，理由见 [_settleWrites]。
Future<void> _real(WidgetTester tester, Future<void> Function() body) async {
  await _settleWrites(tester);
  await tester.runAsync(body);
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
///
/// 两轮 runAsync 是因为写入由对话框回调发起、完成于真实事件循环：只 flush 一次
/// 时断言可能早于落盘。末尾的长 pump 走完 SmartDialog 提示的计时器。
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
  // 拆树前把写队列推干净：留下半笔写会毒化这个 box，后面的用例全都挂死。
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

  tearDownAll(() async {
    Request.dio.httpClientAdapter = originalAdapter;
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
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
