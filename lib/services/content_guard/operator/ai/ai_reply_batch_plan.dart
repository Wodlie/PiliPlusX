/// Turns already-loaded comment threads into one batch of judgement rows.
///
/// Pure Dart, zero IO and zero side effects: the caller (1C-3) maps `ReplyInfo`
/// into [AiPlanThread], and this file only decides which rows go into the batch
/// and in what order. Controversy reorders the queue; it never edits the list
/// on screen, never asks for another page and never sends a request.
///
/// ## One root comment is one judgement row
///
/// A thread contributes exactly its root row and nothing else. Preview children
/// under it were once emitted as their own rows (`child-of-rN`), which never
/// worked: a verdict is applied to a ROOT row on screen (see `_aiTargetRow` in
/// `reply_guard_mixin.dart`, which resolves a batch key back to a list row by
/// reply id), the key map was filled only for roots, and every child row was
/// therefore dropped after the request had already paid for it — 9 of 12 slots
/// in a thread with three children.
///
/// Judging a child is a separate increment and needs its own bounded context
/// field, because `parentText` means the parent comment body and must not be
/// reused as a judgement target. Until that exists, a child is not a row.
library;

import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';

/// One already-loaded root comment.
///
/// Deliberately protobuf-free: the planner takes plain values so it can be
/// tested without `ReplyInfo`, and so no comment id can travel with a row.
final class AiPlanThread {
  const AiPlanThread({
    required this.rootKey,
    required this.rootText,
    this.rootLike,
    this.rootReplyCount,
  });

  /// Caller-local key (for example the rpid as text). Never enters a request.
  final String rootKey;

  /// Root comment body under judgement.
  final String rootText;

  /// Like count, or null when `ReplyInfo.hasLike()` is false. A missing field
  /// is unknown engagement, not zero.
  final int? rootLike;

  /// Comment count reported for the thread, or null when `hasCount()` is false.
  /// This is not the number of children loaded, which is only the preview that
  /// happens to be on screen.
  final int? rootReplyCount;
}

/// Tunable defaults for [AiBatchPlan.plan].
final class AiPlanThresholds {
  const AiPlanThresholds({
    this.controversialMinReplies = 10,
    this.controversialLikeDivisor = 4,
  });

  /// A thread only competes for priority once it has this many replies.
  final int controversialMinReplies;

  /// Priority needs `like <= replies ~/ divisor`: a busy thread with very few
  /// likes.
  final int controversialLikeDivisor;
}

/// One batch a queue should send now, plus what to do afterwards.
final class AiBatchStep {
  const AiBatchStep({required this.plan});

  /// Rows to send. Empty means the queue has nothing left to do.
  final AiBatchPlan plan;

  /// Whether another step may follow this one.
  bool get hasNext => plan.rows.isNotEmpty;
}

/// One batch, ready for `AiBatchRequest`, plus the local key map beside it.
final class AiBatchPlan {
  const AiBatchPlan({required this.rows, required this.keyOfRow});

  /// Rows in the order they are sent.
  final List<AiBatchRow> rows;

  /// Batch-local rowId to the caller's own key. Stays local: the request
  /// carries no platform identifier.
  final Map<String, String> keyOfRow;

  /// Orders, shapes and truncates one batch.
  ///
  /// Group order is a queue priority, not a rewrite: every thread still
  /// contributes exactly one row, and the batch is cut at
  /// [AiBatchRequest.maxRowsPerBatch].
  ///
  /// [rowLimit] narrows the batch below [AiBatchRequest.maxRowsPerBatch]; it is
  /// how a caller continuing a queue spends a per-revision send budget without
  /// re-planning rows it already sent.
  ///
  /// A short batch ships at its real size. `targetBatchSize` is a target, not a
  /// floor: padding would invent rows the caller has no comment for, and the
  /// operator never waits for a fuller batch before judging. The caller splits
  /// larger sets itself, by planning again over the rows it has not sent yet.
  static AiBatchPlan plan(
    List<AiPlanThread> threads, {
    AiPlanThresholds thresholds = const AiPlanThresholds(),
    int rowLimit = AiBatchRequest.maxRowsPerBatch,
  }) {
    final Set<String> seen = <String>{};
    final List<AiPlanThread> priority = <AiPlanThread>[];
    final List<AiPlanThread> normal = <AiPlanThread>[];
    for (final AiPlanThread thread in threads) {
      // A repeated rootKey is dropped, never merged: merging two loads of one
      // thread would emit its row twice under two different ordinals.
      if (!seen.add(thread.rootKey)) continue;
      if (_isControversial(thread, thresholds)) {
        priority.add(thread);
      } else {
        normal.add(thread);
      }
    }

    // Never wider than the batch the request itself accepts, whatever the caller
    // asks for: a bigger tail would trip the request's own assertion.
    final int cap = rowLimit < AiBatchRequest.maxRowsPerBatch
        ? (rowLimit < 0 ? 0 : rowLimit)
        : AiBatchRequest.maxRowsPerBatch;
    final List<AiBatchRow> rows = <AiBatchRow>[];
    final Map<String, String> keyOfRow = <String, String>{};
    for (final AiPlanThread thread in <AiPlanThread>[...priority, ...normal]) {
      if (rows.length >= cap) break;
      final String rowId = _rowIdFor(rows.length);
      rows.add(
        AiBatchRow(rowId: rowId, text: thread.rootText, threadHint: _rootHint),
      );
      keyOfRow[rowId] = thread.rootKey;
    }

    // Empty input falls through to the same return: no rows, no keys, no throw.
    return AiBatchPlan(
      rows: List<AiBatchRow>.unmodifiable(rows),
      keyOfRow: Map<String, String>.unmodifiable(keyOfRow),
    );
  }

