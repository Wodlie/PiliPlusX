/// The flat, user-authored rule card ContentGuard V3 stores for a person.
///
/// A card is deliberately *not* a general rule document: it names one literal
/// (a keyword substring or an author uid) and one action. The general AST in
/// `policy/rule_ast.dart` stays the format for built-in rules and for later
/// translation; a card is the narrow, strict channel a settings form writes into,
/// so a stored card can never express anything the form cannot show.
library;

import 'dart:convert';

import 'package:PiliPlus/services/content_guard/policy/rule_ast.dart';

/// What a card's [RuleCard.value] is matched against.
enum RuleCardKind { keyword, author }

/// What happens to content a card matches.
enum RuleCardAction { collapse, hide }

/// One user-authored rule card.
///
/// Not `const`: the invariants below throw, and a const constructor cannot
/// carry a body — `assert` would enforce them only in checked builds and vanish
/// in release, which is exactly where a malformed card would then reach the
/// engine.
final class RuleCard {
  RuleCard({
    required String id,
    required this.kind,
    required String value,
    required this.action,
    this.enabled = true,
    String? label,
  }) : id = _requiredText(id, maxIdRunes, 'id'),
       value = _requiredText(value, maxValueRunes, 'value'),
       label = _optionalText(label, maxLabelRunes, 'label');

  /// Longest accepted [id], in runes.
  static const int maxIdRunes = 64;

  /// Longest accepted [value], in runes.
  static const int maxValueRunes = 100;

  /// Longest accepted [label], in runes.
  static const int maxLabelRunes = 60;

  /// How many cards one stored list may hold. A list that grows past this is a
  /// write the user did not make, so [decodeList] rejects it whole instead of
  /// loading a prefix.
  static const int maxCards = 200;

  /// Prefix every translated [RuleDefinition.id] carries.
  static const String ruleIdPrefix = 'card.';

  /// Reason code a translated rule reports. The banner translates only
  /// `static_reply.<code>`, so this code renders as the generic collapse text.
  static const String reasonCode = 'user_rule';

  /// Wire version of both the card object and the list envelope.
  static const int wireSchemaVersion = 1;

  /// Stable id, `card.1` shaped. Survives edits so a trace can name the card.
  final String id;

  /// Whether the card participates. A disabled card is kept and shown, never
  /// evaluated and never silently dropped.
  final bool enabled;

  final RuleCardKind kind;

  /// The literal this card matches.
  ///
  /// For [RuleCardKind.keyword] this is a plain substring — the text is compared
  /// literally, case-sensitively, with no regular-expression, glob or word-boundary
  /// semantics. For [RuleCardKind.author] it is a BiliBili mid, compared exactly.
  /// Stored trimmed: whitespace carried over from a form field would make a
  /// keyword that can never match the short text the user meant.
  final String value;

  final RuleCardAction action;

  /// Optional human note. Display only: it takes no part in matching.
  final String? label;

  /// Encodes this card at [wireSchemaVersion].
  Map<String, Object?> toJson() => <String, Object?>{
    _keySchemaVersion: wireSchemaVersion,
    _keyId: id,
    _keyEnabled: enabled,
    _keyKind: kind.name,
    _keyValue: value,
    _keyAction: action.name,
    if (label != null) _keyLabel: label,
  };

  /// Decodes one card, or returns null for anything this build cannot interpret.
  ///
  /// Bad data is never thrown out of here: storage is written by other versions
  /// and by no one's supervision, so the caller gets "unreadable" and decides.
  /// An **unknown key is a rejection**, not something to ignore: a card carrying
  /// a field this build does not know was written by another schema version, and
  /// reading it under the current rules would silently drop that field — the
  /// user would see a card that behaves differently from the one that was saved.
  static RuleCard? fromJson(Object? raw) {
    try {
      final map = _asStringKeyedMap(raw);
      if (map == null) return null;
      if (!_keysWithin(map, _cardKeys)) return null;
      if (!_hasAll(map, _cardRequiredKeys)) return null;
      if (map[_keySchemaVersion] != wireSchemaVersion) return null;
      final idRaw = map[_keyId];
      final enabledRaw = map[_keyEnabled];
      final kindRaw = map[_keyKind];
      final valueRaw = map[_keyValue];
      final actionRaw = map[_keyAction];
      final labelRaw = map[_keyLabel];
      if (idRaw is! String ||
          enabledRaw is! bool ||
          kindRaw is! String ||
          valueRaw is! String ||
          actionRaw is! String) {
        return null;
      }
      if (labelRaw != null && labelRaw is! String) return null;
      final kind = RuleCardKind.values.asNameMap()[kindRaw];
      final action = RuleCardAction.values.asNameMap()[actionRaw];
      if (kind == null || action == null) return null;
      return RuleCard(
        id: idRaw,
        enabled: enabledRaw,
        kind: kind,
        value: valueRaw,
        action: action,
        label: labelRaw as String?,
      );
    } catch (_) {
      return null;
    }
  }

  /// Encodes a whole list as `{"schemaVersion": 1, "cards": [...]}`.
  static String encodeList(List<RuleCard> cards) => jsonEncode(<String, Object?>{
    _keySchemaVersion: wireSchemaVersion,
    _keyCards: <Object?>[for (final card in cards) card.toJson()],
  });

