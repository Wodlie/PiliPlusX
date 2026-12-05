/// The authorization layer of the AI remote verdict (slice 1C-5a).
///
/// ## What is under test
///
/// Nothing builds a transport here and nothing reaches the network. What these
/// checks pin down is the gate in front of that: which stored values let a
/// comment body be sent at all, which of them force the guard assembly to be
/// rebuilt, and the fact that the API key this layer stores cannot leave the
/// device through a settings export.
///
/// ## How a rebuild is observed
///
/// syncContentGuard keeps the existing owner when nothing changed and rebuilds
/// when anything did. The owner is private, and contentGuardLease answers only
/// for the current commit scope, so neither can tell "kept" from "rebuilt".
/// contentGuardBridge can: it is built together with the list state on a
/// rebuild and is left untouched on a reuse, so comparing identities is the
/// public consequence of that branch rather than a peek at its inputs.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show Content, MainListReply, Member, ReplyInfo;
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/pages/common/reply/reply_controller.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_mixin.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/storage/ai_credentials.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import '../support/test_root_reply_controller.dart';

/// Map-backed [KeyValueStore]: the credentials layer runs without Hive.
final class _MemoryStore implements KeyValueStore {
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
  Iterable<String> keys() => values.keys.toList(growable: false);

  @override
  bool containsKey(String key) => values.containsKey(key);
}

/// A transport double. It is only ever counted, never driven: every check below
/// is about whether the gate would allow a batch, not about what a batch does.
final class _CountingTransport implements AiVerdictTransport {
  int calls = 0;

  @override
  Stream<String> streamBatch(AiBatchRequest request) {
    calls++;
    return const Stream<String>.empty();
  }
}

/// A controller whose AI wiring is fixed by the test.
class _WiredController extends TestRootReplyController
    with ReplyGuardListMixin<MainListReply> {
  _WiredController({
    required super.oid,
    required super.replyType,
    this.wired = false,
  });

  /// Whether a transport and a model id exist at all - the 1C-5b side.
  final bool wired;

  final _CountingTransport _counting = _CountingTransport();

  int get calls => _counting.calls;

  @override
  AiVerdictTransport? get aiVerdictTransport => wired ? _counting : null;

  @override
  String get aiModelId => wired ? 'test-model' : '';
}

/// One root comment; like/count stay unset so the planner promotes no thread.
ReplyInfo _reply({required int id, required String message}) => ReplyInfo(
  id: Int64(id),
  mid: Int64(9001),
  ctime: Int64(1700000000),
  content: Content()..message = message,
  member: Member()..level = Int64(6),
);

/// Runs the event loop until the commit handler's detached passes have finished.
Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await pumpEventQueue();
  }
}

/// Writes the box into the state a finished install has.
///
/// The marker is what ContentGuardBoxMove.isReady reads; without it every
/// syncContentGuard retires before the reuse branch is reached.
Future<void> _markNamespaceReady() => GStorage.contentGuard!.put(
  ContentGuardStorageKeys.boxMoveMarker,
  ContentGuardStorageKeys.boxMoveDone,
);

/// Drops every durable namespace key while keeping the move marker.
Future<void> _resetGuardStore() async {
  final box = GStorage.contentGuard!;
  final stale = <String>[
    for (final key in box.keys)
      if (key is String &&
          key != ContentGuardStorageKeys.boxMoveMarker &&
          key.startsWith(ContentGuardStorageKeys.root))
        key,
  ];
  for (final key in stale) {
    await box.delete(key);
  }
}