  /// Rows one list revision may send in total.
  ///
  /// Enough for one batch per [AiBatchRequest.maxRowsPerBatch] worth of rows,
  /// rounded up: a page of 20 eligible roots therefore costs `12 + 8` and stops,
  /// while a longer list may plan as many batches as its own rows justify. The
  /// caller holds this number against what it has already sent, which is what
  /// makes a redraw of the same revision unable to raise it.
  static int rowsBudgetFor(int rowCount) {
    if (rowCount < 1) return 0;
    const int size = AiBatchRequest.maxRowsPerBatch;
    return ((rowCount + size - 1) ~/ size) * size;
  }

  /// One scheduling step of a queue driving a whole list revision.
  ///
  /// The queue's decisions are pure arithmetic on the list, so they live here
  /// rather than in the controller: [rowsBudgetFor] says how many rows the
  /// revision may ever send, [sentRows] says how many it already has, and this
  /// turns the difference into exactly one batch plus the one fact the caller
  /// cannot derive - whether another step could still plan anything.
  static AiBatchStep nextStep(
    List<AiPlanThread> candidates, {
    required int rowsInList,
    required int sentRows,
    AiPlanThresholds thresholds = const AiPlanThresholds(),
  }) {
    final int remaining = rowsBudgetFor(rowsInList) - sentRows;
    // A spent budget is terminal for this revision, not a reason to send a
    // one-row tail: the rows left over were already judged as far as this
    // revision may judge them.
    if (remaining < 1) return const AiBatchStep(plan: AiBatchPlan.empty);
    final AiBatchPlan plan = AiBatchPlan.plan(
      candidates,
      thresholds: thresholds,
      rowLimit: remaining,
    );
    // Nothing plannable means the queue is done: re-planning the same candidates
    // would return the same empty plan forever.
    if (plan.rows.isEmpty) return const AiBatchStep(plan: AiBatchPlan.empty);
    return AiBatchStep(plan: plan);
  }

  /// A plan with no rows and no keys.
  static const AiBatchPlan empty = AiBatchPlan(
    rows: <AiBatchRow>[],
    keyOfRow: <String, String>{},
  );

  static const String _rootHint = 'root';

  /// Batch-local ordinal, the same `'r0'..'rN'` form 1B's decoder expects.
  ///
  /// `AiReplyFilterOperator.rowIdFor` renders the identical string, but that
  /// library pulls in the whole guard operator graph (filter_operator,
  /// guard_content, content_types); this slice is allowed to import
  /// `ai_transport.dart` only, so the one-line formatter is restated here.
  /// Its `batchSizeFor`/`rowIdsFor` are skipped for the same reason and one
  /// more: `batchSizeFor` floors at 1, which would turn an empty plan into a
  /// one-row batch, and `rowIdsFor` pre-allocates ids the cap may cut.
  static String _rowIdFor(int index) => 'r$index';

  static bool _isControversial(
    AiPlanThread thread,
    AiPlanThresholds thresholds,
  ) {
    final int? replies = thread.rootReplyCount;
    final int? likes = thread.rootLike;
    // An absent field is unknown, not zero. Reading a missing count as "no
    // replies" would hide a busy thread; reading a missing like count as "no
    // likes" would promote a thread whose engagement was simply not reported.
    if (replies == null) return false;
    if (likes == null) return false;
    if (replies < thresholds.controversialMinReplies) return false;
    if (likes < 0) return false;
    final int divisor = thresholds.controversialLikeDivisor;
    // A zero divisor would make the comparison throw; misconfigured thresholds
    // simply promote nothing.
    if (divisor < 1) return false;
    return likes <= replies ~/ divisor;
  }
}
