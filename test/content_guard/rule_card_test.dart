import 'dart:convert';

import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/content_context.dart';
import 'package:PiliPlus/services/content_guard/model/content_types.dart';
import 'package:PiliPlus/services/content_guard/model/guard_content.dart';
import 'package:PiliPlus/services/content_guard/model/media_ref.dart';
import 'package:PiliPlus/services/content_guard/model/operator_status.dart';
import 'package:PiliPlus/services/content_guard/operator/filter_operator.dart';
import 'package:PiliPlus/services/content_guard/policy/policy_engine.dart';
import 'package:PiliPlus/services/content_guard/policy/policy_evaluator.dart';
import 'package:PiliPlus/services/content_guard/policy/policy_request.dart';
import 'package:PiliPlus/services/content_guard/policy/rule_ast.dart';
import 'package:PiliPlus/services/content_guard/policy/rule_schema.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card.dart';
import 'package:flutter_test/flutter_test.dart';

/// Real [PolicyEngine] with no operators registered: a card rule compares
/// content fields only, so the resolver is genuinely never asked for one.
final class _NoOperatorResolver implements FilterOperatorResolver {
  const _NoOperatorResolver();

  @override
  FilterOperator? resolve(String operatorId) => null;
}

const AccountScope _scope = AccountScope(id: 'acc', isGuest: true);

PolicyRequest _request({String? text, String? authorUid}) => PolicyRequest(
  content: GuardContent(
    contentId: '1',
    contentType: ContentType.comment,
    surface: ContentSurface.rootComments,
    occurrenceKey: '1',
    authorUid: authorUid,
    parentId: null,
    text: text,
    title: null,
    tags: const <String>[],
    media: const <MediaRef>[],
    account: _scope,
    context: ContentContext.empty,
    contentVersion: 'v1',
  ),
  runContext: const OperatorRunContext(
    account: _scope,
    ruleVersion: '1',
    generation: 1,
  ),
);

/// Runs one card rule through the real engine and returns the trace.
Future<PolicyTrace> _evaluate(RuleDefinition rule, PolicyRequest request) =>
    PolicyEngine(<RuleDefinition>[rule], const _NoOperatorResolver()).evaluate(
      request,
    );

RuleCard _keyword({
  String id = 'card.1',
  String value = '广告',
  bool enabled = true,
  String? label,
}) => RuleCard(
  id: id,
  kind: RuleCardKind.keyword,
  value: value,
  action: RuleCardAction.collapse,
  enabled: enabled,
  label: label,
);

RuleCard _author({
  String id = 'card.2',
  String value = '12345',
  String? label,
}) => RuleCard(
  id: id,
  kind: RuleCardKind.author,
  value: value,
  action: RuleCardAction.hide,
  label: label,
);

/// A card map as storage would hand it back, with every wire member present.
Map<String, Object?> _cardMap({
  Object? schemaVersion = 1,
  Object? id = 'card.1',
  Object? enabled = true,
  Object? kind = 'keyword',
  Object? value = '广告',
  Object? action = 'collapse',
  bool withLabel = false,
}) => <String, Object?>{
  'schemaVersion': schemaVersion,
  'id': id,
  'enabled': enabled,
  'kind': kind,
  'value': value,
  'action': action,
  if (withLabel) 'label': '备注',
};