Future<void> _setAiSettings({
  bool enabled = false,
  String endpoint = '',
  String model = '',
}) async {
  await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, enabled);
  await GStorage.setting.put(SettingBoxKey.contentGuardAiEndpoint, endpoint);
  await GStorage.setting.put(SettingBoxKey.contentGuardAiModel, model);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_ai_optin_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
    expect(
      GStorage.contentGuard,
      isNotNull,
      reason: 'syncContentGuard degrades without the dedicated box',
    );
    await _markNamespaceReady();
  });

  setUp(() async {
    await GStorage.setting.put(SettingBoxKey.contentGuardEnabled, true);
    await GStorage.setting.put(SettingBoxKey.contentGuardSuggestionsEnabled, false);
    await _setAiSettings();
    await _resetGuardStore();
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  /// Binds a controller the way a page does, and closes it before the next test.
  _WiredController bind(String tag, {bool wired = false}) {
    final controller = _WiredController(oid: 4321, replyType: 1, wired: wired);
    Get.put<_WiredController>(controller, tag: tag);
    addTearDown(() {
      if (!controller.isClosed) controller.onClose();
    });
    return controller;
  }

  test('defaults_to_disabled_and_unconfigured', () async {
    // A fresh install: none of the three settings was ever written.
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiEnabled);
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiEndpoint);
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiModel);

    expect(Pref.contentGuardAiEnabled, isFalse);
    expect(Pref.contentGuardAiEndpoint, isEmpty);
    expect(Pref.contentGuardAiModel, isEmpty);

    // The defaults alone are not the claim: with everything else in place -
    // feature on, transport wired, model id non-empty - the gate stays closed and
    // no batch is built when a row is committed.
    final controller = bind('defaults', wired: true);
    expect(controller.aiVerdictTransport, isNotNull);
    expect(controller.aiModelId, isNotEmpty);
    expect(controller.aiGuardEnabled, isFalse);

    expect(await controller.syncContentGuard(), isTrue);
    controller.loadingState.value = Success<List<ReplyInfo>?>(
      <ReplyInfo>[_reply(id: 1001, message: 'a sharp comment')],
    );
    await _settle();

    expect(controller.contentGuardProjection, isNotNull);
    expect(controller.calls, 0);
    expect(controller.guardAiRevision.value, 0);
  });

  test('enabling_requires_all_four_conditions', () async {
    final controller = bind('all-four', wired: true);

    // Baseline: every gate closed.
    await _setAiSettings();
    expect(controller.aiGuardEnabled, isFalse);

    // Opt-in alone: nothing to send to yet.
    await _setAiSettings(enabled: true);
    expect(
      controller.aiGuardEnabled,
      isFalse,
      reason: 'an opt-in without an endpoint sends nothing',
    );

    // `_setAiSettings` rewrites all three keys, so the opt-in has to be restated
    // here: passing only the endpoint would leave it off and the gate closed.
    await _setAiSettings(
      enabled: true,
      endpoint: 'https://ai.example.com/v1/chat',
    );
    expect(
      controller.aiGuardEnabled,
      isTrue,
      reason: 'feature + opt-in + transport + model id + endpoint all hold',
    );

    // The feature switch is the outermost gate and still wins.
    await GStorage.setting.put(SettingBoxKey.contentGuardEnabled, false);
    expect(controller.aiGuardEnabled, isFalse);
    await GStorage.setting.put(SettingBoxKey.contentGuardEnabled, true);

    // A whitespace-only endpoint is not an endpoint.
    await _setAiSettings(enabled: true, endpoint: '   ');
    expect(controller.aiGuardEnabled, isFalse);

    // Opt-in off with everything else configured: the shape a user who filled the
    // fields in but never ticked the box has.
    await _setAiSettings(endpoint: 'https://ai.example.com/v1');
    expect(
      controller.aiGuardEnabled,
      isFalse,
      reason: 'opt-in off defeats a fully configured transport',
    );

    // No transport at all: the mixin's own defaults.
    final plain = bind('all-four-plain');
    await _setAiSettings(enabled: true, endpoint: 'https://ai.example.com/v1');
    expect(plain.aiVerdictTransport, isNull);
    expect(plain.aiModelId, isEmpty);
    expect(plain.aiGuardEnabled, isFalse);
  });

  test('each_gate_change_forces_rebuild', () async {
    final controller = bind('rebuild', wired: true);
    await _setAiSettings(enabled: true, endpoint: 'https://ai.example.com/v1');
    expect(await controller.syncContentGuard(), isTrue);
    final bound = controller.contentGuardBridge;
    expect(bound, isNotNull);

    // Nothing changed: the assembly and its bridge are kept. Without this the
    // rebuilds below would only prove that a rebuild always happens.
    expect(await controller.syncContentGuard(), isTrue);
    expect(
      identical(controller.contentGuardBridge, bound),
      isTrue,
      reason: 'the unchanged case must reuse',
    );

    /// Changes one setting, then asserts the next sync built a new assembly.
    Future<void> expectRebuild(
      String reason,
      Future<void> Function() change,
    ) async {
      final before = controller.contentGuardBridge;
      await change();
      expect(await controller.syncContentGuard(), isTrue, reason: reason);
      expect(
        identical(controller.contentGuardBridge, before),
        isFalse,
        reason: reason,
      );
    }

    // 1. The opt-in, in both directions: off must drop the AI rules and on must
    // re-attach them, and neither may keep the previous owner.
    await expectRebuild(
      'turning the opt-in off must not keep the AI rules',
      () => _setAiSettings(enabled: false, endpoint: 'https://ai.example.com/v1'),
    );
    await expectRebuild(
      'turning it back on must rebuild rather than reuse',
      () => _setAiSettings(enabled: true, endpoint: 'https://ai.example.com/v1'),
    );

    // 2. The endpoint.
    await expectRebuild(
      'a new endpoint is a new transport target',
      () => _setAiSettings(enabled: true, endpoint: 'https://ai.example.com/v2'),
    );

    // 3. The model.
    await expectRebuild(
      'a new model id is a new judging target',
      () => _setAiSettings(
        enabled: true,
        endpoint: 'https://ai.example.com/v2',
        model: 'other-model',
      ),
    );

    // 4. The derived gate: the endpoint emptied while the opt-in stays on. A
    // comparison of the raw settings alone would miss this if the gate were
    // computed independently of the values it is derived from.
    await expectRebuild(
      'clearing the endpoint closes the gate and drops the AI rules',
      () => _setAiSettings(enabled: true),
    );
    expect(controller.aiGuardEnabled, isFalse);

    // A change with no AI term in it still forces a rebuild: the four new terms
    // sit beside the old comparison, not in place of it.
    await expectRebuild(
      'the suggestion switch is still a rebuild input',
      () async {
        await GStorage.setting.put(
          SettingBoxKey.contentGuardSuggestionsEnabled,
          true,
        );
      },
    );
  });

  test('blank_key_is_no_key', () async {
    final store = _MemoryStore();

    expect(AiCredentials.read(store), isNull);
    expect(AiCredentials.isConfigured(store), isFalse);

    await AiCredentials.write(store, '   ');
    expect(
      store.containsKey(ContentGuardStorageKeys.aiApiKey),
      isFalse,
      reason: 'blank means clear, so nothing is stored',
    );
    expect(AiCredentials.read(store), isNull);

    await AiCredentials.write(store, '  sk-synthetic-1234  ');
    expect(AiCredentials.read(store), 'sk-synthetic-1234');
    expect(AiCredentials.isConfigured(store), isTrue);
    expect(store.get(ContentGuardStorageKeys.aiApiKey), 'sk-synthetic-1234');

    // Blank again: the stored key is removed, not overwritten with whitespace.
    await AiCredentials.write(store, '');
    expect(store.containsKey(ContentGuardStorageKeys.aiApiKey), isFalse);
    expect(AiCredentials.read(store), isNull);

    // A value an older layer might have left behind is not a key.
    await AiCredentials.write(store, 'sk-synthetic-5678');
    store.values[ContentGuardStorageKeys.aiApiKey] = 42;
    expect(AiCredentials.read(store), isNull);

    // clear() on an empty store is a no-op, not a failure.
    await AiCredentials.clear(store);
    expect(AiCredentials.read(store), isNull);
  });

  test('api_key_never_exported', () async {
    const secret = 'sk-synthetic-do-not-export';
    final store = HiveKeyValueStore(GStorage.contentGuard!);
    await AiCredentials.write(store, secret);
    expect(AiCredentials.read(store), secret);

    final exported = GStorage.exportAllSettings();
    expect(exported, isNot(contains(secret)));

    // Parsing the payload proves the check is about the serialized document and
    // not about one string that happens to differ.
    final decoded = jsonDecode(exported) as Map<String, dynamic>;
    expect(
      decoded.keys,
      everyElement(isIn(<String>['setting', 'video'])),
      reason: 'only the two exportable boxes may appear',
    );
    final setting = decoded['setting'] as Map<String, dynamic>;
    expect(setting.keys, isNot(contains(ContentGuardStorageKeys.aiApiKey)));
    expect(setting.values, isNot(contains(secret)));
    expect(
      GStorage.setting.toMap().values,
      isNot(contains(secret)),
      reason: 'the key belongs to the contentGuard box, not to setting',
    );

    // The configuration, by contrast, IS in the setting box: exportable on
    // purpose, because it is not a secret.
    expect(setting.keys, contains(SettingBoxKey.contentGuardAiEnabled));
    expect(setting.keys, contains(SettingBoxKey.contentGuardAiEndpoint));
    expect(setting.keys, contains(SettingBoxKey.contentGuardAiModel));

    await AiCredentials.clear(store);
  });

  test('credentials_file_is_pure_dart', () {
    final source = File(
      'lib/services/content_guard/storage/ai_credentials.dart',
    ).readAsStringSync();
    final imports = RegExp(r"import\s+'([^']+)';")
        .allMatches(source)
        .map((match) => match.group(1)!)
        .toList();

    expect(imports, isNotEmpty);
    expect(
      imports,
      everyElement(startsWith('package:PiliPlus/services/content_guard/storage/')),
      reason: 'only the storage layer it belongs to may be imported',
    );
    for (final imported in imports) {
      expect(
        imported,
        isNot(
          anyOf(
            contains('flutter'),
            contains('dart:ui'),
            contains('package:get/'),
            contains('hive'),
            contains('dio'),
            contains('grpc'),
          ),
        ),
        reason: imported,
      );
    }

    // The shape the contract fixes, which no behaviour check can observe.
    expect(source, contains('static String? read(KeyValueStore store)'));
    expect(source, contains('static Future<void> write('));
    expect(source, contains('static Future<void> clear('));
    expect(source, contains('static bool isConfigured('));
    expect(source, isNot(contains('print(')));
  });

  test('no_network_code_in_this_slice', () {
    // This slice adds storage, not a provider: the real transport is 1C-5b, so
    // neither file may pull an HTTP client in.
    final patterns = RegExp(
      r"import\s+'package:(dio|http)/|Request\(\)\.(dio|http11Dio)",
    );
    for (final path in <String>[
      'lib/services/content_guard/storage/ai_credentials.dart',
      'lib/pages/common/reply/reply_guard_mixin.dart',
    ]) {
      final source = File(path).readAsStringSync();
      expect(patterns.hasMatch(source), isFalse, reason: path);
    }
  });
}
