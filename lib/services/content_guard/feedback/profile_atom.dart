/// One atomic, human-readable sentence of the reader's declared stance.
///
/// ## Why an atom, and not another event
///
/// `FeedbackEvent` answers "what did this user say about that comment?" — one
/// row per target, platform ids in the key. Nothing in that shape can be handed
/// to a language model as "what does this reader care about", and nothing in it
/// survives the target being forgotten. An atom is the other half: a sentence
/// in the reader's own terms, deduplicated by its text, that can be listed,
/// edited, disabled and summarised.
///
/// ## Direction and strength stay two axes
///
/// [ProfilePolarity] carries direction and [FeedbackKind.weight] carries
/// strength — exactly as in `FeedbackEvent`, and for the same reason: a signed
/// weight would make `-1` readable as "weak dislike" and "strong like" at once.
/// No negative weight is introduced anywhere in this layer.
///
/// ## Why the decay reads [lastSeenMs], not [createdAtMs]
///
/// A sentence that keeps coming back is a live stance; one the user said once
/// and never again is not. Anchoring the half-life on the last appearance lets
/// a repeat re-arm the stance, while [createdAtMs] stays as provenance only:
/// anchoring on creation would make a stance re-stated every week fade out
/// exactly like one the user abandoned.
///
/// ## Why [hits] is capped
///
/// Repetition is evidence, but unbounded evidence: a script, a habit or one
/// angry afternoon could otherwise push a single sentence past every other
/// signal in the profile. Three repeats-worth of strength (see
/// `_strengthOfHits`) is reachable by a human and not worth farming.
library;

import 'dart:convert';
import 'dart:math';

import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';

/// Which side of an issue an atom states.
///
/// [against] is not spelled `for`: that name is a Dart keyword, and a keyword
/// cannot be an enum value.
enum ProfilePolarity {
  /// The reader does not want more of this kind of thing.
  against,

  /// The reader wants more of this kind of thing.
  inFavor;

  /// Persisted spelling of this value.
  ///
  /// The same string as [name]; the alias exists so a reader of `toJson` never
  /// has to assume that the wire format and the Dart identifier stay identical.
  String get wireName => name;

  /// Decodes [wireName], or null for an unknown, absent or foreign spelling.
  static ProfilePolarity? byWireName(String? wireName) {
    for (final value in ProfilePolarity.values) {
      if (value.name == wireName) {
        return value;
      }
    }
    return null;
  }
}

/// One deduplicated sentence of the reader's stance, plus its evidence.
///
/// Immutable: every change (`hits`, `lastSeenMs`, `enabled`, a flipped
/// polarity) is a new instance written back over the same id, so a reader never
/// observes a half-updated atom.
final class ProfileAtom {
  ProfileAtom({
    required String id,
    required String text,
    required this.polarity,
    required this.sourceKind,
    required this.createdAtMs,
    required this.lastSeenMs,
    int hits = 1,
    this.enabled = true,
    this.isManual = false,
  }) : id = _requireId(id),
       text = _requireText(text),
       hits = _requireHits(hits);

  /// Envelope field of the persisted shape.
  static const String schemaVersionField = 'schemaVersion';

  /// Current persisted schema. A row from any other version is unusable rather
  /// than silently reinterpreted.
  static const int schemaVersion = 1;

  /// Longest [text], in runes. Bounded because this sentence is handed to a
  /// model inside a bounded stance summary: one runaway sentence must not eat
  /// the whole budget.
  static const int textMaxLength = 120;

  /// Default half-life of [effectiveWeight], in days.
  static const int defaultHalfLifeDays = 30;

  /// Below this [effectiveWeight] an atom counts as [isStale].
  static const double staleThreshold = 0.05;

  /// Strength multiplier a fully repeated atom can reach.
  static const double maxStrengthOfHits = 3.0;

  /// How much each repetition beyond the first adds to the strength multiplier.
  static const double strengthStepPerHit = 0.25;

  static final RegExp _whitespaceRun = RegExp(r'\s+');

  /// Repository-generated identity, stable for the life of this sentence.
  final String id;

  /// The sentence itself, canonical (see [canonicalText]) and never blank.
  final String text;

