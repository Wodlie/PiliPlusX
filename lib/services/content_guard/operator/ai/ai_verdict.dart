/// Wire contract for one model-reported verdict row.
///
/// Pure Dart on purpose: this file is the boundary between an untrusted
/// free-text model response and the rest of ContentGuard, so it must be
/// executable and testable without Flutter, Dio or a network.
library;

/// What the model decided about one row of a batch.
///
/// Deliberately three values, not two: "not clearly a problem" and "clearly a
/// violation" are different outcomes, and the middle one exists so a model that
/// sees something off does not have to either allow or accuse.
enum AiVerdict { allow, suspect, block }

/// How sure the model claims to be.
///
/// This is a *self*-report and never an author-attribution input (see
/// [AiRowVerdict]); it only lets the composer distinguish a hedge from a claim.
enum AiConfidence { low, medium, high }

/// Decoder for the wire spelling of [AiVerdict].
///
/// Accepts only the exact lowercase names. A model that invents a new verdict
/// word must not silently become [AiVerdict.allow].
extension AiVerdictWire on AiVerdict {
  String get wireName => name;
}

/// Looks a wire verdict up by name; null when the value is missing or unknown.
AiVerdict? aiVerdictByWireName(String? wireName) {
  if (wireName == null) return null;
  for (final AiVerdict value in AiVerdict.values) {
    if (value.name == wireName) return value;
  }
  return null;
}

/// Decoder for the wire spelling of [AiConfidence]; null when unknown.
extension AiConfidenceWire on AiConfidence {
  String get wireName => name;
}

/// Looks a wire confidence up by name; null when the value is missing or
/// unknown.
AiConfidence? aiConfidenceByWireName(String? wireName) {
  if (wireName == null) return null;
  for (final AiConfidence value in AiConfidence.values) {
    if (value.name == wireName) return value;
  }
  return null;
}

/// The closed set of categories a verdict row may carry.
///
/// Closed on purpose: a category reaches the presenter and the rule engine, so
/// an open set would let model output define new UI branches at runtime. An
/// unrecognised value degrades to `null` rather than being kept "for later" —
/// keeping it would put untrusted text into a field the UI renders as a label.
abstract final class AiVerdictCategory {
  /// 阴阳怪气 / 挑衅式嘲讽.
  static const String insult = 'insult';

  /// 引战.
  static const String flame = 'flame';

  /// 立场冲突.
  static const String stance = 'stance';

  /// 广告 / 引流.
  static const String ad = 'ad';

  /// 焦虑诱导.
  static const String anxiety = 'anxiety';

  /// 无关内容.
  static const String offTopic = 'off_topic';

  /// Every allowed category. Single source of truth for the prompt (1C) and the
  /// decoder (this slice), so the two can never drift apart.
  static const Set<String> all = {insult, flame, stance, ad, anxiety, offTopic};

  /// Normalises [raw] into one of [all], or null.
  ///
  /// Only case and surrounding whitespace are forgiven: models reliably
  /// capitalise and pad a token they copied from the prompt. Anything else is
  /// an invention and must not bind to a category.
  static String? normalize(String? raw) {
    if (raw == null) return null;
    final String candidate = raw.trim().toLowerCase();
    return all.contains(candidate) ? candidate : null;
  }
}

/// Text hygiene shared by the batch payload, the decoder and the operator.
abstract final class AiVerdictText {
  /// Upper bound of [AiRowVerdict.reason], in runes.
  static const int reasonMaxLength = 120;

  static final RegExp _whitespaceRun = RegExp(r'\s+');

  /// Collapses whitespace runs, trims, and truncates to [maxLength] runes.
  ///
  /// Returns null for null, blank and whitespace-only input, so "no text" and
  /// "text that is only a newline" are the same value everywhere. Truncation
  /// walks runes rather than UTF-16 units: cutting an emoji in half would put
  /// a lone surrogate into a string the UI renders.
  static String? collapse(String? value, {required int maxLength}) {
    if (value == null) return null;
    final String collapsed = value.replaceAll(_whitespaceRun, ' ').trim();
    if (collapsed.isEmpty) return null;
    if (collapsed.runes.length <= maxLength) return collapsed;
    final StringBuffer buffer = StringBuffer();
    var written = 0;
    for (final int rune in collapsed.runes) {
      if (written >= maxLength) break;
      buffer.writeCharCode(rune);
      written++;
    }
    return buffer.toString();
  }
}

/// One **validated** row verdict.
///
/// Every field is already normalised, so a consumer never has to ask "could this
/// still be raw model text?":
///
/// * [rowId] is the batch-local ordinal this operator allocated ('r0'..'r11'),
///   never a platform reply id — a reply id in this field would let model
///   output address a specific comment by itself;
/// * [category] is a member of [AiVerdictCategory.all] or null;
/// * [reason] is a whitespace-collapsed, bounded short sentence.
///
/// This type carries **no** attribution. A model's [confidence] is not evidence
/// against the author, so nothing here feeds the violation ledger.
final class AiRowVerdict {
  const AiRowVerdict._({
    required this.rowId,
    required this.verdict,
    required this.confidence,
    this.category,
    this.reason,
  });

  /// Validated constructor: normalises [category] and [reason] on the way in.
  ///
  /// Returns null when [rowId] is not a batch-local ordinal; callers (the
  /// decoder) drop such a row instead of repairing it.
  static AiRowVerdict? create({
    required String rowId,
    required AiVerdict verdict,
    required AiConfidence confidence,
    String? category,
    String? reason,
  }) {
    if (!isValidRowId(rowId)) return null;
    return AiRowVerdict._(
      rowId: rowId,
      verdict: verdict,
      confidence: confidence,
      category: AiVerdictCategory.normalize(category),
      reason: AiVerdictText.collapse(
        reason,
        maxLength: AiVerdictText.reasonMaxLength,
      ),
    );
  }

  /// Batch-local ordinal of the row this verdict is about.
  final String rowId;

  final AiVerdict verdict;

  final AiConfidence confidence;

  /// One of [AiVerdictCategory.all], or null when the model's value is not in
  /// that set.
  final String? category;

  /// Bounded, whitespace-collapsed short sentence, or null.
  final String? reason;

  /// Whether [rowId] has the shape this subsystem allocates ('r' + digits).
  ///
  /// The check exists so a decoder can never bind a verdict to a *platform*
  /// id: a model that answers with an rpid (all digits, no prefix) or an
  /// invented key fails here instead of landing in a map keyed by content ids.
  static bool isValidRowId(String rowId) {
    final int length = rowId.length;
    if (length < 2 || length > 4) return false;
    if (!rowId.startsWith('r')) return false;
    for (var i = 1; i < length; i++) {
      final int unit = rowId.codeUnitAt(i);
      if (unit < 0x30 || unit > 0x39) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AiRowVerdict &&
          rowId == other.rowId &&
          verdict == other.verdict &&
          confidence == other.confidence &&
          category == other.category &&
          reason == other.reason;

  @override
  int get hashCode => Object.hash(rowId, verdict, confidence, category, reason);

  /// Omits [reason]: it is model text, and a verdict object reaching a log
  /// through an incidental interpolation must not carry it.
  @override
  String toString() =>
      'AiRowVerdict($rowId: ${verdict.name}, ${confidence.name}, '
      'category: ${category ?? 'none'}, reason: ${reason == null ? 'absent' : 'present'})';
}
