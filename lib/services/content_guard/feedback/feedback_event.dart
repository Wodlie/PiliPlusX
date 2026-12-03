/// One signed user reaction to a comment or an author.
///
/// This layer is **record only**: it does not read content, judge it, render it
/// or talk to any network. It exists so a later slice can answer "what did this
/// user themselves say about this target, and how strongly?" without inventing
/// a stance on their behalf.
///
/// ## Why polarity is not a sign on the weight
///
/// [FeedbackKind.weight] expresses *strength*, [FeedbackKind.isNegative]
/// expresses *direction*, and the two are deliberately separate. Encoding
/// direction as a signed weight (`like = 1`, `dislike = -1`) would make one
/// number carry both facts, and `-1` would then have two plausible readings —
/// "a weak negative signal" and "a positive signal of strength 1". A reader that
/// picked the wrong one would invert the user's intent silently. Two axes force
/// every consumer to say which one it reads, and a later rescaling of weights
/// cannot flip a sign.
library;

import 'dart:convert';

/// What a feedback event is about.
enum FeedbackTarget {
  /// A single comment/reply (`rpid`).
  comment,

  /// The author of a comment or video (`mid`).
  author,
}

/// The user's own judgement of a target, ordered by strength.
enum FeedbackKind {
  /// Strongest negative: the user took the trouble to report it.
  report,

  /// Strong negative: the target is on a local or platform blacklist.
  block,

  /// Medium-high negative: a deliberate down vote.
  dislike,

  /// Weak positive: calibrates stance only, never generates a rule.
  like;

  /// How strongly the user said it, independent of [isNegative].
  int get weight => switch (this) {
    FeedbackKind.report => 4,
    FeedbackKind.block => 3,
    FeedbackKind.dislike => 2,
    FeedbackKind.like => 1,
  };

  /// Which direction it points, independent of [weight].
  bool get isNegative => switch (this) {
    FeedbackKind.report || FeedbackKind.block || FeedbackKind.dislike => true,
    FeedbackKind.like => false,
  };
}

/// One recorded reaction: the account scope it belongs to, the target it is
/// about, the kind of reaction and the moment the user produced it.
///
/// Every text field is optional, bounded and truncated **by rune**: cutting a
/// comment body at a UTF-16 unit would leave an isolated surrogate in a string
/// the UI renders, which is a rendering bug disguised as a storage detail.
///
/// [occurredAtMs] is supplied by the caller, never read from a clock here, so a
/// replay or a test produces the same records twice.
///
/// This type deliberately has **no** storage key: how a target is spelled as a
/// key segment belongs to `StorageIdCodec` (see `FeedbackRecorder.keyOf`), and
/// an event that carried its own key would be a second, free-to-drift spelling
/// of the same identity.
final class FeedbackEvent {
  FeedbackEvent({
    required String accountScopeId,
    required this.target,
    required String targetId,
    required this.kind,
    required this.occurredAtMs,
    String? targetText,
    String? parentText,
    String? videoTitle,
    String? reasonType,
    String? reasonDesc,
  }) : accountScopeId = _requireText(accountScopeId, 'accountScopeId'),
       targetId = _requireText(targetId, 'targetId'),
       targetText = _boundedText(targetText, targetTextMaxLength),
       parentText = _boundedText(parentText, parentTextMaxLength),
       videoTitle = _boundedText(videoTitle, videoTitleMaxLength),
       reasonType = _boundedText(reasonType, reasonTypeMaxLength),
       reasonDesc = _boundedText(reasonDesc, reasonDescMaxLength) {
    // Reason fields are report metadata, not a general annotation slot. A like
    // carrying a "report reason" would let a caller attach a report's text to a
    // weak positive signal, which then reads as a complaint about the very
    // target it praised.
    //
    // Checks the normalised FIELDS, not the parameters: a blank reason collapses
    // to null above, and "no reason" must not be refused as "a reason".
    if (kind != FeedbackKind.report &&
        (this.reasonType != null || this.reasonDesc != null)) {
      throw ArgumentError.value(
        kind.name,
        'kind',
        'carries a reason; only "report" may',
      );
    }
  }

  /// Longest [targetText], in runes.
  static const int targetTextMaxLength = 500;

  /// Longest [parentText], in runes.
  static const int parentTextMaxLength = 300;

  /// Longest [videoTitle], in runes.
  static const int videoTitleMaxLength = 200;

  /// Longest [reasonType], in runes.
  static const int reasonTypeMaxLength = 64;

  /// Longest [reasonDesc], in runes. The report text is kept locally only; it
  /// is never uploaded verbatim.
  static const int reasonDescMaxLength = 200;

  /// Envelope field of the persisted shape.
  static const String schemaVersionField = 'schemaVersion';

  /// Current persisted schema. A record from any other version is unusable
  /// rather than silently reinterpreted.
  static const int schemaVersion = 1;

  /// Durable account identity (`AccountScope.durableId`), never the rotating
  /// request id: a reaction must survive a credential rotation.
  final String accountScopeId;

  /// What the reaction is about.
  final FeedbackTarget target;

  /// Comment `rpid` or author `mid`, as a string. Never a model-generated id.
  final String targetId;

  /// The kind of reaction.
  final FeedbackKind kind;

  /// When the user produced the reaction, in epoch milliseconds.
  final int occurredAtMs;

  /// The reacted text itself, if the surface had it.
  final String? targetText;

  /// Surrounding parent comment, if any.
  final String? parentText;

  /// Video title, if any.
  final String? videoTitle;

  /// Report category, only for [FeedbackKind.report].
  final String? reasonType;