void main() {
  group('RuleCard value type', () {
    test('id, value and label are trimmed on construction', () {
      final card = RuleCard(
        id: '  card.1  ',
        kind: RuleCardKind.keyword,
        value: '  广告  ',
        action: RuleCardAction.collapse,
        label: '  很烦  ',
      );
      expect(card.id, 'card.1');
      expect(card.value, '广告');
      expect(card.label, '很烦');
    });

    test('blank_label_normalizes_to_null', () {
      expect(_keyword(label: '   ').label, isNull);
      expect(_keyword(label: '').label, isNull);
      expect(_keyword().label, isNull);
    });

    test('blank_id_throws', () {
      expect(
        () => RuleCard(
          id: '   ',
          kind: RuleCardKind.keyword,
          value: '广告',
          action: RuleCardAction.collapse,
        ),
        throwsArgumentError,
      );
      expect(
        () => RuleCard(
          id: '',
          kind: RuleCardKind.keyword,
          value: '广告',
          action: RuleCardAction.collapse,
        ),
        throwsArgumentError,
      );
    });

    test('blank_value_throws', () {
      expect(
        () => RuleCard(
          id: 'card.1',
          kind: RuleCardKind.keyword,
          value: '  ',
          action: RuleCardAction.collapse,
        ),
        throwsArgumentError,
      );
    });

    test('overlong_value_throws', () {
      // 100 runes is the cap; 101 is a rejection, never a silent truncation.
      final atCap = '词' * RuleCard.maxValueRunes;
      expect(_keyword(value: atCap).value, atCap);
      expect(
        () => _keyword(value: '词' * (RuleCard.maxValueRunes + 1)),
        throwsArgumentError,
      );
    });

    test('overlong_id_throws', () {
      expect(() => _keyword(id: 'a' * 65), throwsArgumentError);
      expect(_keyword(id: 'a' * 64).id, 'a' * 64);
    });

    test('overlong_label_throws', () {
      expect(
        () => _keyword(label: 'a' * (RuleCard.maxLabelRunes + 1)),
        throwsArgumentError,
      );
      expect(_keyword(label: 'a' * RuleCard.maxLabelRunes).label, isNotNull);
    });

    test('length_is_counted_in_runes_not_code_units', () {
      // One emoji is a single rune but two UTF-16 code units.
      final emojiAtCap = '😀' * RuleCard.maxValueRunes;
      expect(emojiAtCap.length, RuleCard.maxValueRunes * 2);
      expect(_keyword(value: emojiAtCap).value, emojiAtCap);
      expect(
        () => _keyword(value: '😀' * (RuleCard.maxValueRunes + 1)),
        throwsArgumentError,
      );
    });

    test('equality_and_hash_cover_every_field', () {
      final one = _keyword();
      final same = _keyword();
      expect(one, same);
      expect(one.hashCode, same.hashCode);

      final variants = <RuleCard>[
        _keyword(id: 'card.9'),
        _keyword(enabled: false),
        _keyword(label: '注'),
        _author(),
        RuleCard(
          id: 'card.1',
          kind: RuleCardKind.keyword,
          value: '广告',
          action: RuleCardAction.hide,
        ),
        _keyword(value: '刷屏'),
      ];
      for (final variant in variants) {
        expect(one, isNot(variant));
      }
    });

    test('toString_hides_the_value', () {
      const secret = '私密敏感词';
      final card = _keyword(value: secret);
      final text = card.toString();
      expect(text, contains(card.id));
      expect(text, contains('keyword'));
      expect(text, contains('collapse'));
      expect(text, contains('enabled: true'));
      expect(text, contains('runes'));
      expect(text, isNot(contains(secret)));
      // The length is what stays observable, for diagnosing wire problems.
      expect(text, contains('${secret.runes.length} runes'));
    });
  });

  group('strict encoding', () {
    test('toJson_emits_the_flat_wire_shape', () {
      expect(_keyword().toJson(), <String, Object?>{
        'schemaVersion': 1,
        'id': 'card.1',
        'enabled': true,
        'kind': 'keyword',
        'value': '广告',
        'action': 'collapse',
      });
      expect(_keyword(label: '注').toJson(), <String, Object?>{
        'schemaVersion': 1,
        'id': 'card.1',
        'enabled': true,
        'kind': 'keyword',
        'value': '广告',
        'action': 'collapse',
        'label': '注',
      });
    });

    test('roundtrip_preserves_every_field', () {
      final cards = <RuleCard>[
        _keyword(),
        _keyword(id: 'card.3', enabled: false, label: '备注'),
        _author(),
        _author(id: 'card.4', value: '999', label: '拉黑'),
        _keyword(value: '😀 emoji 与空白内部保留'),
      ];
      expect(RuleCard.decodeList(RuleCard.encodeList(cards)), equals(cards));
      for (final card in cards) {
        expect(RuleCard.fromJson(card.toJson()), equals(card));
      }
    });

    test('encodeList_writes_the_envelope', () {
      final decoded = jsonDecode(RuleCard.encodeList(<RuleCard>[_keyword()]));
      expect(decoded, isA<Map<String, Object?>>());
      final envelope = decoded! as Map<String, Object?>;
      expect(envelope['schemaVersion'], 1);
      expect(envelope['cards'], isA<List<Object?>>());
      expect(envelope.keys.toSet(), <String>{'schemaVersion', 'cards'});
    });

    test('unknown_key_is_rejected', () {
      final map = _cardMap(withLabel: true);
      map['futureField'] = true;
      expect(RuleCard.fromJson(map), isNull);
      expect(
        RuleCard.decodeList(<String, Object?>{
          'schemaVersion': 1,
          'cards': <Object?>[map],
        }),
        isNull,
      );
      expect(
        RuleCard.decodeList(<String, Object?>{
          'schemaVersion': 1,
          'cards': <Object?>[_keyword().toJson()],
          'extra': 1,
        }),
        isNull,
      );
    });

    test('unknown_enum_is_rejected', () {
      expect(RuleCard.fromJson(_cardMap(kind: 'regex')), isNull);
      expect(RuleCard.fromJson(_cardMap(action: 'mask')), isNull);
      expect(RuleCard.fromJson(_cardMap(kind: 'Keyword')), isNull);
    });

    test('missing_field_is_rejected', () {
      for (final key in <String>[
        'schemaVersion',
        'id',
        'enabled',
        'kind',
        'value',
        'action',
      ]) {
        final map = _cardMap()..remove(key);
        expect(RuleCard.fromJson(map), isNull, reason: 'missing $key');
      }
    });

    test('wrong_version_is_rejected', () {
      expect(RuleCard.fromJson(_cardMap(schemaVersion: 2)), isNull);
      expect(RuleCard.fromJson(_cardMap(schemaVersion: '1')), isNull);
      expect(
        RuleCard.decodeList(<String, Object?>{
          'schemaVersion': 2,
          'cards': <Object?>[],
        }),
        isNull,
      );
    });

    test('wrong_value_type_is_rejected', () {
      expect(RuleCard.fromJson(_cardMap(id: 1)), isNull);
      expect(RuleCard.fromJson(_cardMap(value: <Object?>['广告'])), isNull);
      expect(RuleCard.fromJson(_cardMap(enabled: 'true')), isNull);
      expect(RuleCard.fromJson(_cardMap(withLabel: true)..['label'] = 5), isNull);
    });

    test('non_json_is_rejected_without_throwing', () {
      for (final raw in <Object?>[
        null,
        '',
        'not json',
        '{',
        '[1,2,3]',
        42,
        true,
        <Object?>[],
        <Object?, Object?>{1: 'x'},
      ]) {
        expect(RuleCard.fromJson(raw), isNull);
        expect(RuleCard.decodeList(raw), isNull);
      }
    });

    test('one_bad_card_rejects_the_whole_list', () {
      final good = _keyword();
      final bad = <String, Object?>{..._keyword().toJson()}..['kind'] = 'glob';
      expect(
        RuleCard.decodeList(<String, Object?>{
          'schemaVersion': 1,
          'cards': <Object?>[good.toJson(), bad, _author().toJson()],
        }),
        isNull,
      );
      // The same list without the bad element decodes, which is what makes the
      // rejection about the element rather than about the document.
      expect(
        RuleCard.decodeList(<String, Object?>{
          'schemaVersion': 1,
          'cards': <Object?>[good.toJson(), _author().toJson()],
        }),
        hasLength(2),
      );
    });

    test('list_cap_is_enforced', () {
      final atCap = <RuleCard>[
        for (var index = 0; index < RuleCard.maxCards; index++)
          _keyword(id: 'card.$index', value: '$index'),
      ];
      expect(RuleCard.decodeList(RuleCard.encodeList(atCap)), hasLength(200));
      final overCap = <RuleCard>[
        for (var index = 0; index <= RuleCard.maxCards; index++)
          _keyword(id: 'card.$index', value: '$index'),
      ];
      expect(RuleCard.decodeList(RuleCard.encodeList(overCap)), isNull);
    });

    test('decoded_list_cannot_be_mutated_by_a_caller', () {
      final decoded = RuleCard.decodeList(RuleCard.encodeList(<RuleCard>[
        _keyword(),
      ]));
      expect(decoded, isNotNull);
      expect(
        () => decoded!.add(_author()),
        throwsUnsupportedError,
      );
    });
  });

  group('translation to a policy rule', () {
    test('keyword_maps_to_contains_on_text', () {
      final rule = _keyword(value: '  广告  ').toRuleDefinition(
        schemaVersion: 1,
      );
      expect(rule.id, 'card.card.1');
      expect(rule.schemaVersion, 1);
      expect(rule.when, isA<CompareNode>());
      final when = rule.when as CompareNode;
      expect(when.field, RuleField.text);
      expect(when.operator, CompareOperator.contains);
      expect(when.value, '广告');
      expect(when.operatorId, isNull);
    });

    test('author_maps_to_equals_on_author_uid', () {
      final rule = _author(value: '12345').toRuleDefinition(schemaVersion: 1);
      expect(rule.id, 'card.card.2');
      final when = rule.when as CompareNode;
      expect(when.field, RuleField.authorUid);
      expect(when.operator, CompareOperator.equals);
      expect(when.value, '12345');
      expect(when.operatorId, isNull);
    });

    test('collapse_and_hide_map_to_the_matching_action', () {
      final collapsed = _keyword().toRuleDefinition(schemaVersion: 1);
      expect(collapsed.then, isA<CollapseAction>());
      expect((collapsed.then as CollapseAction).reasonCode, 'user_rule');

      final hidden = _author().toRuleDefinition(schemaVersion: 1);
      expect(hidden.then, isA<HideAction>());
      expect((hidden.then as HideAction).reasonCode, 'user_rule');
    });

    test('unresolved_conditions_never_apply_the_card_action', () {
      final rule = _keyword().toRuleDefinition(schemaVersion: 3);
      expect(rule.unknownAction, isA<ContinueAction>());
      expect(rule.errorAction, isA<ContinueAction>());
    });

    test('user_rule_never_attributes_a_violation', () {
      for (final card in <RuleCard>[_keyword(), _author()]) {
        final rule = card.toRuleDefinition(schemaVersion: 1);
        expect(rule.attributeViolation, isFalse);
        expect(rule.then.isHidingAction, isTrue);
      }
    });

    test('translation_carries_the_remaining_rule_defaults', () {
      final enabled = _keyword(enabled: true).toRuleDefinition(schemaVersion: 1);
      final disabled = _keyword(enabled: false).toRuleDefinition(
        schemaVersion: 1,
      );
      for (final rule in <RuleDefinition>[enabled, disabled]) {
        expect(rule.priority, 0);
        expect(rule.group, RuleDefinition.defaultGroup);
        expect(rule.migration, isEmpty);
      }
      expect(enabled.enabled, isTrue);
      expect(disabled.enabled, isFalse);
    });

    test('translated_ids_stay_outside_the_static_rule_id_space', () {
      final rule = _keyword(id: 'card.1').toRuleDefinition(schemaVersion: 1);
      expect(rule.id, startsWith(RuleCard.ruleIdPrefix));
      expect(rule.id, isNot('card.1'));
    });

    test('translated_rule_survives_the_general_schema_roundtrip', () {
      // The general schema accepts a scalar operand and rejects a list one
      // ("expected a string, got a list"), so this is the cheap guard that the
      // card still exports to the format everything else stores.
      for (final card in <RuleCard>[_keyword(), _author()]) {
        final rule = card.toRuleDefinition(schemaVersion: 1);
        final decoded = RuleSchema.decode(RuleSchema.encode(rule));
        expect(decoded.id, rule.id);
        expect((decoded.when as CompareNode).value, card.value);
      }
    });
  });

  /// A card's rule is only worth anything if the engine fires it.
  ///
  /// Every expectation below is a behaviour of the real [PolicyEngine], not a
  /// shape of the AST: the mapping this slice started from produced a
  /// well-formed CompareNode whose operand was a one-element list, and such a
  /// rule never matched anything at all. A shape assertion stayed green through
  /// that bug; user_rule_actually_matches_content is red under it, which is
  /// exactly what makes it worth writing.
  group('translated rule really matches content', () {
    test('user_rule_actually_matches_content', () async {
      // keyword: substring of the text, then collapsed.
      final collapse = await _evaluate(
        _keyword(value: '广告').toRuleDefinition(schemaVersion: 1),
        _request(text: '这是广告，快跑'),
      );
      expect(collapse.rules.single.verdict, RuleVerdict.matched);
      expect(collapse.rules.single.appliedAction, isA<CollapseAction>());
      expect(
        (collapse.rules.single.appliedAction! as CollapseAction).reasonCode,
        'user_rule',
      );
      expect(collapse.disposition, ContentDisposition.collapse);

      // author: exact mid, then hidden.
      final hide = await _evaluate(
        _author(value: '12345').toRuleDefinition(schemaVersion: 1),
        _request(authorUid: '12345', text: '正常评论'),
      );
      expect(hide.rules.single.verdict, RuleVerdict.matched);
      expect(hide.rules.single.appliedAction, isA<HideAction>());
      expect(hide.disposition, ContentDisposition.hide);
    });

    test('user_rule_does_not_match_other_content', () async {
      // keyword absent from the text: the row is left alone.
      final otherText = await _evaluate(
        _keyword(value: '广告').toRuleDefinition(schemaVersion: 1),
        _request(text: '这是一条正常评论'),
      );
      expect(otherText.rules.single.verdict, RuleVerdict.notMatched);
      expect(otherText.rules.single.appliedAction, isNull);
      expect(otherText.disposition, ContentDisposition.allow);

      // a different author is not the card's author.
      final otherAuthor = await _evaluate(
        _author(value: '12345').toRuleDefinition(schemaVersion: 1),
        _request(authorUid: '54321', text: '广告'),
      );
      expect(otherAuthor.rules.single.verdict, RuleVerdict.notMatched);
      expect(otherAuthor.disposition, ContentDisposition.allow);

      // a keyword card does not read the author field, and vice versa.
      final wrongField = await _evaluate(
        _keyword(value: '12345').toRuleDefinition(schemaVersion: 1),
        _request(authorUid: '12345', text: '正文里没有那个数字'),
      );
      expect(wrongField.rules.single.verdict, RuleVerdict.notMatched);
    });

    test('a_disabled_card_never_fires', () async {
      final trace = await _evaluate(
        _keyword(value: '广告', enabled: false).toRuleDefinition(
          schemaVersion: 1,
        ),
        _request(text: '这是广告'),
      );
      expect(trace.rules.single.verdict, RuleVerdict.disabled);
      expect(trace.disposition, ContentDisposition.allow);
    });

    test('a_match_still_attributes_no_violation', () async {
      final trace = await _evaluate(
        _author(value: '12345').toRuleDefinition(schemaVersion: 1),
        _request(authorUid: '12345'),
      );
      expect(trace.rules.single.verdict, RuleVerdict.matched);
      expect(trace.rules.single.rule.attributeViolation, isFalse);
    });
  });
}
