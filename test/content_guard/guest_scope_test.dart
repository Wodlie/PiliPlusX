import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope_adapter.dart';
import 'package:PiliPlus/services/content_guard/owner/content_guard_owner.dart';
import 'package:PiliPlus/services/content_guard/source/static_reply_source.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/durable_scope_bootstrap.dart';
import 'package:PiliPlus/services/content_guard/storage/durable_scope_migration.dart';
import 'package:PiliPlus/services/content_guard/violation/violation_repository.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/identity_core/identity_generators.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:cookie_jar/cookie_jar.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// The request scope an anonymous session of [buvid] would produce, mapped to
/// the fixed guest bucket exactly as the adapter does it.
AccountScope _guestScope({
  required String buvid,
  String cookieDigest = 'cookie-a',
  String deviceDigest = 'device-1',
}) {
  final request = AccountScope.fromIdentityMaterial(
    mid: 0,
    isLogin: false,
    accessKey: null,
    buvid: buvid,
    mobiApp: '',
    deviceDigest: deviceDigest,
    cookieDigest: cookieDigest,
  );
  return AccountScope.forLocalGuest(requestId: request.id);
}

/// The same two-step mapping the adapter performs, recomputed from the live
/// account: capture digests the request material, then the guest bucket is
/// applied. Kept here so the id comparison does not trust a helper of its own.
AccountScope _guestScopeOf(Account account) {
  final device = account.appRequestProfile.deviceProfile;
  final request = AccountScope.fromIdentityMaterial(
    mid: 0,
    isLogin: false,
    accessKey: null,
    buvid: account.buvid,
    mobiApp: '',
    deviceDigest: sha256
        .convert(
          utf8.encode(
            [device.brand, device.model, device.osver].join('\u0000'),
          ),
        )
        .toString(),
    cookieDigest: sha256
        .convert(utf8.encode(account.cookieJar.digestSource))
        .toString(),
  );
  return AccountScope.forLocalGuest(requestId: request.id);
}

