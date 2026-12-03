/// The abstract transport the AI verdict operator talks through.
///
/// Pure Dart: the operator and the decoder never see Dio, HTTP or a credential.
/// The OpenAI-compatible implementation lives in `lib/http` and is wired in
/// from outside, so the whole judging path stays executable without Flutter
/// (see `lib/services/AGENTS.md`).
library;

import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';

/// Sends one batch and returns **raw incremental text** chunks.
///
/// The contract is bytes-to-text only: chunk boundaries have nothing to do with
/// line boundaries, so an implementation must never try to parse, split or
/// validate JSON here. Arbitrary splitting is handled once, by
/// `AiJsonlDecoder`.
abstract interface class AiVerdictTransport {
  Stream<String> streamBatch(AiBatchRequest request);
}

/// Stable failure a transport reports on its stream's error channel.
///
/// Defined here, in the pure-Dart layer, so the operator can read a stable
/// [code] without importing the Dio implementation: an exception's own message
/// would carry the endpoint or part of the response body into the UI layer.
final class AiTransportException implements Exception {
  const AiTransportException(this.code, {this.retryable = true});

  /// Stable machine value (for example `http_status`), never localised.
  final String code;

  /// Whether re-running the same batch could plausibly succeed.
  final bool retryable;

  @override
  String toString() => 'AiTransportException($code)';
}

/// One batch request: the smallest context a judgement needs, and no more.
///
/// The field set is a privacy boundary, not a convenience:
///
/// * no platform comment id, author account id, credential or device
///   identifier — an external service must not be able to address an account or
///   a comment from here;
/// * the subject appears only as [mediaTitle]/[mediaSummary] text, never as
///   bvid/aid, so a batch cannot be replayed against the platform;
/// * rows are addressed only by batch-local ordinals ([AiBatchRow.rowId]).
///
/// Every optional text field is collapsed and bounded by the constructor,
/// because these values are forwarded to a third party.
final class AiBatchRequest {
  /// Builds a request, copying [rows] into an immutable list and clamping
  /// every free-text field.
  factory AiBatchRequest({
    required List<AiBatchRow> rows,
    String? mediaTitle,
    String? mediaSummary,
    String? stance,
  }) {
    assert(rows.isNotEmpty);
    assert(rows.length <= maxRowsPerBatch);
    return AiBatchRequest._(
      rows: List<AiBatchRow>.unmodifiable(rows),
      mediaTitle: AiVerdictText.collapse(
        mediaTitle,
        maxLength: mediaTitleMaxLength,
      ),
      mediaSummary: AiVerdictText.collapse(
        mediaSummary,
        maxLength: mediaSummaryMaxLength,
      ),
      stance: AiVerdictText.collapse(stance, maxLength: stanceMaxLength),
    );
  }

  const AiBatchRequest._({
    required this.rows,
    this.mediaTitle,
    this.mediaSummary,
    this.stance,
  });

  /// Largest batch this slice will ever build. A caller must split larger
  /// sets itself; the operator never loops back for another batch.
  static const int maxRowsPerBatch = 12;

  /// Smallest batch worth sending.
  ///
  /// Below this the batch is still sent — as its real size, never padded — but
  /// nothing here waits for a fuller batch to form.
  static const int targetBatchSize = 8;

  static const int mediaTitleMaxLength = 200;
  static const int mediaSummaryMaxLength = 600;
  static const int stanceMaxLength = 200;

  /// Rows to judge, in the caller's order.
  final List<AiBatchRow> rows;

  /// Subject title text, or null.
  final String? mediaTitle;

  /// Bounded subject description text, or null.
  final String? mediaSummary;

  /// Bounded summary of the reader's declared stance, or null.
  final String? stance;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AiBatchRequest &&
          mediaTitle == other.mediaTitle &&
          mediaSummary == other.mediaSummary &&
          stance == other.stance &&
          _listEquals(rows, other.rows);

  @override
  int get hashCode => Object.hash(
    mediaTitle,
    mediaSummary,
    stance,
    Object.hashAll(rows),
  );

  @override
  String toString() =>
      'AiBatchRequest(rows: ${rows.length}, '
      'title: ${mediaTitle == null ? 'absent' : 'present'}, '
      'summary: ${mediaSummary == null ? 'absent' : 'present'}, '
      'stance: ${stance == null ? 'absent' : 'present'})';
}

/// One row inside a batch.
///
/// [rowId] is the batch-local ordinal the operator allocated. It is not a reply
/// id: the mapping back to `GuardContent.contentId` stays in the caller, which
/// knows the list order.
final class AiBatchRow {
  /// Builds a row, collapsing [parentText] and [threadHint].
  factory AiBatchRow({
    required String rowId,
    required String text,
    String? parentText,
    String? threadHint,
  }) => AiBatchRow._(
    rowId: rowId,
    text: text,
    parentText: AiVerdictText.collapse(
      parentText,
      maxLength: parentTextMaxLength,
    ),
    threadHint: AiVerdictText.collapse(
      threadHint,
      maxLength: threadHintMaxLength,
    ),
  );

  const AiBatchRow._({
    required this.rowId,
    required this.text,
    this.parentText,
    this.threadHint,
  });

  static const int parentTextMaxLength = 300;
  static const int threadHintMaxLength = 40;

  /// Batch-local ordinal ('r0'..'r11').
  final String rowId;

  /// Comment body under judgement.
  final String text;

  /// Parent comment body when the row is a nested reply, else null.
  final String? parentText;

  /// Structural hint such as `root` or `child-of-r2`, else null.
  final String? threadHint;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AiBatchRow &&
          rowId == other.rowId &&
          text == other.text &&
          parentText == other.parentText &&
          threadHint == other.threadHint;

  @override
  int get hashCode => Object.hash(rowId, text, parentText, threadHint);

  /// Omits [text] and [parentText]: user content must not reach a log through
  /// an incidental interpolation.
  @override
  String toString() =>
      'AiBatchRow($rowId, text: ${text.isEmpty ? 'absent' : 'present'}, '
      'parent: ${parentText == null ? 'absent' : 'present'}, '
      'hint: ${threadHint ?? 'none'})';
}

bool _listEquals<T>(List<T> a, List<T> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
