/// The AI transport wiring of a real comment list (slice 1C-5b).
///
/// ## What is under test
///
/// [VideoReplyController] is the first place where an AI provider is built
/// from the user's own settings, so these checks exercise the real controller -
/// not a double - and never reach the network: a provider is only constructed,
/// never asked for a stream. The gate in front of it is the mixin's
/// `aiGuardEnabled`; what this file pins down is the pair (transport, gate) as
/// a function of the stored settings, the reuse of one provider instance across
/// reads, and the fact that neither the key nor the endpoint may surface in a
/// stringified diagnostic.
///
/// ## Where the values come from
///
/// Configuration lives in the `setting` box (exportable on purpose), the key in
/// the dedicated ContentGuard box (never exported). The endpoint below is a
/// `.invalid` host and the key is synthetic: nothing here may be a real
/// credential, and no request is sent either way.
library;

import 'dart:io';

import 'package:PiliPlus/http/content_guard_ai_provider.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/pages/video/reply/controller.dart';
import 'package:PiliPlus/services/content_guard/storage/ai_credentials.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

const String _endpoint = 'https://ai-1c5b.invalid/v1/chat/completions';
const String _model = 'verdict-model-1c5b';
const String _apiKey = 'sk-synthetic-1c5b-primary';

/// The controller the video comment panel actually runs.
///
/// Bound through Get like the page does, because `onInit` installs the sort
/// mode the list state machine reads. `videoCtr` is a lazy `late final` and
/// none of the AI path touches it, so no `VideoDetailController` is needed.
VideoReplyController _bind(String tag) {
  final controller = VideoReplyController(
    aid: 12345,
    videoType: VideoType.ugc,
    heroTag: tag,
  );
  Get.put<VideoReplyController>(controller, tag: tag);
  return controller;
}

Future<void> _setAiSettings({
  bool enabled = true,
  String endpoint = _endpoint,
  String model = _model,
}) async {
  await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, enabled);
  await GStorage.setting.put(SettingBoxKey.contentGuardAiEndpoint, endpoint);
  await GStorage.setting.put(SettingBoxKey.contentGuardAiModel, model);
}

