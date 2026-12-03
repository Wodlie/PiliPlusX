import 'package:PiliPlus/pages/common/reply/reply_guard_feedback.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/feedback/reply_feedback_sink.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_test/flutter_test.dart';

/// Map-backed [KeyValueStore] that counts writes and deletes.
///
/// The counters are what makes "nothing was written" testable: a de-duplicated
/// tap or a refused foreign scope has to be observable as an absence of writes,
/// not merely as an unchanged value.
final class _CountingStore implements KeyValueStore {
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

/// A store whose reads explode.
///
/// Stands in for the recorder failing at its own seam: the sink is handed a
/// recorder that is real, so the only thing broken is the storage call the
/// recorder makes underneath it.
final class _ThrowingStore implements KeyValueStore {
  @override
  Object? get(String key) => throw StateError('store read failed');

  @override
  Future<void> put(String key, Object? value) async =>
      throw StateError('store write failed');

  @override
  Future<void> delete(String key) async => throw StateError('store failed');

  @override
  Iterable<String> keys() => const <String>[];

  @override
  bool containsKey(String key) => throw StateError('store failed');
}

AccountScope _accountOf(int mid) {
  final id = AccountScope.durableIdOfMid(mid)!;
  return AccountScope(id: id, isGuest: false, durableId: id);
}

final AccountScope _accountA = _accountOf(1001);
final AccountScope _accountB = _accountOf(2002);

const String _commentId = 'rpid-42';
const String _authorId = '9001';
const int _now = 1700000000000;

void main() {
  late _CountingStore store;
  late FeedbackRecorder recorder;
  late ReplyFeedbackSink sink;

  setUp(() {
    store = _CountingStore();
    recorder = FeedbackRecorder(
      store: store,
      account: _accountA,
      nowMs: () => _now,
    );
    sink = ReplyFeedbackSink(
      recorder: recorder,
      scope: _accountA,
      nowMs: () => _now,
    );
  });

  FeedbackEvent? stored() {
    final events = recorder.events();
    return events.isEmpty ? null : events.first;
  }

  test('like_records_a_like', () async {
    final outcome = await sink.onLikeToggled(
      unliking: false,
      commentId: _commentId,
      authorId: '9',
      commentText: 'hello',
      videoTitle: 'a video',
    );
    expect(outcome, FeedbackOutcome.inserted);
    final event = stored()!;
    expect(event.kind, FeedbackKind.like);
    expect(event.target, FeedbackTarget.comment);
    expect(event.targetId, _commentId);
    expect(event.accountScopeId, _accountA.durableId);
    expect(event.occurredAtMs, _now);
    expect(event.targetText, 'hello');
    expect(event.videoTitle, 'a video');
  });

  test('unlike_revokes_the_like', () async {
    await sink.onLikeToggled(
      unliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    expect(store.values, hasLength(1));

    final outcome = await sink.onLikeToggled(
      unliking: true,
      commentId: _commentId,
      authorId: '9',
    );
    expect(outcome, isNull);
    expect(store.values, isEmpty);
    expect(recorder.events(), isEmpty);
  });

  test('dislike_records_a_dislike', () async {
    final outcome = await sink.onDislikeToggled(
      undisliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    expect(outcome, FeedbackOutcome.inserted);
    expect(stored()!.kind, FeedbackKind.dislike);
  });

  test('undislike_revokes_the_dislike', () async {
    await sink.onDislikeToggled(
      undisliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    final outcome = await sink.onDislikeToggled(
      undisliking: true,
      commentId: _commentId,
      authorId: '9',
    );
    expect(outcome, isNull);
    expect(store.values, isEmpty);
  });

  test('a_like_does_not_erase_a_dislike_only_replaces_it', () async {
    await sink.onDislikeToggled(
      undisliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    final outcome = await sink.onLikeToggled(
      unliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    expect(outcome, FeedbackOutcome.replaced);
    expect(stored()!.kind, FeedbackKind.like);
  });

  test('duplicate_like_is_unchanged_and_writes_nothing', () async {
    await sink.onLikeToggled(
      unliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    final putsAfterFirst = store.puts;

    final outcome = await sink.onLikeToggled(
      unliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    expect(outcome, FeedbackOutcome.unchanged);
    expect(store.puts, putsAfterFirst);
    expect(stored()!.occurredAtMs, _now);
  });

  test('foreign_scope_writes_nothing', () async {
    final foreign = ReplyFeedbackSink(
      recorder: recorder,
      scope: _accountB,
      nowMs: () => _now,
    );

    final like = await foreign.onLikeToggled(
      unliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    final dislike = await foreign.onDislikeToggled(
      undisliking: false,
      commentId: _commentId,
      authorId: '9',
    );
    final revoke = await foreign.onLikeToggled(
      unliking: true,
      commentId: _commentId,
      authorId: '9',
    );

    expect(like, isNull);
    expect(dislike, isNull);
    expect(revoke, isNull);
    expect(store.puts, 0);
    expect(store.deletes, 0);
    expect(store.values, isEmpty);
  });

  test('sink_swallows_recorder_failures', () async {
    final failing = ReplyFeedbackSink(
      recorder: FeedbackRecorder(
        store: _ThrowingStore(),
        account: _accountA,
        nowMs: () => _now,
      ),
      scope: _accountA,
      nowMs: () => _now,
    );

    expect(
      await failing.onLikeToggled(
        unliking: false,
        commentId: _commentId,
        authorId: '9',
      ),
      isNull,
    );
    expect(
      await failing.onDislikeToggled(
        undisliking: false,
        commentId: _commentId,
        authorId: '9',
      ),
      isNull,
    );
    expect(
      await failing.onLikeToggled(
        unliking: true,
        commentId: _commentId,
        authorId: '9',
      ),
      isNull,
    );
  });

  test('author_block_records_an_author_event', () async {
    final outcome = await sink.onAuthorBlocked(
      authorId: _authorId,
      commentText: 'their reply',
      videoTitle: 'a video',
    );

    expect(outcome, FeedbackOutcome.inserted);
    final event = stored()!;
    expect(event.kind, FeedbackKind.block);
    // The person, not the comment they happened to write: one row per author.
    expect(event.target, FeedbackTarget.author);
    expect(event.targetId, _authorId);
    expect(event.accountScopeId, _accountA.durableId);
    expect(event.occurredAtMs, _now);
    expect(event.targetText, 'their reply');
    expect(event.videoTitle, 'a video');
  });

  test('repeated_author_block_is_unchanged', () async {
    await sink.onAuthorBlocked(authorId: _authorId);
    final putsAfterFirst = store.puts;

    final outcome = await sink.onAuthorBlocked(authorId: _authorId);

    expect(outcome, FeedbackOutcome.unchanged);
    expect(store.puts, putsAfterFirst);
    expect(stored()!.occurredAtMs, _now);
  });

  test('block_then_report_upgrades_to_report', () async {
    await sink.onAuthorBlocked(authorId: _authorId);

    final outcome = await recorder.record(
      FeedbackEvent(
        accountScopeId: _accountA.durableId,
        target: FeedbackTarget.author,
        targetId: _authorId,
        kind: FeedbackKind.report,
        occurredAtMs: _now + 1,
      ),
    );

    expect(outcome, FeedbackOutcome.upgraded);
    expect(stored()!.kind, FeedbackKind.report);
  });

  test('report_then_block_does_not_downgrade', () async {
    await recorder.record(
      FeedbackEvent(
        accountScopeId: _accountA.durableId,
        target: FeedbackTarget.author,
        targetId: _authorId,
        kind: FeedbackKind.report,
        occurredAtMs: _now,
      ),
    );
    final putsAfterReport = store.puts;

    final outcome = await sink.onAuthorBlocked(authorId: _authorId);

    // A deliberate report outranks a block on the same author, so the block
    // writes nothing: de-duplication against "already reported" is structural.
    expect(outcome, FeedbackOutcome.downgraded);
    expect(store.puts, putsAfterReport);
    expect(stored()!.kind, FeedbackKind.report);
    expect(stored()!.occurredAtMs, _now);
  });

  test('author_block_from_a_foreign_scope_writes_nothing', () async {
    final foreign = ReplyFeedbackSink(
      recorder: recorder,
      scope: _accountB,
      nowMs: () => _now,
    );

    expect(await foreign.onAuthorBlocked(authorId: _authorId), isNull);
    expect(store.puts, 0);
    expect(store.values, isEmpty);
  });

  test('author_block_swallows_recorder_failures', () async {
    final failing = ReplyFeedbackSink(
      recorder: FeedbackRecorder(
        store: _ThrowingStore(),
        account: _accountA,
        nowMs: () => _now,
      ),
      scope: _accountA,
      nowMs: () => _now,
    );

    expect(await failing.onAuthorBlocked(authorId: _authorId), isNull);
  });

  test('report_records_an_author_event_with_reason', () async {
    final outcome = await sink.onReported(
      authorId: _authorId,
      reasonType: '7',
      reasonDesc: 'harassment',
      commentText: 'their reply',
      videoTitle: 'a video',
    );

    expect(outcome, FeedbackOutcome.inserted);
    final event = stored()!;
    expect(event.kind, FeedbackKind.report);
    // The person, not the reported comment: a report and a block on the same
    // author have to share one row for their ordering to be structural.
    expect(event.target, FeedbackTarget.author);
    expect(event.targetId, _authorId);
    expect(event.accountScopeId, _accountA.durableId);
    expect(event.occurredAtMs, _now);
    expect(event.targetText, 'their reply');
    expect(event.videoTitle, 'a video');
    expect(event.reasonType, '7');
    expect(event.reasonDesc, 'harassment');
  });

  test('report_without_a_note_stores_no_reason_text', () async {
    await sink.onReported(authorId: _authorId, reasonType: '7', reasonDesc: '');

    final event = stored()!;
    expect(event.kind, FeedbackKind.report);
    expect(event.reasonType, '7');
    // A blank note collapses to null instead of being stored as "no reason".
    expect(event.reasonDesc, isNull);
  });

  test('report_after_block_upgrades_to_report', () async {
    // The user blocked this author, then went back and reported them.
    await sink.onAuthorBlocked(authorId: _authorId, commentText: 'their reply');
    final putsAfterBlock = store.puts;

    final outcome = await sink.onReported(
      authorId: _authorId,
      reasonType: '7',
      reasonDesc: 'harassment',
    );

    expect(outcome, FeedbackOutcome.upgraded);
    expect(store.puts, putsAfterBlock + 1);
    final event = stored()!;
    expect(event.kind, FeedbackKind.report);
    expect(event.target, FeedbackTarget.author);
    expect(event.targetId, _authorId);
    expect(event.reasonType, '7');
    expect(event.reasonDesc, 'harassment');
    // One row per author, not a second one beside the block.
    expect(store.values, hasLength(1));
  });

  test('sink_report_then_block_does_not_downgrade', () async {
    await sink.onReported(
      authorId: _authorId,
      reasonType: '7',
      reasonDesc: 'harassment',
      commentText: 'their reply',
    );
    final putsAfterReport = store.puts;

    final outcome = await sink.onAuthorBlocked(authorId: _authorId);

    // A deliberate report outranks a block on the same author, so the block
    // writes nothing: no "alreadyReported" flag is involved anywhere.
    expect(outcome, FeedbackOutcome.downgraded);
    expect(store.puts, putsAfterReport);
    final event = stored()!;
    expect(event.kind, FeedbackKind.report);
    expect(event.occurredAtMs, _now);
    expect(event.reasonType, '7');
  });

  test('report_failure_records_nothing', () async {
    final failing = ReplyFeedbackSink(
      recorder: FeedbackRecorder(
        store: _ThrowingStore(),
        account: _accountA,
        nowMs: () => _now,
      ),
      scope: _accountA,
      nowMs: () => _now,
    );

    expect(
      await failing.onReported(
        authorId: _authorId,
        reasonType: '7',
        reasonDesc: 'harassment',
      ),
      isNull,
    );
    expect(store.puts, 0);
    expect(store.values, isEmpty);
  });

  test('report_from_a_foreign_scope_writes_nothing', () async {
    final foreign = ReplyFeedbackSink(
      recorder: recorder,
      scope: _accountB,
      nowMs: () => _now,
    );

    expect(
      await foreign.onReported(authorId: _authorId, reasonType: '7'),
      isNull,
    );
    expect(store.puts, 0);
    expect(store.values, isEmpty);
  });

  test('accessor_is_null_without_the_box', () {
    // NoAccount is the account that needs no cookie jar, so this asserts the
    // first gate the accessors apply: an unopened guard box.
    const Account account = NoAccount();
    expect(GStorage.contentGuard, isNull);
    expect(contentGuardFeedbackRecorder(account), isNull);
    expect(contentGuardProfileRepository(account), isNull);
    expect(contentGuardFeedbackSink(account), isNull);
  });
}
