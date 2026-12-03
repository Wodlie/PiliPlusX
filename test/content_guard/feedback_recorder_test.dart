import 'dart:convert';

import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/services/content_guard/storage/storage_id_codec.dart';
import 'package:flutter_test/flutter_test.dart';

/// Map-backed [KeyValueStore] that counts writes and deletes.
///
/// The counters are what makes "record did not touch the store" testable: a
/// duplicate click has to be observable as an absence of writes, not merely as
/// an unchanged value.
final class _CountingStore implements KeyValueStore {
  _CountingStore([Map<String, Object?>? initial]) {
    if (initial != null) {
      values.addAll(initial);
    }
  }

  final Map<String, Object?> values = <String, Object?>{};
  int puts = 0;
  int deletes = 0;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    puts++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    deletes++;
    values.remove(key);
  }

  @override
  Iterable<String> keys() => values.keys.toList(growable: false);

  @override
  bool containsKey(String key) => values.containsKey(key);
}

/// A logged-in account, built from a mid alone so no credential material exists
/// anywhere in the fixture.
AccountScope _accountOf(int mid) =>
    AccountScope(
      // Only `durableId` matters to the recorder; the request id is set to the
      // same digest so the fixture holds no credential-shaped material at all.
      id: AccountScope.durableIdOfMid(mid)!,
      isGuest: false,
      durableId: AccountScope.durableIdOfMid(mid),
    );

final AccountScope _accountA = _accountOf(1001);
final AccountScope _accountB = _accountOf(2002);

FeedbackEvent _event({
  required AccountScope account,
  FeedbackTarget target = FeedbackTarget.comment,
  String targetId = '100',
  FeedbackKind kind = FeedbackKind.dislike,
  required int occurredAtMs,
  String? targetText,
  String? parentText,
  String? videoTitle,
  String? reasonType,
  String? reasonDesc,
}) => FeedbackEvent(
  accountScopeId: account.durableId,
  target: target,
  targetId: targetId,
  kind: kind,
  occurredAtMs: occurredAtMs,
  targetText: targetText,
  parentText: parentText,
  videoTitle: videoTitle,
  reasonType: reasonType,
  reasonDesc: reasonDesc,
);

FeedbackRecorder _recorder(
  KeyValueStore store, {
  AccountScope? account,
  int maxEventsPerScope = FeedbackRecorder.defaultMaxEventsPerScope,
  int Function()? nowMs,
}) => FeedbackRecorder(
  store: store,
  account: account ?? _accountA,
  maxEventsPerScope: maxEventsPerScope,
  nowMs: nowMs ?? () => 1700000000000,
);

/// Decodes one stored key segment back to its `(targetKind, targetId)` pair.
///
/// Fails the test instead of returning null: an undecodable segment means the
/// key's spelling lost information the layer owned.
(String, String) _decodeSegment(String segment) {
  final pair = StorageIdCodec.decodePair(segment);
  if (pair == null) {
    throw StateError('segment "$segment" did not decode as a pair');
  }
  return pair;
}

/// The storage key a recorder of [account] uses for one target, obtained from
/// the recorder itself so a test never re-spells a key the layer owns.
String _keyOf(
  AccountScope account,
  FeedbackTarget target,
  String targetId,
) => _recorder(_CountingStore(), account: account).keyOf(target, targetId);

/// The single stored record for one target, decoded.
FeedbackEvent? _storedEvent(
  KeyValueStore store,
  AccountScope account, {
  FeedbackTarget target = FeedbackTarget.comment,
  String targetId = '100',
}) => FeedbackEvent.fromJson(store.get(_keyOf(account, target, targetId)));