Future<void> _writeKey(String key) =>
    AiCredentials.write(HiveKeyValueStore(GStorage.contentGuard!), key);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_ai_wiring_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
    expect(
      GStorage.contentGuard,
      isNotNull,
      reason: 'the key has no home without the dedicated box',
    );
  });

  setUp(() async {
    // The outer feature switch is ON in every case below: a closed gate must be
    // attributable to the AI terms, not to ContentGuard being off.
    await GStorage.setting.put(SettingBoxKey.contentGuardEnabled, true);
    await _setAiSettings();
    await _writeKey(_apiKey);
  });

  tearDown(() {
    Get.reset();
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  test('disabled_settings_produce_no_transport', () async {
    // Every sub-case closes exactly one gate and expects the same pair of
    // answers: no transport to send with, and a gate that reads as closed.
    void expectClosed(VideoReplyController controller, String reason) {
      expect(controller.aiVerdictTransport, isNull, reason: reason);
      expect(controller.aiGuardEnabled, isFalse, reason: reason);
    }

    // 1. The opt-in. Everything else is configured, so this case isolates it.
    await _setAiSettings(enabled: false);
    expectClosed(_bind('gate-optin'), 'an opt-in off sends nothing');

    // 2. The endpoint.
    await _setAiSettings(endpoint: '');
    expectClosed(_bind('gate-endpoint'), 'no endpoint, no destination');

    // 3. The model id. It is also what aiModelId publishes, so the two must
    // agree: an empty model closes the gate through the getter, not around it.
    await _setAiSettings(model: '');
    final noModel = _bind('gate-model');
    expectClosed(noModel, 'no model id, nothing to judge with');
    expect(noModel.aiModelId, isEmpty);

    // 4. The key. Configured target, nothing to authenticate with.
    await _setAiSettings();
    await _writeKey('');
    expectClosed(_bind('gate-key'), 'a keyless provider must not be built');

    // 5. The box. The key is stored again, so the only difference from the
    // configured case is that the box holding it never opened: a failed open
    // must degrade the feature, not the launch.
    await _writeKey(_apiKey);
    final box = GStorage.contentGuard;
    GStorage.contentGuard = null;
    try {
      expectClosed(_bind('gate-box'), 'no box, no key, no transport');
    } finally {
      // Restored inline: the box is the one global the rest of this file needs,
      // and leaving it null would poison every later case.
      GStorage.contentGuard = box;
    }
  });

  test('blank_settings_are_treated_as_unconfigured', () async {
    // Someone who typed a space into the endpoint field has not configured an
    // endpoint. The gate reads `isNotEmpty`, so the decision belongs to the
    // getter: with an untrimmed read this case built a provider over '   ' and
    // reported the feature as ready to send a comment body to a blank URL.
    await _setAiSettings(endpoint: '   ', model: '\t ');
    expect(Pref.contentGuardAiEndpoint, isEmpty);
    expect(Pref.contentGuardAiModel, isEmpty);

    // The key is present and the opt-in is on, so only the two blank values
    // stand between this controller and a real request.
    final controller = _bind('blank');
    expect(controller.aiVerdictTransport, isNull);
    expect(controller.aiGuardEnabled, isFalse);
  });

  test('configured_settings_produce_a_provider', () {
    final controller = _bind('wired');

    final transport = controller.aiVerdictTransport;
    expect(transport, isNotNull);
    expect(
      transport,
      isA<ContentGuardAiProvider>(),
      reason: 'the real transport, not a stand-in',
    );
    expect(controller.aiGuardEnabled, isTrue);
    expect(controller.aiModelId, Pref.contentGuardAiModel);
    expect(controller.aiModelId, _model);

    // The provider carries what the settings said. These are configuration, not
    // secrets: the key is asserted only by absence (see the last test).
    final provider = transport! as ContentGuardAiProvider;
    expect(provider.endpoint, _endpoint);
    expect(provider.model, _model);
  });

  test('transport_is_reused_until_settings_change', () async {
    final controller = _bind('reuse');

    final first = controller.aiVerdictTransport;
    expect(first, isNotNull);
    expect(
      identical(controller.aiVerdictTransport, first),
      isTrue,
      reason: 'read several times per commit, so it must not rebuild',
    );

    // A new endpoint is a new destination: the cache holds the old one.
    await _setAiSettings(endpoint: 'https://ai-1c5b-2.invalid/v1/chat');
    final second = controller.aiVerdictTransport;
    expect(second, isNotNull);
    expect(identical(second, first), isFalse, reason: 'endpoint changed');

    // A new key is a new credential, even against the same endpoint.
    await _writeKey('sk-synthetic-1c5b-rotated');
    final third = controller.aiVerdictTransport;
    expect(identical(third, second), isFalse, reason: 'key rotated');

    // A new model is a new judging target.
    await _setAiSettings(
      endpoint: 'https://ai-1c5b-2.invalid/v1/chat',
      model: 'other-model',
    );
    expect(
      identical(controller.aiVerdictTransport, third),
      isFalse,
      reason: 'model changed',
    );

    // Clearing the key closes the gate again: the stale instance must not be
    // handed back just because one was built earlier.
    await _writeKey('');
    expect(controller.aiVerdictTransport, isNull);
    expect(controller.aiGuardEnabled, isFalse);
  });

  test('no_secret_in_any_exposed_string', () {
    final controller = _bind('secrets');
    final transport = controller.aiVerdictTransport;
    expect(transport, isNotNull);

    // The two objects a page could print by accident.
    for (final text in <String>[
      controller.toString(),
      transport!.toString(),
    ]) {
      expect(text, isNot(contains(_apiKey)), reason: text);
      expect(text, isNot(contains(_endpoint)), reason: text);
      expect(text, isNot(contains(_model)), reason: text);
    }

    // The wiring itself writes nothing: a log line here would put the endpoint
    // (and, on a bad day, the key) into app logs and crash reports.
    final source = File(
      'lib/pages/video/reply/controller.dart',
    ).readAsStringSync();
    expect(RegExp(r'\bprint\(').hasMatch(source), isFalse);
    expect(source, isNot(contains('debugPrint')));
    expect(source, isNot(contains('developer.log')));
  });
}