  /// Which direction this sentence points.
  final ProfilePolarity polarity;

  /// The strongest kind of feedback behind this sentence.
  final FeedbackKind sourceKind;

  /// When this sentence first appeared, in epoch milliseconds.
  final int createdAtMs;

  /// When it appeared last, in epoch milliseconds. Decay reads this one.
  final int lastSeenMs;

  /// How many distinct targets produced this sentence; at least 1.
  final int hits;

  /// Whether it currently contributes to the repository's stance summary.
  final bool enabled;

  /// Whether this sentence was written by hand through the profile page.
  ///
  /// Manual is an origin marker, not a [sourceKind]: the page keeps the weakest
  /// kind because a hand-written sentence has no feedback event behind it, while
  /// a manual entry is still the reader's own explicit stance and must not rank
  /// below an indirect signal. Old rows without the field decode as `false`.
  final bool isManual;

  /// The single spelling of a stored sentence.
  ///
  /// Whitespace runs collapse to one space and the result is trimmed, so two
  /// spellings of the same sentence are one sentence. Truncation walks runes:
  /// cutting an emoji or a CJK character at a UTF-16 unit would leave a lone
  /// surrogate in text the UI and the model both read.
  ///
  /// This lives on the atom, not on the repository, because the repository's
  /// `normalize` must agree with what the atom stores — two implementations of
  /// "the canonical form" would be free to drift, and deduplication compares
  /// exactly these strings.
  static String canonicalText(String text) {
    final collapsed = text.replaceAll(_whitespaceRun, ' ').trim();
    if (collapsed.isEmpty) {
      return '';
    }
    return _truncateRunes(collapsed, textMaxLength);
  }

  /// How strongly this sentence counts at [nowMs].
  ///
  /// Base strength is `sourceKind.weight * strengthOf(hits)` — direction is not
  /// folded into it — and it decays with a half-life of [halfLifeDays] measured
  /// from [lastSeenMs]. A [isManual] atom uses at least `report`'s weight: it is
  /// the reader's own explicit sentence, and a weak kind kept only as provenance
  /// must not push it to the bottom of the summary or the eviction order.
  ///
  /// An age before [lastSeenMs] (a clock that went backwards, a replayed
  /// snapshot) is clamped to zero: decay must never exceed 1, or a rollback
  /// would silently *raise* a stance above the strength the user ever
  /// expressed.
  double effectiveWeight(int nowMs, {int halfLifeDays = defaultHalfLifeDays}) {
    if (halfLifeDays <= 0) {
      throw ArgumentError.value(
        halfLifeDays,
        'halfLifeDays',
        'must be positive',
      );
    }
    final int baseWeight = isManual
        ? max(sourceKind.weight, FeedbackKind.report.weight)
        : sourceKind.weight;
    final double strength = baseWeight.toDouble() * _strengthOfHits(hits);
    final int elapsedMs = nowMs - lastSeenMs;
    final double ageDays = elapsedMs <= 0
        ? 0.0
        : elapsedMs / Duration.millisecondsPerDay;
    return strength * pow(0.5, ageDays / halfLifeDays).toDouble();
  }

  /// Whether this sentence has decayed below [staleThreshold].
  bool isStale(int nowMs) => effectiveWeight(nowMs) < staleThreshold;

  /// Persisted shape.
  Map<String, Object?> toJson() => <String, Object?>{
    schemaVersionField: schemaVersion,
    'id': id,
    'text': text,
    'polarity': polarity.wireName,
    'sourceKind': sourceKind.name,
    'createdAtMs': createdAtMs,
    'lastSeenMs': lastSeenMs,
    'hits': hits,
    'enabled': enabled,
    'isManual': isManual,
  };