void main() {
  group('FeedbackKind strength and polarity', () {
    test('weights are positive and ordered, polarity is a separate axis', () {
      expect(FeedbackKind.report.weight, 4);
      expect(FeedbackKind.block.weight, 3);
      expect(FeedbackKind.dislike.weight, 2);
      expect(FeedbackKind.like.weight, 1);

      for (final kind in FeedbackKind.values) {
        expect(kind.weight, greaterThan(0));
      }

      expect(FeedbackKind.report.isNegative, isTrue);
      expect(FeedbackKind.block.isNegative, isTrue);
      expect(FeedbackKind.dislike.isNegative, isTrue);
      expect(FeedbackKind.like.isNegative, isFalse);

      // The three negatives must be strictly stronger than the one positive,
      // and every negative must outrank the positive.
      expect(
        FeedbackKind.report.weight,
        greaterThan(FeedbackKind.block.weight),
      );
      expect(FeedbackKind.block.weight, greaterThan(FeedbackKind.dislike.weight));
      expect(FeedbackKind.dislike.weight, greaterThan(FeedbackKind.like.weight));
    });
  });

  group('FeedbackEvent', () {
    test('event_json_roundtrip', () {
      final event = _event(
        account: _accountA,
        kind: FeedbackKind.report,
        targetId: 'rpid-42',
        occurredAtMs: 1700000000123,
        targetText: '这条评论太冲了',
        parentText: '父评上下文',
        videoTitle: '视频标题',
        reasonType: 'spam',
        reasonDesc: '本地保存的举报说明',
      );

      final encoded = jsonEncode(event.toJson());
      final decoded = FeedbackEvent.fromJson(encoded);

      expect(decoded, isNotNull);
      expect(decoded, event);
      expect(decoded!.kind, FeedbackKind.report);
      expect(decoded.targetText, '这条评论太冲了');
      expect(decoded.reasonDesc, '本地保存的举报说明');
    });

    test('text fields are truncated by rune, never inside a surrogate pair', () {
      // Each emoji here is one rune but two UTF-16 units.
      final body = '😀' * (FeedbackEvent.targetTextMaxLength + 50);
      final event = _event(
        account: _accountA,
        targetText: body,
        occurredAtMs: 1,
      );
      expect(event.targetText!.runes.length, FeedbackEvent.targetTextMaxLength);
      expect(event.targetText!.length, FeedbackEvent.targetTextMaxLength * 2);
      // The cut landed on a rune boundary: every high surrogate is followed by
      // its low half, so no lone surrogate reached the stored text.
      final units = event.targetText!.codeUnits;
      for (var index = 0; index < units.length; index += 2) {
        expect(units[index], inInclusiveRange(0xD800, 0xDBFF));
        expect(units[index + 1], inInclusiveRange(0xDC00, 0xDFFF));
      }
    });

    test('a reason on a non-report kind is refused', () {
      expect(
        () => _event(
          account: _accountA,
          kind: FeedbackKind.like,
          reasonType: 'spam',
          occurredAtMs: 1,
        ),
        throwsArgumentError,
      );
      expect(
        () => _event(
          account: _accountA,
          kind: FeedbackKind.dislike,
          reasonDesc: '不该挂在这儿',
          occurredAtMs: 1,
        ),
        throwsArgumentError,
      );
    });

    test('blank scope and blank target id are refused', () {
      expect(
        () => _event(account: _accountA, targetId: '   ', occurredAtMs: 1),
        throwsArgumentError,
      );
      expect(
        () => FeedbackEvent(
          accountScopeId: '  ',
          target: FeedbackTarget.comment,
          targetId: '1',
          kind: FeedbackKind.dislike,
          occurredAtMs: 1,
        ),
        throwsArgumentError,
      );
    });

    test('toString_hides_user_text', () {
      final event = _event(
        account: _accountA,
        kind: FeedbackKind.report,
        occurredAtMs: 1700000000000,
        targetText: '不可出现在日志里的评论正文',
        parentText: '不可出现在日志里的父评',
        reasonDesc: '不可出现在日志里的举报说明',
      );
      final text = event.toString();

      expect(text, isNot(contains('不可出现在日志里的评论正文')));
      expect(text, isNot(contains('不可出现在日志里的父评')));
      expect(text, isNot(contains('不可出现在日志里的举报说明')));
      // Presence, kind and target are still reported.
      expect(text, contains('kind: report'));
      expect(text, contains('target: comment'));
      expect(text, contains('hasTargetText: true'));
      expect(text, contains('hasParentText: true'));
      expect(text, contains('hasReason: true'));
    });

    test('fromJson returns null instead of throwing on bad input', () {
      expect(FeedbackEvent.fromJson(null), isNull);
      expect(FeedbackEvent.fromJson('not json'), isNull);
      expect(FeedbackEvent.fromJson('[]'), isNull);
      expect(FeedbackEvent.fromJson(<String, Object?>{'kind': 1}), isNull);
      expect(
        FeedbackEvent.fromJson(<String, Object?>{
          'schemaVersion': 1,
          'accountScopeId': 'cgd1_x',
          'target': 'comment',
          'targetId': '1',
          'kind': 'unknownKind',
          'occurredAtMs': 1,
        }),
        isNull,
      );
    });
  });

  group('key spelling', () {
    // The key's segment belongs to StorageIdCodec; these two tests pin the
    // properties that make one spelling sufficient — it decodes back to the
    // pair it was built from, and no two targets collapse onto one key.

    test('key_roundtrips_through_the_shared_codec', () async {
      // The pair boundary has to survive the trip: a key whose segment cannot
      // be decoded back is a key whose spelling hides information the layer
      // already owns. `decodePair` returning null is how a private, lossy
      // escape fails this test.
      const ids = <String>['rpid.1.2', 'rpid-1-2'];
      final store = _CountingStore();
      final recorder = _recorder(store);

      for (var index = 0; index < ids.length; index++) {
        await recorder.record(
          _event(
            account: _accountA,
            targetId: ids[index],
            occurredAtMs: index + 1,
          ),
        );
      }

      final segments = <String>[];
      for (final key in store.keys()) {
        final segment = ContentGuardStorageKeys.idOf(
          ContentGuardStorageKeys.feedback,
          _accountA.durableId,
          key,
        );
        expect(segment, isNotNull);
        segments.add(segment!);
      }
      expect(segments, hasLength(2));

      final decoded = <String>[];
      for (final segment in segments) {
        final pair = _decodeSegment(segment);
        expect(pair.$1, FeedbackTarget.comment.name);
        decoded.add(pair.$2);
      }
      // Both original ids come back byte for byte, including the dotted one.
      expect(decoded..sort(), ids.toList()..sort());
    });

    test('no_two_targets_share_a_key', () async {
      // `a.b` and `a%2Eb` collide under any escape that forgets to escape the
      // escape character itself: both would spell the same segment. Distinct
      // targets must never do that.
      const ids = <String>['a.b', 'a%2Eb', 'a%2E'];
      final store = _CountingStore();
      final recorder = _recorder(store);

      final keys = <String>{};
      for (final id in ids) {
        keys.add(recorder.keyOf(FeedbackTarget.comment, id));
      }
      expect(keys.length, ids.length);

      for (var index = 0; index < ids.length; index++) {
        await recorder.record(
          _event(
            account: _accountA,
            targetId: ids[index],
            occurredAtMs: index + 1,
          ),
        );
      }
      expect(store.values.length, ids.length);
      final stored = recorder.events().map((event) => event.targetId).toList()
        ..sort();
      expect(stored, ids.toList()..sort());
    });
  });

  group('FeedbackRecorder outcomes', () {
    test('duplicate_record_is_unchanged_and_writes_nothing', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      final first = await recorder.record(
        _event(account: _accountA, occurredAtMs: 1),
      );
      expect(first, FeedbackOutcome.inserted);
      final putsAfterFirst = store.puts;

      final outcome = await recorder.record(
        _event(
          account: _accountA,
          occurredAtMs: 99,
          targetText: '完全相同的重复点击',
        ),
      );

      expect(outcome, FeedbackOutcome.unchanged);
      expect(store.puts, putsAfterFirst);
      expect(store.deletes, 0);
      // The stored record still carries the first press's timestamp.
      expect(_storedEvent(store, _accountA)!.occurredAtMs, 1);
    });

    test('dislike_then_report_upgrades', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      expect(
        await recorder.record(_event(account: _accountA, occurredAtMs: 1)),
        FeedbackOutcome.inserted,
      );
      final before = _storedEvent(store, _accountA)!;
      expect(before.kind, FeedbackKind.dislike);

      final outcome = await recorder.record(
        _event(
          account: _accountA,
          kind: FeedbackKind.report,
          occurredAtMs: 2,
          reasonType: 'spam',
          reasonDesc: '举报说明仅本地保存',
        ),
      );

      expect(outcome, FeedbackOutcome.upgraded);
      final after = _storedEvent(store, _accountA)!;
      expect(after.kind, FeedbackKind.report);
      expect(after.kind.weight, greaterThan(before.kind.weight));
      expect(after.reasonDesc, '举报说明仅本地保存');
    });

    test('report_then_dislike_does_not_downgrade', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      await recorder.record(
        _event(
          account: _accountA,
          kind: FeedbackKind.report,
          occurredAtMs: 1,
          reasonType: 'spam',
        ),
      );
      final writesBefore = store.puts;

      final outcome = await recorder.record(
        _event(account: _accountA, occurredAtMs: 2),
      );

      expect(outcome, FeedbackOutcome.downgraded);
      expect(store.puts, writesBefore);
      final stored = _storedEvent(store, _accountA)!;
      expect(stored.kind, FeedbackKind.report);
      expect(stored.reasonType, 'spam');
    });

    test('like_then_dislike_replaces', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      await recorder.record(
        _event(account: _accountA, kind: FeedbackKind.like, occurredAtMs: 1),
      );
      expect(_storedEvent(store, _accountA)!.kind, FeedbackKind.like);

      final outcome = await recorder.record(
        _event(account: _accountA, occurredAtMs: 2),
      );

      expect(outcome, FeedbackOutcome.replaced);
      expect(_storedEvent(store, _accountA)!.kind, FeedbackKind.dislike);
    });

    test('dislike_then_like_replaces_in_the_other_direction', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      await recorder.record(_event(account: _accountA, occurredAtMs: 1));
      final outcome = await recorder.record(
        _event(account: _accountA, kind: FeedbackKind.like, occurredAtMs: 2),
      );

      expect(outcome, FeedbackOutcome.replaced);
      expect(_storedEvent(store, _accountA)!.kind, FeedbackKind.like);
    });

    test('record_is_idempotent_per_target_but_separate_per_target', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      await recorder.record(
        _event(account: _accountA, targetId: '1', occurredAtMs: 1),
      );
      await recorder.record(
        _event(
          account: _accountA,
          target: FeedbackTarget.author,
          targetId: '1',
          occurredAtMs: 2,
        ),
      );
      await recorder.record(
        _event(account: _accountA, targetId: '2', occurredAtMs: 3),
      );

      // A comment and an author with the same id are two different targets.
      expect(recorder.events().length, 3);
      expect(store.values.length, 3);
    });
  });

  group('revoke', () {
    test('revoke_ignores_kind_mismatch', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      await recorder.record(_event(account: _accountA, occurredAtMs: 1));

      final deleted = await recorder.revoke(
        target: FeedbackTarget.comment,
        targetId: '100',
        kind: FeedbackKind.like,
      );

      expect(deleted, isFalse);
      expect(store.deletes, 0);
      expect(_storedEvent(store, _accountA), isNotNull);
      expect(_storedEvent(store, _accountA)!.kind, FeedbackKind.dislike);
    });

    test('revoke deletes the record when the kind matches', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      await recorder.record(_event(account: _accountA, occurredAtMs: 1));

      expect(
        await recorder.revoke(
          target: FeedbackTarget.comment,
          targetId: '100',
          kind: FeedbackKind.dislike,
        ),
        isTrue,
      );
      expect(_storedEvent(store, _accountA), isNull);
      expect(recorder.events(), isEmpty);
    });

    test('revoke of an absent record is false and writes nothing', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);

      expect(
        await recorder.revoke(
          target: FeedbackTarget.author,
          targetId: '777',
          kind: FeedbackKind.block,
        ),
        isFalse,
      );
      expect(store.deletes, 0);
    });
  });

  group('capacity', () {
    test('capacity_evicts_oldest', () async {
      final store = _CountingStore();
      final recorder = _recorder(store, maxEventsPerScope: 5);

      for (var index = 1; index <= 8; index++) {
        await recorder.record(
          _event(
            account: _accountA,
            targetId: 'target-$index',
            occurredAtMs: index,
          ),
        );
      }

      final events = recorder.events();
      expect(events.length, 5);
      // The three oldest (occurredAtMs 1, 2, 3) are the ones dropped.
      expect(
        events.map((event) => event.occurredAtMs).toList(),
        <int>[4, 5, 6, 7, 8],
      );
      expect(
        events.map((event) => event.targetId).toList(),
        <String>['target-4', 'target-5', 'target-6', 'target-7', 'target-8'],
      );
      // The store keeps exactly the surviving records: evicted keys are gone.
      expect(store.values.length, 5);
      expect(store.containsKey(_keyOf(_accountA, FeedbackTarget.comment, 'target-1')), isFalse);
      expect(store.containsKey(_keyOf(_accountA, FeedbackTarget.comment, 'target-4')), isTrue);
    });

    test('capacity counts undecodable rows too', () async {
      // A corrupt row still occupies the store; counting only readable records
      // would let them pile up past the cap forever.
      final store = _CountingStore(<String, Object?>{
        _keyOf(_accountA, FeedbackTarget.comment, 'garbage'): 'not json {',
      });
      final recorder = _recorder(store, maxEventsPerScope: 2);

      await recorder.record(
        _event(account: _accountA, targetId: 'a', occurredAtMs: 1),
      );
      await recorder.record(
        _event(account: _accountA, targetId: 'b', occurredAtMs: 2),
      );

      expect(store.values.length, 2);
      expect(
        store.containsKey(_keyOf(_accountA, FeedbackTarget.comment, 'garbage')),
        isFalse,
      );
      expect(recorder.events().map((event) => event.targetId).toList(), <String>[
        'a',
        'b',
      ]);
    });

    test('capacity ignores write order when timestamps say otherwise', () async {
      final store = _CountingStore();
      final recorder = _recorder(store, maxEventsPerScope: 2);

      // The freshest reaction is written first: eviction follows the user's
      // event time, not the order the layer happened to see the writes.
      await recorder.record(
        _event(account: _accountA, targetId: 'newest', occurredAtMs: 30),
      );
      await recorder.record(
        _event(account: _accountA, targetId: 'oldest', occurredAtMs: 10),
      );
      await recorder.record(
        _event(account: _accountA, targetId: 'middle', occurredAtMs: 20),
      );

      expect(
        recorder.events().map((event) => event.targetId).toList(),
        <String>['middle', 'newest'],
      );
    });
  });

  group('scope isolation and corrupt data', () {
    test('foreign_scope_is_rejected', () {
      final store = _CountingStore();
      final recorder = _recorder(store);

      expect(
        () => recorder.record(_event(account: _accountB, occurredAtMs: 1)),
        throwsArgumentError,
      );
      // Nothing was written before the refusal.
      expect(store.puts, 0);
      expect(store.values, isEmpty);
    });

    test('two accounts never share a namespace', () async {
      final store = _CountingStore();
      final recorderA = _recorder(store);
      final recorderB = _recorder(store, account: _accountB);

      await recorderA.record(
        _event(account: _accountA, kind: FeedbackKind.dislike, occurredAtMs: 1),
      );
      await recorderB.record(
        _event(account: _accountB, kind: FeedbackKind.like, occurredAtMs: 2),
      );

      expect(recorderA.events().single.kind, FeedbackKind.dislike);
      expect(recorderB.events().single.kind, FeedbackKind.like);
      expect(store.values.length, 2);
    });

    test('bad_json_is_skipped', () {
      final good = _event(account: _accountA, targetId: 'good', occurredAtMs: 5);
      final store = _CountingStore(<String, Object?>{
        _keyOf(_accountA, FeedbackTarget.comment, 'good'): jsonEncode(good.toJson()),
        _keyOf(_accountA, FeedbackTarget.comment, 'garbage'): 'not json {',
        _keyOf(_accountA, FeedbackTarget.comment, 'list'): '[1,2,3]',
        _keyOf(_accountA, FeedbackTarget.comment, 'wrongtype'): jsonEncode(
          <String, Object?>{'accountScopeId': 1, 'target': 'comment'},
        ),
        // Another account's record must be invisible here, not skipped.
        _keyOf(_accountB, FeedbackTarget.comment, 'foreign'): jsonEncode(good.toJson()),
        // Another domain with the same shape must be invisible too.
        ContentGuardStorageKeys.entry(
          ContentGuardStorageKeys.decisions,
          _accountA.durableId,
          'decoy',
        ): 'x',
      });
      final recorder = _recorder(store);

      final events = recorder.events();

      expect(events, hasLength(1));
      expect(events.single.targetId, 'good');
    });

    test('a dotted target id cannot forge a key path', () async {
      // The dot is the key separator, so a platform id containing one must not
      // be able to expand the key path — and the segment must still decode back
      // to the exact id, not to some rewritten form.
      final store = _CountingStore();
      final recorder = _recorder(store);
      const ids = <String>['rpid.1.2', 'rpid-1-2'];

      for (var index = 0; index < ids.length; index++) {
        await recorder.record(
          _event(account: _accountA, targetId: ids[index], occurredAtMs: index),
        );
      }

      expect(store.values.length, 2);
      expect(recorder.events(), hasLength(2));
      // Each key sits exactly one segment below the scope prefix, holds no raw
      // separator, and that single segment decodes back to its own id.
      final recovered = <String>{};
      for (final key in store.keys()) {
        final segment = ContentGuardStorageKeys.idOf(
          ContentGuardStorageKeys.feedback,
          _accountA.durableId,
          key,
        );
        expect(segment, isNotNull);
        expect(segment, isNot(contains(ContentGuardStorageKeys.separator)));
        final pair = _decodeSegment(segment!);
        expect(pair.$1, FeedbackTarget.comment.name);
        recovered.add(pair.$2);
      }
      expect(recovered.toList()..sort(), ids.toList()..sort());
    });

    test('a record carrying another scope under this key is skipped', () {
      final foreign = _event(account: _accountB, occurredAtMs: 1);
      final store = _CountingStore(<String, Object?>{
        _keyOf(_accountA, FeedbackTarget.comment, '100'): jsonEncode(
          foreign.toJson(),
        ),
      });
      final recorder = _recorder(store);

      expect(recorder.events(), isEmpty);
    });

    test('corrupt record is replaced by the next record for that target', () async {
      final key = _keyOf(_accountA, FeedbackTarget.comment, '100');
      final store = _CountingStore(<String, Object?>{key: 'not json {'});
      final recorder = _recorder(store);

      expect(
        await recorder.record(_event(account: _accountA, occurredAtMs: 7)),
        FeedbackOutcome.inserted,
      );
      expect(_storedEvent(store, _accountA)!.kind, FeedbackKind.dislike);
    });

    test('clear only removes this scope and this domain', () async {
      final store = _CountingStore();
      final recorder = _recorder(store);
      final other = _recorder(store, account: _accountB);

      await recorder.record(
        _event(account: _accountA, targetId: '1', occurredAtMs: 1),
      );
      await recorder.record(
        _event(account: _accountA, targetId: '2', occurredAtMs: 2),
      );
      await other.record(
        _event(account: _accountB, targetId: '3', occurredAtMs: 3),
      );
      store.values[ContentGuardStorageKeys.entry(
        ContentGuardStorageKeys.suggestions,
        _accountA.durableId,
        's1',
      )] = 'suggestion';

      await recorder.clear();

      expect(store.values.length, 2);
      expect(recorder.events(), isEmpty);
      expect(other.events(), hasLength(1));
      expect(store.containsKey(_keyOf(_accountB, FeedbackTarget.comment, '3')), isTrue);
    });
  });

  group('clock injection', () {
    test('the recorder reads its injected clock and never the system clock', () {
      final store = _CountingStore();
      var ticks = 0;
      final recorder = _recorder(store, nowMs: () => 1700000000000 + (ticks++));

      expect(recorder.nowMs(), 1700000000000);
      expect(recorder.nowMs(), 1700000000001);
      // The event's own timestamp is the caller's; nothing here rewrites it.
      expect(recorder.accountScopeId, _accountA.durableId);
    });
  });
}
