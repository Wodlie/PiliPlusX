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
  bool allowNoKey = false,
}) async {
  await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, enabled);
  await GStorage.setting.put(SettingBoxKey.contentGuardAiEndpoint, endpoint);
  await GStorage.setting.put(SettingBoxKey.contentGuardAiModel, model);
  await GStorage.setting.put(
    SettingBoxKey.contentGuardAiAllowNoKey,
    allowNoKey,
  );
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

    // 4. The key. Configured target, nothing to authenticate with, and no
    // declaration that the endpoint needs none: the pre-P1-4 answer stands.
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

  test('a_backup_without_the_declaration_key_stays_closed', () async {
    // Acceptance 7, the reason the flag exists at all: `exportAllSettings`
    // carries the endpoint and the opt-in but never the key, so a backup
    // restored onto a new device can produce "enabled, endpoint set, no key".
    // That state was asleep before P1-4; it must still be asleep, which means
    // the absent key has to read as false rather than as "no auth needed".
    await GStorage.setting.delete(SettingBoxKey.contentGuardAiAllowNoKey);
    expect(Pref.contentGuardAiAllowNoKey, isFalse);

    await _writeKey('');
    final controller = _bind('old-backup');
    expect(
      controller.aiVerdictTransport,
      isNull,
      reason: 'old backup is inert',
    );
    expect(controller.aiGuardEnabled, isFalse);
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

  test('keyless_endpoint_needs_an_explicit_no_auth_declaration', () async {
    // The two answers of P1-4 at the factory: the declaration is the whole
    // difference between "unconfigured" and "usable without a credential".
    await _writeKey('');

    await _setAiSettings(allowNoKey: true);
    final declared = _bind('allow-no-key-on');
    final transport = declared.aiVerdictTransport;
    expect(transport, isNotNull, reason: 'declared keyless endpoint');
    expect(declared.aiGuardEnabled, isTrue);
    expect(
      (transport! as ContentGuardAiProvider).allowNoKey,
      isTrue,
      reason: 'the provider must carry the declaration it was built under',
    );

    // Flipping the declaration back off re-closes the gate on the same
    // controller: no stale keyless provider may survive the switch.
    await _setAiSettings(allowNoKey: false);
    final closed = _bind('allow-no-key-off');
    expect(closed.aiVerdictTransport, isNull);
    expect(closed.aiGuardEnabled, isFalse);
  });

  test('the_declaration_is_part_of_the_transport_cache_key', () async {
    // Same endpoint, same model, same key: only the declaration differs, so the
    // failure this case is about is an instance built under the other credential
    // strategy being handed back as if it carried the current one.
    //
    // The key has to be present for that switch to be observable at all. With an
    // empty key the gate closes the moment the declaration is off
    // (contentGuardAiCredentialReady('', allowNoKey: false) is false, so no
    // provider is ever built), which leaves allowNoKey a constant *true* on every
    // path that reaches the cache: the component could never differ, and a cache
    // key without it would be indistinguishable from one with it. A real key keeps
    // the gate open both ways, so both strategies build and the declaration is
    // readable on whichever instance comes back.
    final controller = _bind('cache-key');

    // The invariant of the case: whatever the cache answers, the declaration the
    // provider carries is the one the settings hold right now - never the one it
    // was first built under.
    ContentGuardAiProvider expectCurrentDeclaration(String reason) {
      final transport = controller.aiVerdictTransport;
      expect(transport, isNotNull, reason: reason);
      final provider = transport! as ContentGuardAiProvider;
      expect(
        provider.allowNoKey,
        Pref.contentGuardAiAllowNoKey,
        reason: '$reason: the returned provider declares a stale strategy',
      );
      return provider;
    }

    await _setAiSettings(allowNoKey: true);
    final first = expectCurrentDeclaration('declaration on');
    expect(
      identical(controller.aiVerdictTransport, first),
      isTrue,
      reason: 'read several times per commit, so it must not rebuild',
    );

    await _setAiSettings(allowNoKey: false);
    final second = expectCurrentDeclaration('declaration off');
    expect(
      identical(second, first),
      isFalse,
      reason: 'the instance built for the other declaration must not be reused',
    );

    await _setAiSettings(allowNoKey: true);
    final third = expectCurrentDeclaration('declaration back on');
    expect(
      identical(third, second),
      isFalse,
      reason: 'a cached instance still declares the strategy it was built for',
    );
  });

  group('endpoint safety boundary', () {
    test('public_plaintext_http_is_rejected', () {
      // The payload is a comment body: over public plaintext HTTP every judged
      // comment would travel in clear text.
      for (final String raw in <String>[
        'http://example.com/v1/chat/completions',
        'http://8.8.8.8/v1/chat/completions',
        'http://172.15.0.1/v1',
        'http://172.32.0.1/v1',
        'http://192.169.0.1/v1',
        'http://[fe00::1]/v1',
        'http://[fec0::1]/v1',
        'http://example.com.local.evil/v1',
        'http://localhost@evil.com/v1',
        'http://127.0.0.1.example.com/v1',
      ]) {
        expect(
          validateContentGuardAiEndpoint(raw),
          contentGuardAiPublicHttpMessage,
          reason: raw,
        );
        expect(isValidContentGuardAiEndpoint(raw), isFalse, reason: raw);
      }
    });

    test('loopback_and_private_plaintext_http_is_allowed', () {
      /// Every exact boundary required by the rule: loopback 127/8, RFC 1918,
      /// IPv6 loopback / unique-local / link-local, and `.local` names.
      for (final String raw in <String>[
        'http://localhost/v1/chat/completions',
        'http://LOCALHOST:11434/v1',
        'http://127.0.0.1:11434/v1',
        'http://127.42.0.9/v1',
        'http://10.1.2.3/v1',
        'http://172.16.0.1/v1',
        'http://172.31.255.254/v1',
        'http://192.168.1.20/v1',
        'http://[::1]:11434/v1',
        'http://[fc00::1]/v1',
        'http://[fdff::1]/v1',
        'http://[fe80::1]/v1',
        'http://[febf::1]/v1',
        'http://my-box.local/v1',
      ]) {
        expect(validateContentGuardAiEndpoint(raw), isNull, reason: raw);
        expect(isValidContentGuardAiEndpoint(raw), isTrue, reason: raw);
      }
    });

    test('https_is_allowed_for_any_host', () {
      for (final String raw in <String>[
        'https://example.com/v1/chat/completions',
        'https://8.8.8.8/v1',
        'https://localhost:11434/v1',
        'HTTPS://Example.COM/v1',
      ]) {
        expect(validateContentGuardAiEndpoint(raw), isNull, reason: raw);
        expect(isValidContentGuardAiEndpoint(raw), isTrue, reason: raw);
      }
    });

    test('non_http_schemes_are_rejected', () {
      for (final String raw in <String>[
        'ftp://localhost/v1',
        'ws://localhost:11434/v1',
        'file:///tmp/chat',
        'javascript:alert(1)',
      ]) {
        expect(
          validateContentGuardAiEndpoint(raw),
          contentGuardAiEndpointSchemeMessage,
          reason: raw,
        );
        expect(isValidContentGuardAiEndpoint(raw), isFalse, reason: raw);
      }
    });

    test('blank_and_malformed_values_are_rejected', () {
      expect(
        validateContentGuardAiEndpoint(''),
        contentGuardAiEndpointEmptyMessage,
      );
      expect(
        validateContentGuardAiEndpoint('   '),
        contentGuardAiEndpointEmptyMessage,
      );
      for (final String raw in <String>[
        'example.com/v1',
        'not a url',
        'http://',
        '://',
      ]) {
        expect(isValidContentGuardAiEndpoint(raw), isFalse, reason: raw);
      }
    });
  });

  test('public_plaintext_endpoint_closes_the_video_transport', () async {
    await _setAiSettings(
      endpoint: 'http://example.com/v1/chat/completions',
    );
    final controller = _bind('unsafe-public-http');
    expect(controller.aiVerdictTransport, isNull);
    expect(controller.aiGuardEnabled, isFalse);
  });

  test('private_plaintext_endpoint_builds_the_video_transport', () async {
    const String privateEndpoint = 'http://127.0.0.1:11434/v1/chat/completions';
    await _setAiSettings(endpoint: privateEndpoint);
    final controller = _bind('private-http');
    final transport = controller.aiVerdictTransport;
    expect(transport, isA<ContentGuardAiProvider>());
    expect(controller.aiGuardEnabled, isTrue);
    expect((transport! as ContentGuardAiProvider).endpoint, privateEndpoint);
  });

  group('credential gate and Authorization header', () {
    test('no_key_without_the_declaration_is_not_ready', () {
      // Acceptance 1, pinned as the default: keyless alone is not a strategy.
      expect(contentGuardAiCredentialReady(null), isFalse);
      expect(contentGuardAiCredentialReady(''), isFalse);
    });

    test('no_key_with_the_declaration_is_ready', () {
      // Acceptance 2.
      expect(contentGuardAiCredentialReady(null, allowNoKey: true), isTrue);
      expect(contentGuardAiCredentialReady('', allowNoKey: true), isTrue);
    });

    test('blank_is_not_a_key', () {
      // Acceptance 5: whitespace is the same answer as empty.
      expect(contentGuardAiCredentialReady('   '), isFalse);
      expect(contentGuardAiCredentialReady('\t\n'), isFalse);
      expect(contentGuardAiCredentialReady('   ', allowNoKey: true), isTrue);
    });

    test('a_key_is_ready_either_way', () {
      // Acceptance 3 and 4.
      expect(contentGuardAiCredentialReady(_apiKey), isTrue);
      expect(contentGuardAiCredentialReady(_apiKey, allowNoKey: true), isTrue);
    });

    test('a_key_is_sent_as_a_bearer_token', () {
      // Acceptance 3: unchanged, and explicit about the default declaration.
      final headers = contentGuardAiHeaders(apiKey: _apiKey, allowNoKey: false);
      expect(headers['authorization'], 'Bearer $_apiKey');
      expect(headers['accept'], 'text/event-stream');
      expect(headers['content-type'], 'application/json');
    });

    test('the_declaration_suppresses_the_header_even_with_a_stored_key', () {
      // The setting promises "开启后不发送 Authorization 头". A key left in the
      // box from an old cloud endpoint must not be forwarded to the new
      // unauthenticated endpoint merely because it is still non-empty.
      final headers = contentGuardAiHeaders(apiKey: _apiKey, allowNoKey: true);
      expect(headers.containsKey('authorization'), isFalse);
      expect(headers.length, 2, reason: 'only content-type and accept');
      expect(headers['accept'], 'text/event-stream');
      expect(headers['content-type'], 'application/json');
    });

    test('no_key_means_no_header_at_all', () {
      // Acceptance 2, the load-bearing half: not `Bearer ` with an empty
      // token, but no authorization key in the map.
      for (final key in <String?>[null, '', '   ', '\t\n']) {
        final headers = contentGuardAiHeaders(apiKey: key);
        expect(headers.containsKey('authorization'), isFalse, reason: '$key');
        expect(headers.length, 2, reason: 'only content-type and accept');
      }
    });

    test('whitespace_around_a_key_is_trimmed_out', () {
      final headers = contentGuardAiHeaders(apiKey: '  $_apiKey  ');
      expect(headers['authorization'], 'Bearer $_apiKey');
    });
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
