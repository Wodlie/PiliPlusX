/// Turns already-loaded comment threads into one batch of judgement rows.
///
/// Pure Dart, zero IO and zero side effects: the caller (1C-3) maps `ReplyInfo`
/// into [AiPlanThread], and this file only decides which rows go into the batch
/// and in what order. Controversy reorders the queue; it never edits the list
/// on screen, never asks for another page and never sends a request.
library;

import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';

/// One already-loaded root comment and the preview children under it.
///
/// Deliberately protobuf-free: the planner takes plain values so it can be
/// tested without `ReplyInfo`, and so no comment id can travel with a row.
final class AiPlanThread {
  const AiPlanThread({
    required this.rootKey,
    required this.rootText,
    this.rootLike,
    this.rootReplyCount,
    this.children = const <AiPlanChild>[],
  });

  /// Caller-local key (for example the rpid as text). Never enters a request.
  final String rootKey;

  /// Root comment body under judgement.
  final String rootText;

  /// Like count, or null when `ReplyInfo.hasLike()` is false. A missing field
  /// is unknown engagement, not zero.
  final int? rootLike;

  /// Comment count reported for the thread, or null when `hasCount()` is false.
  /// This is not [children] length: children are only the preview that happens
  /// to be loaded.
  final int? rootReplyCount;

  final List<AiPlanChild> children;
}

/// One already-loaded preview child reply.
final class AiPlanChild {
  const AiPlanChild({
    required this.key,
    required this.text,
    this.parentText,
    this.like,
  });

  /// Caller-local key (for example the rpid as text). Never enters a request.
  final String key;

  final String text;

  final String? parentText;

  /// Like count, or null when the field was absent.
  final int? like;
}

/// Tunable defaults for [AiBatchPlan.plan].
final class AiPlanThresholds {
  const AiPlanThresholds({
    this.controversialMinReplies = 10,
    this.controversialLikeDivisor = 4,
    this.childRowsPerThread = 3,
  });

  /// A thread only competes for priority once it has this many replies.
  final int controversialMinReplies;

  /// Priority needs `like <= replies ~/ divisor`: a busy thread with very few
  /// likes.
  final int controversialLikeDivisor;

  /// Preview children per thread, highest-liked first.
  final int childRowsPerThread;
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
  /// contributes its root row plus at most
  /// [AiPlanThresholds.childRowsPerThread] preview children, and the batch is
  /// cut at [AiBatchRequest.maxRowsPerBatch].
  ///
  /// A short batch ships at its real size. `targetBatchSize` is a target, not a
  /// floor: padding would invent rows the caller has no comment for, and the
  /// operator never waits for a fuller batch before judging.
  static AiBatchPlan plan(
    List<AiPlanThread> threads, {
    AiPlanThresholds thresholds = const AiPlanThresholds(),
  }) {
    final Set<String> seen = <String>{};
    final List<AiPlanThread> priority = <AiPlanThread>[];
    final List<AiPlanThread> normal = <AiPlanThread>[];
    for (final AiPlanThread thread in threads) {
      // A repeated rootKey is dropped, never merged: merging two loads of one
      // thread would emit its root row twice under two different ordinals.
      if (!seen.add(thread.rootKey)) continue;
      if (_isControversial(thread, thresholds)) {
        priority.add(thread);
      } else {
        normal.add(thread);
      }
    }

    final List<AiBatchRow> rows = <AiBatchRow>[];
    final Map<String, String> keyOfRow = <String, String>{};
    final int childLimit = thresholds.childRowsPerThread > 0
        ? thresholds.childRowsPerThread
        : 0;
    for (final AiPlanThread thread in <AiPlanThread>[...priority, ...normal]) {
      if (rows.length >= AiBatchRequest.maxRowsPerBatch) break;
      final String rootRowId = _rowIdFor(rows.length);
      rows.add(
        AiBatchRow(
          rowId: rootRowId,
          text: thread.rootText,
          threadHint: _rootHint,
        ),
      );
      keyOfRow[rootRowId] = thread.rootKey;
      for (final AiPlanChild child in _topChildren(
        thread.children,
        childLimit,
      )) {
        if (rows.length >= AiBatchRequest.maxRowsPerBatch) break;
        final String childRowId = _rowIdFor(rows.length);
        rows.add(
          AiBatchRow(
            rowId: childRowId,
            text: child.text,
            parentText: child.parentText,
            // The hint carries this root's *batch-local* id, because a real
            // parent rpid would hand a platform identifier to a third party.
            threadHint: 'child-of-$rootRowId',
          ),
        );
        keyOfRow[childRowId] = child.key;
      }
    }

    // Empty input falls through to the same return: no rows, no keys, no throw.
    return AiBatchPlan(
      rows: List<AiBatchRow>.unmodifiable(rows),
      keyOfRow: Map<String, String>.unmodifiable(keyOfRow),
    );
  }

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

  /// The highest-liked children, input order kept on ties.
  ///
  /// Missing `like` sorts last, below every reported value including zero. The
  /// index tie-break makes the order total, so it does not depend on
  /// `List.sort` being stable — it is not.
  static List<AiPlanChild> _topChildren(
    List<AiPlanChild> children,
    int limit,
  ) {
    if (limit < 1 || children.isEmpty) return const <AiPlanChild>[];
    final List<int> order = List<int>.generate(children.length, (int i) => i);
    order.sort((int a, int b) {
      final int? likeA = children[a].like;
      final int? likeB = children[b].like;
      if (likeA == null && likeB == null) return a.compareTo(b);
      if (likeA == null) return 1;
      if (likeB == null) return -1;
      final int byLike = likeB.compareTo(likeA);
      return byLike != 0 ? byLike : a.compareTo(b);
    });
    final List<AiPlanChild> top = <AiPlanChild>[];
    for (final int index in order) {
      if (top.length >= limit) break;
      top.add(children[index]);
    }
    return top;
  }
}