  /// Decodes a stored value, or an already decoded JSON value.
  ///
  /// Returns null — never throws — for anything unusable: non-JSON, a foreign
  /// schema version, a missing or mis-typed field, an unknown enum name, or a
  /// sentence that violates this class's own invariants (blank text, `hits`
  /// below 1).
  static ProfileAtom? fromJson(Object? raw) {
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
    // Same rule as `FeedbackEvent.fromJson`: a missing or non-integer version
    // is unusable, never "probably fine" — otherwise a row written by an older
    // shape would be reinterpreted under the current one.
    if (version is! int || version != schemaVersion) {
      return null;
    }
    final rawId = map['id'];
    final rawText = map['text'];
    final rawPolarity = map['polarity'];
    final rawKind = map['sourceKind'];
    final rawCreatedAt = map['createdAtMs'];
    final rawLastSeen = map['lastSeenMs'];
    final rawHits = map['hits'];
    final rawEnabled = map['enabled'];
    final rawManual = map['isManual'];
    if (rawId is! String ||
        rawText is! String ||
        rawPolarity is! String ||
        rawKind is! String ||
        rawCreatedAt is! int ||
        rawLastSeen is! int ||
        rawHits is! int ||
        rawEnabled is! bool ||
        (rawManual != null && rawManual is! bool)) {
      return null;
    }
    final polarity = ProfilePolarity.byWireName(rawPolarity);
    final sourceKind = _kindByWireName(rawKind);
    if (polarity == null || sourceKind == null) {
      return null;
    }
    try {
      return ProfileAtom(
        id: rawId,
        text: rawText,
        polarity: polarity,
        sourceKind: sourceKind,
        createdAtMs: rawCreatedAt,
        lastSeenMs: rawLastSeen,
        hits: rawHits,
        enabled: rawEnabled,
        isManual: rawManual is bool ? rawManual : false,
      );
    } on ArgumentError {
      // A stored row that breaks this class's invariants is corrupt data, not
      // an exception for whoever is listing a profile.
      return null;
    }
  }

  /// Summary of the atom's shape.
  ///
  /// Deliberately **without** [text]: a sentence is user-authored content, and
  /// a `toString` ends up in logs, crash reports and debug overlays. The id (a
  /// repository-generated, non-reversible ordinal), the two enum names, `hits`
  /// and `enabled` are enough to tell two atoms apart.
  @override
  String toString() =>
      'ProfileAtom(id: $id, polarity: ${polarity.wireName}, '
      'sourceKind: ${sourceKind.name}, hits: $hits, enabled: $enabled, '
      'manual: $isManual, hasText: ${text.isNotEmpty})';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProfileAtom &&
          id == other.id &&
          text == other.text &&
          polarity == other.polarity &&
          sourceKind == other.sourceKind &&
          createdAtMs == other.createdAtMs &&
          lastSeenMs == other.lastSeenMs &&
          hits == other.hits &&
          enabled == other.enabled &&
          isManual == other.isManual;

  @override
  int get hashCode => Object.hash(
    id,
    text,
    polarity,
    sourceKind,
    createdAtMs,
    lastSeenMs,
    hits,
    enabled,
    isManual,
  );

  /// `min(1 + (hits - 1) * step, max)`: repetition strengthens, up to a cap.
  ///
  /// The `toDouble()` conversions are load-bearing: `int * double` types as
  /// `num`, and `min` would then infer `num` and hand back a value this method
  /// cannot return as a `double`.
  static double _strengthOfHits(int hits) => min(
    1.0 + (hits - 1).toDouble() * strengthStepPerHit,
    maxStrengthOfHits,
  );

  static String _requireId(String id) {
    final trimmed = id.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(id, 'id', 'must not be blank');
    }
    return trimmed;
  }

  static String _requireText(String text) {
    final canonical = canonicalText(text);
    if (canonical.isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be blank');
    }
    return canonical;
  }

  static int _requireHits(int hits) {
    if (hits < 1) {
      throw ArgumentError.value(hits, 'hits', 'must be at least 1');
    }
    return hits;
  }

  static String _truncateRunes(String value, int maxLength) {
    if (value.runes.length <= maxLength) {
      return value;
    }
    final buffer = StringBuffer();
    var written = 0;
    for (final rune in value.runes) {
      if (written >= maxLength) {
        break;
      }
      buffer.writeCharCode(rune);
      written++;
    }
    return buffer.toString();
  }

  static FeedbackKind? _kindByWireName(String wireName) {
    for (final kind in FeedbackKind.values) {
      if (kind.name == wireName) {
        return kind;
      }
    }
    return null;
  }
}
