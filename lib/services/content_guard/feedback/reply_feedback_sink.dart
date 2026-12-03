/// Writes the two comment taps — like and dislike — into the feedback ledger.
///
/// Pure Dart on purpose: this is the one piece of the reply UI's feedback path
/// that has to be unit-testable without a widget, a Hive box or a real clock.
/// It reads no settings, renders nothing and judges no content: a like is the
/// user's own stance, never a rule, so no profile atom is produced here.
library;

import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';

final class ReplyFeedbackSink {
  ReplyFeedbackSink({
    required FeedbackRecorder recorder,
    required AccountScope scope,
    int Function()? nowMs,
  }) : _recorder = recorder,
       _scope = scope,
       _nowMs = nowMs ?? _systemNowMs;

  final FeedbackRecorder _recorder;
  final AccountScope _scope;
  final int Function() _nowMs;

  /// Fallback clock, used only when a caller injects none.
  ///
  /// Every event timestamp here reads [_nowMs], so a test or a replay pins the
  /// stored time instead of inheriting whatever the wall clock says.
  static int _systemNowMs() => DateTime.now().millisecondsSinceEpoch;

  /// Records a like on [commentId], or revokes it when [unliking].
  ///
  /// Returns the [FeedbackOutcome] of a record and null for every revoke path,
  /// so a caller can tell "a row was written" apart from "nothing was written".
  /// A revoke that matched nothing also returns null: whether the row existed
  /// is not a distinction any caller acts on.
  ///
  /// [authorId] belongs to the call site's contract and is deliberately not a
  /// target here: one tap is a stance on one comment, and the author-level
  /// record comes from the explicit block/report surfaces, not from here.
  Future<FeedbackOutcome?> onLikeToggled({
    required bool unliking,
    required String commentId,
    required String authorId,
    String? commentText,
    String? videoTitle,
  }) => _toggle(
    kind: FeedbackKind.like,
    removing: unliking,
    commentId: commentId,
    commentText: commentText,
    videoTitle: videoTitle,
  );

  /// Records a dislike on [commentId], or revokes it when [undisliking].
  ///
  /// Same return contract as [onLikeToggled].
  Future<FeedbackOutcome?> onDislikeToggled({
    required bool undisliking,
    required String commentId,
    required String authorId,
    String? commentText,
    String? videoTitle,
  }) => _toggle(
    kind: FeedbackKind.dislike,
    removing: undisliking,
    commentId: commentId,
    commentText: commentText,
    videoTitle: videoTitle,
  );

  /// Records a block on [authorId]: the user put this author on the local
  /// blacklist, so their stance is on the person, not on the reply they read.
  ///
  /// [authorId] is the target and no comment id is taken, deliberately: a
  /// comment-targeted row would make one blocked author ten unrelated records,
  /// one per comment the user happened to see first, and "did this user block
  /// this person" would have to be re-derived from all of them. The recorder
  /// keys one row per target, so blocking the same author again lands on the
  /// same row.
  ///
  /// No de-duplication against an earlier report is needed here — that is
  /// structural, not conditional: report has weight 4 and block 3 on the same
  /// author target, so a block after a report is [FeedbackOutcome.downgraded]
  /// and writes nothing, and a report after a block is
  /// [FeedbackOutcome.upgraded] and replaces the row with the report.
  ///
  /// Returns null on the same terms as [onLikeToggled].
  Future<FeedbackOutcome?> onAuthorBlocked({
    required String authorId,
    String? commentText,
    String? videoTitle,
  }) async {
    // Same swallowing as _toggle: the block has already been applied by the
    // time this runs, so a ledger write must not surface as a failure of the
    // action the user took.
    try {
      // Checked before the write and again after it, for the reason _toggle
      // documents: the awaited write can outlive the account it was started
      // under, and a row that crossed that window is not this account's.
      if (!_isOwnScope()) {
        return null;
      }
      final event = FeedbackEvent(
        accountScopeId: _scope.durableId,
        target: FeedbackTarget.author,
        targetId: authorId,
        kind: FeedbackKind.block,
        occurredAtMs: _nowMs(),
        targetText: commentText,
        videoTitle: videoTitle,
      );
      final outcome = await _recorder.record(event);
      return _isOwnScope() ? outcome : null;
    } on Object {
      return null;
    }
  }