LoginAccount _loginAccount({required int mid, required String buvid}) {
  final jar = DefaultCookieJar(ignoreExpires: true);
  final cookies = <Cookie>[
    Cookie('DedeUserID', '$mid')..setBiliDomain(),
    Cookie('bili_jct', 'csrf')..setBiliDomain(),
    Cookie('SESSDATA', 'sess')..setBiliDomain(),
  ];
  jar.domainCookies['bilibili.com'] = {
    '/': {
      for (final cookie in cookies) cookie.name: SerializableCookie(cookie),
    },
  };
  return LoginAccount.restored(
    jar,
    'ACCESS_KEY_$mid',
    'REFRESH_$mid',
    null,
    buvid,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_guest_scope_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('AccountScope guest bucket', () {
    test('local_guest_prefix_is_not_cgd1', () {
      expect(AccountScope.durableIdPrefix, 'cgd1_');
      expect(AccountScope.requestIdPrefix, 'cgs1_');
      expect(AccountScope.localGuestIdPrefix, 'cgl1_');
      expect(AccountScope.localGuestDurableId, 'cgl1_local_guest');

      // durable_scope_migration:321 filters on startsWith('cgd1_'), so the
      // guest bucket must never classify as an account namespace there.
      expect(
        AccountScope.localGuestDurableId.startsWith(
          AccountScope.durableIdPrefix,
        ),
        isFalse,
      );
      expect(
        AccountScope.localGuestIdPrefix.startsWith(
          AccountScope.durableIdPrefix,
        ),
        isFalse,
      );
      expect(
        AccountScope.localGuestDurableId.startsWith(
          AccountScope.localGuestIdPrefix,
        ),
        isTrue,
      );

      // The bucket is a storage-key segment, so it must also survive the key
      // builder's separator rule.
      expect(
        ContentGuardStorageKeys.entry(
          ContentGuardStorageKeys.violations,
          AccountScope.localGuestDurableId,
          'c1',
        ),
        'contentGuard.violations.cgl1_local_guest.c1',
      );
    });

    test('guest_durable_id_is_fixed_across_buvid_rotation', () {
      final first = _guestScope(
        buvid: 'XY11111111111AAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      );
      final second = _guestScope(
        buvid: 'XY22222222222BBBBBBBBBBBBBBBBBBBBBBBBBBBB',
        cookieDigest: 'cookie-b',
        deviceDigest: 'device-2',
      );

      expect(first.durableId, AccountScope.localGuestDurableId);
      expect(second.durableId, AccountScope.localGuestDurableId);
      expect(first.durableId, second.durableId);
      expect(first.sharesDurableNamespaceWith(second), isTrue);
      // The bucket never depends on the identity material at all.
      expect(
        AccountScope.forLocalGuest(requestId: 'cgs1_other').durableId,
        first.durableId,
      );
    });

    test('guest_request_id_still_rotates', () {
      final first = _guestScope(
        buvid: 'XY11111111111AAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      );
      final second = _guestScope(
        buvid: 'XY22222222222BBBBBBBBBBBBBBBBBBBBBBBBBBBB',
        cookieDigest: 'cookie-b',
      );

      expect(first.id, isNot(second.id));
      expect(first.id, startsWith(AccountScope.requestIdPrefix));
      // The frozen digest shape is unchanged: cgs1_ + 64 hex chars.
      expect(first.id, hasLength(69));
      // Equality is still request identity only, so two guests sharing one
      // durable bucket do not compare equal.
      expect(first == second, isFalse);
    });

    test('guest_is_not_stable_durable', () async {
      final guest = _guestScope(
        buvid: 'XY11111111111AAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      );

      expect(guest.isGuest, isTrue);
      expect(guest.durableId, startsWith(AccountScope.localGuestIdPrefix));
      expect(guest.hasStableDurableId, isFalse);

      // durable_scope_migration:206 must still early-return and must not move
      // anything: the guest bucket is not the migration destination.
      final store = InMemoryKeyValueStore({
        'contentGuard.violations.cgd1_deadbeef.2002': '{"payload":1}',
        'contentGuard.suggestions.${guest.id}.2002': '{"payload":1}',
      });
      final before = store.length;
      final report = await DurableScopeMigration(
        store,
        account: guest,
        trustedLegacyScopeIds: const <String>['cgd1_deadbeef'],
      ).run();

      expect(report.isApplicable, isFalse);
      expect(report.durableScopeId, AccountScope.localGuestDurableId);
      expect(report.legacyScopeIds, isEmpty);
      expect(report.inserted, isEmpty);
      expect(report.merged, isEmpty);
      expect(report.deletedSourceKeys, 0);
      expect(store.length, before);

      // durable_scope_bootstrap:162 defers the same way.
      final pass = await DurableScopeBootstrap.ensureMigrated(
        store: InMemoryKeyValueStore(),
        account: guest,
      );
      expect(pass, isNull);
    });

    test('logged_in_scope_unchanged', () {
      AccountScope login(String buvid) => AccountScope.fromIdentityMaterial(
        mid: 42,
        isLogin: true,
        accessKey: 'key-a',
        buvid: buvid,
        mobiApp: 'android',
        deviceDigest: 'device-1',
        cookieDigest: 'cookie-a',
      );

      final a = login('XY11111111111AAAAAAAAAAAAAAAAAAAAAAAAAAAA');
      final b = login('XY22222222222BBBBBBBBBBBBBBBBBBBBBBBBBBBB');
      final expected = AccountScope.durableIdOfMid(42);

      expect(a.isGuest, isFalse);
      expect(a.durableId, expected);
      expect(a.durableId, startsWith(AccountScope.durableIdPrefix));
      expect(a.hasStableDurableId, isTrue);
      expect(a.id, isNot(b.id));
      expect(a.durableId, b.durableId);
    });

    test('hand_built_const_scope_unchanged', () {
      const guest = AccountScope(id: 'cgs1_handbuilt', isGuest: true);
      const loggedIn = AccountScope(id: 'cgs1_handbuilt_login', isGuest: false);

      expect(guest.durableId, guest.id);
      expect(guest.hasStableDurableId, isFalse);
      expect(loggedIn.durableId, loggedIn.id);
      expect(loggedIn.hasStableDurableId, isFalse);
    });
  });

  group('scopeOf', () {
    test('anonymous_account_gets_local_guest_scope', () {
      final anonymous = AnonymousAccount();
      // No await between these two: the live cookie/buvid state must be the
      // same one both calls read.
      final viaAdapter = scopeOf(anonymous);
      final expected = _guestScopeOf(anonymous);

      expect(viaAdapter.isGuest, isTrue);
      expect(viaAdapter.id, expected.id);
      expect(viaAdapter.durableId, AccountScope.localGuestDurableId);
      expect(viaAdapter.hasStableDurableId, isFalse);
      expect(viaAdapter.id, startsWith(AccountScope.requestIdPrefix));
      // durableScopeIdOf is untouched: a guest still names no durable owner.
      expect(durableScopeIdOf(anonymous), isNull);
    });

    test('logged_in_account_durable_scope_unchanged', () {
      final buvid = IdentityCoreGenerators.deriveBuvidFromSeed(
        'guest-scope-4242',
      );
      final account = _loginAccount(mid: 4242, buvid: buvid);
      final scope = scopeOf(account);

      expect(scope.isGuest, isFalse);
      expect(scope.hasStableDurableId, isTrue);
      expect(scope.durableId, startsWith(AccountScope.durableIdPrefix));
      expect(scope.durableId, AccountScope.durableIdOfMid(4242));
      expect(durableScopeIdOf(account), AccountScope.durableIdOfMid(4242));
    });
  });

  group('ContentGuardOwner rebuild', () {
    test('owner_accepts_guest_scope', () async {
      final account = AccountScope.forLocalGuest(requestId: 'cgs1_ownerprobe');
      final store = InMemoryKeyValueStore();
      final source = StaticReplySource(lookup: (content) => null);
      final owner = ContentGuardOwner();
      addTearDown(owner.close);

      final lease = await owner.rebuild(
        ContentGuardOwnerConfig(
          store: store,
          account: account,
          source: source,
          rules: source.createRules(),
          featureEnabled: true,
          suggestionsEnabled: false,
        ),
      );

      expect(lease, isNotNull);
      final bound = lease!;
      expect(bound.isCurrent, isTrue);
      expect(bound.service.account, account);
      expect(
        bound.service.account.durableId,
        AccountScope.localGuestDurableId,
      );
      // Not stable, so the durable pass stayed out of the box entirely.
      expect(bound.service.durableScopeReport, isNull);
      expect(store.length, 0);
    });

    test('owner_still_refuses_when_the_feature_is_off', () async {
      final account = AccountScope.forLocalGuest(
        requestId: 'cgs1_ownerprobe_off',
      );
      final store = InMemoryKeyValueStore();
      final source = StaticReplySource(lookup: (content) => null);
      final owner = ContentGuardOwner();
      addTearDown(owner.close);

      final lease = await owner.rebuild(
        ContentGuardOwnerConfig(
          store: store,
          account: account,
          source: source,
          rules: source.createRules(),
          featureEnabled: false,
          suggestionsEnabled: false,
        ),
      );

      expect(lease, isNull);
      expect(owner.current, isNull);
      expect(store.length, 0);
    });
  });
}