  /// Decodes a stored list, or returns null for anything it cannot read whole.
  ///
  /// One unreadable card rejects the **entire** list. Skipping the bad element
  /// would look identical to the user deleting a rule: the card would be gone
  /// from the settings page while the stored text still contains it.
  static List<RuleCard>? decodeList(Object? raw) {
    try {
      final Object? decoded = raw is String ? jsonDecode(raw) : raw;
      final map = _asStringKeyedMap(decoded);
      if (map == null) return null;
      if (!_keysWithin(map, _listKeys)) return null;
      if (!_hasAll(map, _listRequiredKeys)) return null;
      if (map[_keySchemaVersion] != wireSchemaVersion) return null;
      final cardsRaw = map[_keyCards];
      if (cardsRaw is! List) return null;
      if (cardsRaw.length > maxCards) return null;
      final cards = <RuleCard>[];
      for (final element in cardsRaw) {
        final card = RuleCard.fromJson(element);
        if (card == null) return null;
        cards.add(card);
      }
      return List<RuleCard>.unmodifiable(cards);
    } catch (_) {
      return null;
    }
  }

  /// Translates this card into a rule the policy engine can evaluate.
  ///
  /// [attributeViolation] is pinned to false, and that is the load-bearing part
  /// of this mapping: a rule says "I do not want to read this" about **content**,
  /// never about the person who wrote it. Feeding a keyword card into the
  /// violation ledger or the blacklist-suggestion machine would turn a private
  /// reading preference into an accusation against an author.
  ///
  /// Both unresolved actions are [ContinueAction]: a field this build cannot
  /// read means the card does not speak, so the row stays exactly as the other
  /// rules left it. Folding "unknown" into "matched" would hide content the
  /// engine never actually found.
  RuleDefinition toRuleDefinition({required int schemaVersion}) {
    // Both operands are scalars, not one-element lists: `contains` and `equals`
    // are not list operators (`CompareOperator.isListOperator` covers only
    // `inList`/`notInList`), and the evaluator reads a non-list operand as
    // `literal is String ? literal : null`. A list literal would therefore
    // evaluate to "no literal" and the card would never match anything.
    final RuleNode when = switch (kind) {
      RuleCardKind.keyword => CompareNode(
        field: RuleField.text,
        operator: CompareOperator.contains,
        value: value,
      ),
      RuleCardKind.author => CompareNode(
        field: RuleField.authorUid,
        operator: CompareOperator.equals,
        value: value,
      ),
    };
    final RuleAction then = switch (action) {
      RuleCardAction.collapse => const CollapseAction(reasonCode: reasonCode),
      RuleCardAction.hide => const HideAction(reasonCode: reasonCode),
    };
    return RuleDefinition(
      schemaVersion: schemaVersion,
      id: '$ruleIdPrefix$id',
      when: when,
      then: then,
      unknownAction: const ContinueAction(),
      errorAction: const ContinueAction(),
      attributeViolation: false,
      enabled: enabled,
      priority: 0,
      group: RuleDefinition.defaultGroup,
      migration: const <String>[],
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RuleCard &&
      other.id == id &&
      other.enabled == enabled &&
      other.kind == kind &&
      other.value == value &&
      other.action == action &&
      other.label == label;

  @override
  int get hashCode => Object.hash(id, enabled, kind, value, action, label);

  /// Names the card without repeating [value]: a keyword is user text that may
  /// be a name, a slur they are tired of, or something about their health, and
  /// this string ends up in logs and crash reports.
  @override
  String toString() =>
      'RuleCard($id, ${kind.name}, ${action.name}, enabled: $enabled, '
      'value: ${value.runes.length} runes)';
}

const String _keySchemaVersion = 'schemaVersion';
const String _keyId = 'id';
const String _keyEnabled = 'enabled';
const String _keyKind = 'kind';
const String _keyValue = 'value';
const String _keyAction = 'action';
const String _keyLabel = 'label';
const String _keyCards = 'cards';

const Set<String> _cardKeys = <String>{
  _keySchemaVersion,
  _keyId,
  _keyEnabled,
  _keyKind,
  _keyValue,
  _keyAction,
  _keyLabel,
};

const Set<String> _cardRequiredKeys = <String>{
  _keySchemaVersion,
  _keyId,
  _keyEnabled,
  _keyKind,
  _keyValue,
  _keyAction,
};

const Set<String> _listKeys = <String>{_keySchemaVersion, _keyCards};

const Set<String> _listRequiredKeys = <String>{_keySchemaVersion, _keyCards};

/// Trims [raw], then rejects a blank or over-long result.
///
/// Over-length throws instead of truncating: a truncated keyword would make the
/// form show the user's text A while the engine matched B, and nothing in the UI
/// would ever reveal the difference. The thrown message therefore carries the
/// measured length but never [raw] — a keyword is exactly the kind of user text
/// that must not reach a log.
String _requiredText(String raw, int limit, String field) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError('$field must not be blank after trimming');
  }
  final runes = trimmed.runes.length;
  if (runes > limit) {
    throw ArgumentError('$field is $runes runes, the limit is $limit');
  }
  return trimmed;
}

/// Trims [raw] and collapses a blank result to null; rejects an over-long note.
String? _optionalText(String? raw, int limit, String field) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final runes = trimmed.runes.length;
  if (runes > limit) {
    throw ArgumentError('$field is $runes runes, the limit is $limit');
  }
  return trimmed;
}

/// Reads [raw] as a string-keyed map, or null. A non-string key rejects the
/// document rather than being stringified: it did not come from this schema.
Map<String, Object?>? _asStringKeyedMap(Object? raw) {
  if (raw is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) return null;
    result[key] = entry.value;
  }
  return result;
}

bool _keysWithin(Map<String, Object?> map, Set<String> allowed) {
  for (final key in map.keys) {
    if (!allowed.contains(key)) return false;
  }
  return true;
}

bool _hasAll(Map<String, Object?> map, Set<String> required) {
  for (final key in required) {
    if (!map.containsKey(key)) return false;
  }
  return true;
}