  /// Records a report on [authorId], carrying the category and note the user
  /// submitted in the report dialog.
  ///
  /// The target is the author, not the reported comment, deliberately: a report
  /// and a block are two strengths of the same stance ("I do not want this
  /// person"), so they must share one row for the ordering between them to be
  /// structural — a block after a report is [FeedbackOutcome.downgraded] and
  /// writes nothing, a report after a block is [FeedbackOutcome.upgraded] and
  /// replaces the row. A comment-targeted report would let the two judgements
  /// about one author drift into two unrelated rows.
  ///
  /// [reasonType] and [reasonDesc] are handed straight to [FeedbackEvent], which
  /// is the one place that decides a reason may only ride a report; there is no
  /// second check here.
  ///
  /// Returns null on the same terms as [onLikeToggled].
  Future<FeedbackOutcome?> onReported({
    required String authorId,
    required String reasonType,
    String? reasonDesc,
    String? commentText,
    String? videoTitle,
  }) async {
    // Same swallowing as onAuthorBlocked: the platform has already accepted the
    // report by the time this runs, so a ledger write that threw would turn a
    // visibly successful report into a visible error.
    try {
      // Checked before the write and again after it, for the reason _toggle
      // documents: the awaited write can outlive the account it was started
      // under, and a row that crossed that window is not this account's.
      if (!_isOwnScope()) {
        return null;
      }
      final event = FeedbackEvent(
        accountScopeId: _scope.durableId,
        target: FeedbackTarget.author,
        targetId: authorId,
        kind: FeedbackKind.report,
        occurredAtMs: _nowMs(),
        targetText: commentText,
        videoTitle: videoTitle,
        reasonType: reasonType,
        reasonDesc: reasonDesc,
      );
      if (!_isOwnScope()) {
        return null;
      }
      final outcome = await _recorder.record(event);
      return _isOwnScope() ? outcome : null;
    } on Object {
      return null;
    }
  }

  Future<FeedbackOutcome?> _toggle({
    required FeedbackKind kind,
    required bool removing,
    required String commentId,
    String? commentText,
    String? videoTitle,
  }) async {
    // Every failure below is swallowed by design. The tap has already succeeded
    // on the server by the time this runs, so a ledger write that threw would
    // turn a visibly working action into a visible error for the user.
    try {
      if (!_isOwnScope()) {
        return null;
      }
      if (removing) {
        await _recorder.revoke(
          target: FeedbackTarget.comment,
          targetId: commentId,
          kind: kind,
        );
        return null;
      }
      final event = FeedbackEvent(
        accountScopeId: _scope.durableId,
        target: FeedbackTarget.comment,
        targetId: commentId,
        kind: kind,
        occurredAtMs: _nowMs(),
        targetText: commentText,
        videoTitle: videoTitle,
      );
      // Re-checked immediately before the write and again after it: this sink
      // is built from a snapshot of the account, the recorder is the authority
      // on which ledger it writes into, and an account switch can land between
      // the tap and the awaited write. A row that crossed that window belongs to
      // the account that is no longer active, so it must not be reported as
      // written for this one.
      if (!_isOwnScope()) {
        return null;
      }
      final outcome = await _recorder.record(event);
      return _isOwnScope() ? outcome : null;
    } on Object {
      return null;
    }
  }

  /// Whether the recorder still writes into the scope this sink was built for.
  bool _isOwnScope() {
    try {
      return _recorder.accountScopeId == _scope.durableId;
    } on Object {
      return false;
    }
  }
}