  /// Report note, only for [FeedbackKind.report]; local only.
  final String? reasonDesc;

  /// Persisted shape. Optional fields are omitted rather than written as null,
  /// so an absent context and an empty one encode identically.
  Map<String, Object?> toJson() => <String, Object?>{
    schemaVersionField: schemaVersion,
    'accountScopeId': accountScopeId,
    'target': target.name,
    'targetId': targetId,
    'kind': kind.name,
    'occurredAtMs': occurredAtMs,
    if (targetText != null) 'targetText': targetText,
    if (parentText != null) 'parentText': parentText,
    if (videoTitle != null) 'videoTitle': videoTitle,
    if (reasonType != null) 'reasonType': reasonType,
    if (reasonDesc != null) 'reasonDesc': reasonDesc,
  };

  /// Decodes a stored value, or an already decoded JSON value.
  ///
  /// Returns null — never throws — for anything unusable: non-JSON, a foreign
  /// schema version, a missing or mis-typed field, an unknown enum name, or a
  /// record that violates this class's own invariants (a reason on a like).
  static FeedbackEvent? fromJson(Object? raw) {
    Object? decoded = raw;
    if (raw is String) {
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        return null;
      }
    }
    if (decoded is! Map) {
      return null;
    }
    final map = <String, Object?>{};
    for (final entry in decoded.entries) {
      final name = entry.key;
      if (name is! String) {
        return null;
      }
      map[name] = entry.value;
    }
    final version = map[schemaVersionField];
    // Same rule as `JsonRepository`: a missing or non-integer version is
    // unusable, never "probably fine" — otherwise an entry written by an older
    // shape would be reinterpreted under the current one.
    if (version is! int || version != schemaVersion) {
      return null;
    }
    final rawScope = map['accountScopeId'];
    final rawTarget = map['target'];
    final rawTargetId = map['targetId'];
    final rawKind = map['kind'];
    final rawOccurredAt = map['occurredAtMs'];
    if (rawScope is! String ||
        rawTarget is! String ||
        rawTargetId is! String ||
        rawKind is! String ||
        rawOccurredAt is! int) {
      return null;
    }
    final target = _byName(FeedbackTarget.values, rawTarget);
    final kind = _byName(FeedbackKind.values, rawKind);
    if (target == null || kind == null) {
      return null;
    }
    final rawTargetText = map['targetText'];
    final rawParentText = map['parentText'];
    final rawVideoTitle = map['videoTitle'];
    final rawReasonType = map['reasonType'];
    final rawReasonDesc = map['reasonDesc'];
    for (final value in <Object?>[
      rawTargetText,
      rawParentText,
      rawVideoTitle,
      rawReasonType,
      rawReasonDesc,
    ]) {
      if (value != null && value is! String) {
        return null;
      }
    }
    try {
      return FeedbackEvent(
        accountScopeId: rawScope,
        target: target,
        targetId: rawTargetId,
        kind: kind,
        occurredAtMs: rawOccurredAt,
        targetText: rawTargetText as String?,
        parentText: rawParentText as String?,
        videoTitle: rawVideoTitle as String?,
        reasonType: rawReasonType as String?,
        reasonDesc: rawReasonDesc as String?,
      );
    } on ArgumentError {
      // A stored record that breaks this class's invariants is corrupt data, not
      // an exception for whoever is reading a list of reactions.
      return null;
    }
  }

  /// Summary of the record's shape.
  ///
  /// Deliberately **without** [targetText], [parentText] or [reasonDesc]: those
  /// are user-authored content, and a `toString` ends up in logs, crash reports
  /// and debug overlays. Presence flags plus the target id (platform data) are
  /// enough to tell two events apart.
  @override
  String toString() =>
      'FeedbackEvent(kind: ${kind.name}, target: ${target.name}, '
      'targetId: $targetId, occurredAtMs: $occurredAtMs, '
      'hasTargetText: ${targetText != null}, '
      'hasParentText: ${parentText != null}, '
      'hasVideoTitle: ${videoTitle != null}, '
      'hasReason: ${reasonType != null || reasonDesc != null})';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FeedbackEvent &&
          accountScopeId == other.accountScopeId &&
          target == other.target &&
          targetId == other.targetId &&
          kind == other.kind &&
          occurredAtMs == other.occurredAtMs &&
          targetText == other.targetText &&
          parentText == other.parentText &&
          videoTitle == other.videoTitle &&
          reasonType == other.reasonType &&
          reasonDesc == other.reasonDesc;

  @override
  int get hashCode => Object.hash(
    accountScopeId,
    target,
    targetId,
    kind,
    occurredAtMs,
    targetText,
    parentText,
    videoTitle,
    reasonType,
    reasonDesc,
  );

  /// The trimmed, non-blank [value], or an [ArgumentError] naming [label].
  static String _requireText(String value, String label) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(value, label, 'must not be blank');
    }
    return trimmed;
  }

  /// Trims [value], maps blank to null, and truncates it to [maxLength] runes.
  static String? _boundedText(String? value, int maxLength) {
    if (value == null) {
      return null;
    }
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    if (trimmed.runes.length <= maxLength) {
      return trimmed;
    }
    final buffer = StringBuffer();
    var written = 0;
    for (final rune in trimmed.runes) {
      if (written >= maxLength) {
        break;
      }
      buffer.writeCharCode(rune);
      written++;
    }
    return buffer.toString();
  }

  static T? _byName<T extends Enum>(List<T> values, String name) {
    for (final value in values) {
      if (value.name == name) {
        return value;
      }
    }
    return null;
  }
}
