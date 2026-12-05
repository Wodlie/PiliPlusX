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
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Map-backed [KeyValueStore] that counts writes and deletes.
///
/// The counters are what makes "this call touched nothing" testable: a refused
/// mutation has to be observable as an absence of writes, not merely as an
/// unchanged value.
final class _CountingStore implements KeyValueStore {
  _CountingStore([Map<String, Object?>? initial]) {
    if (initial != null) {
      values.addAll(initial);
    }
  }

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

/// Two accounts sharing one store: every scope assertion needs a neighbour.
const AccountScope _accountA = AccountScope(id: 'acc-a', isGuest: true);
const AccountScope _accountB = AccountScope(id: 'acc-b', isGuest: true);

/// The one key the card document may occupy for [account].
String _documentKey(String scopeId) =>
    ContentGuardStorageKeys.entry(
      ContentGuardStorageKeys.rules,
      scopeId,
      RuleCardRepository.documentId,
    );

/// A corrupted payload: JSON this build cannot parse at all.
const String _unparsable = '{"schemaVersion": 1, "cards": [ {"id": ';

/// A corrupted payload that parses but belongs to another schema version.
const String _foreignVersion = '{"schemaVersion": 2, "cards": []}';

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
  bool enabled = true,
  String? label,
}) => RuleCard(
  id: id,
  kind: RuleCardKind.author,
  value: value,
  action: RuleCardAction.hide,
  enabled: enabled,
  label: label,
);

/// A card list at the storage cap.
List<RuleCard> _cardsAtCap() => <RuleCard>[
  for (var index = 0; index < RuleCard.maxCards; index++)
    _keyword(id: 'card.$index', value: '$index'),
];

/// Real [PolicyEngine] with no operators registered: a card rule compares
/// content fields only, so the resolver is genuinely never asked for one.
final class _NoOperatorResolver implements FilterOperatorResolver {
  const _NoOperatorResolver();

  @override
  FilterOperator? resolve(String operatorId) => null;
}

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
    account: _accountA,
    context: ContentContext.empty,
    contentVersion: 'v1',
  ),
  runContext: const OperatorRunContext(
    account: _accountA,
    ruleVersion: '1',
    generation: 1,
  ),
);

/// Runs one rule through the real engine and returns the trace.
Future<PolicyTrace> _evaluate(RuleDefinition rule, PolicyRequest request) =>
    PolicyEngine(<RuleDefinition>[rule], const _NoOperatorResolver()).evaluate(
      request,
    );

void main() {
  group('reading a stored document', () {
    test('absent_scope_reads_empty', () {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);

      final document = repository.read();

      expect(document.status, RuleCardLoadStatus.absent);
      expect(document.cards, isEmpty);
      expect(store.puts, 0, reason: 'a read must not write');
      expect(store.deletes, 0);
    });

    test('roundtrip_preserves_cards', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      final cards = <RuleCard>[
        _keyword(),
        _keyword(id: 'card.3', enabled: false, label: '备注'),
        _author(),
        _author(id: 'card.4', value: '999'),
        _keyword(value: '😀 emoji 与空白内部保留'),
      ];

      await repository.write(cards);
      final document = repository.read();

      expect(store.puts, 1, reason: 'the whole list is one document');
      expect(document.status, RuleCardLoadStatus.ok);
      expect(document.cards, equals(cards));
      // Spot-checked by field as well, so a broken list decoder cannot hide
      // behind an equally broken equality: the unlabelled cards must come back
      // unlabelled, not with an empty-string note.
      expect(document.cards[0].label, isNull);
      expect(document.cards[3].label, isNull);
      expect(document.cards[1].label, '备注');
    });

    test('document_lives_under_the_cards_key', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);

      await repository.write(<RuleCard>[_keyword()]);

      expect(store.keys(), <String>[_documentKey('acc-a')]);
      expect(_documentKey('acc-a'), 'contentGuard.rules.acc-a.cards');
      expect(
        ContentGuardStorageKeys.idOf(
          ContentGuardStorageKeys.rules,
          'acc-a',
          _documentKey('acc-a'),
        ),
        RuleCardRepository.documentId,
      );
      expect(jsonDecode(store.values[_documentKey('acc-a')]! as String), isA<Map<String, Object?>>());
    });

    test('corrupt_document_is_reported_not_thrown', () {
      for (final payload in <String>[_unparsable, _foreignVersion, '']) {
        final store = _CountingStore(<String, Object?>{
          _documentKey('acc-a'): payload,
        });
        final repository = RuleCardRepository(store: store, account: _accountA);

        final document = repository.read();

        expect(document.status, RuleCardLoadStatus.corrupt, reason: payload);
        expect(document.cards, isEmpty);
        expect(store.puts, 0);
        expect(store.deletes, 0);
        expect(store.values[_documentKey('acc-a')], payload, reason: 'untouched');
      }
    });

    test('corrupt_document_is_never_overwritten', () async {
      final store = _CountingStore(<String, Object?>{
        _documentKey('acc-a'): _unparsable,
      });
      final repository = RuleCardRepository(store: store, account: _accountA);

      await repository.upsert(_keyword(id: 'card.new'));
      final enabled = await repository.setEnabled('card.1', false);
      final removed = await repository.remove('card.1');

      expect(enabled, isFalse);
      expect(removed, isFalse);
      expect(store.puts, 0, reason: 'nothing may overwrite unreadable data');
      expect(store.deletes, 0);
      expect(store.values[_documentKey('acc-a')], _unparsable);
      expect(repository.read().status, RuleCardLoadStatus.corrupt);
    });
  });

  group('mutation', () {
    test('upsert_replaces_in_place', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[
        _keyword(id: 'card.a', value: '甲'),
        _keyword(id: 'card.b', value: '乙'),
        _keyword(id: 'card.c', value: '丙'),
      ]);

      await repository.upsert(_keyword(id: 'card.b', value: '乙改', label: '改'));

      final cards = repository.read().cards;
      expect(cards.map((card) => card.id), <String>['card.a', 'card.b', 'card.c']);
      expect(cards[1].value, '乙改');
      expect(cards[1].label, '改');
      expect(cards.length, 3, reason: 'replace, never append a twin');
      expect(store.puts, 2);
    });

    test('upsert_appends_new', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[_keyword(id: 'card.a'), _author(id: 'card.b')]);

      await repository.upsert(_keyword(id: 'card.c', value: '新'));

      expect(
        repository.read().cards.map((card) => card.id),
        <String>['card.a', 'card.b', 'card.c'],
      );
    });

    test('upsert_into_an_absent_scope_creates_the_document', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);

      await repository.upsert(_keyword(id: 'card.a'));

      expect(repository.read().status, RuleCardLoadStatus.ok);
      expect(repository.read().cards.single.id, 'card.a');
    });

    test('remove_absent_returns_false_without_writing', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[_keyword(id: 'card.a')]);
      final putsBefore = store.puts;

      final removed = await repository.remove('card.missing');

      expect(removed, isFalse);
      expect(store.puts, putsBefore, reason: 'a miss must not rewrite the list');
      expect(store.deletes, 0);
      expect(repository.read().cards.single.id, 'card.a');
    });

    test('remove_drops_only_that_card', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[
        _keyword(id: 'card.a'),
        _keyword(id: 'card.b'),
        _keyword(id: 'card.c'),
      ]);

      expect(await repository.remove('card.b'), isTrue);

      expect(
        repository.read().cards.map((card) => card.id),
        <String>['card.a', 'card.c'],
      );
      expect(await repository.remove('card.b'), isFalse);
    });

    test('setEnabled_absent_returns_false', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[_keyword(id: 'card.a')]);
      final putsBefore = store.puts;

      final changed = await repository.setEnabled('card.missing', false);

      expect(changed, isFalse);
      expect(store.puts, putsBefore);
      expect(repository.read().cards.single.enabled, isTrue);
    });

    test('setEnabled_flips_without_moving_the_card', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[
        _keyword(id: 'card.a'),
        _keyword(id: 'card.b', label: '注'),
        _author(id: 'card.c'),
      ]);

      expect(await repository.setEnabled('card.b', false), isTrue);
      final disabled = repository.read().cards[1];
      expect(disabled.id, 'card.b');
      expect(disabled.enabled, isFalse);
      expect(disabled.label, '注', reason: 'disabling keeps the note');
      expect(disabled.value, '广告');

      final putsBefore = store.puts;
      expect(await repository.setEnabled('card.b', false), isTrue);
      expect(store.puts, putsBefore, reason: 'no state change, no write');
    });

    test('list_cap_throws', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);

      await repository.write(_cardsAtCap());
      expect(repository.read().cards.length, RuleCard.maxCards);
      final putsBefore = store.puts;

      final overCap = <RuleCard>[..._cardsAtCap(), _keyword(id: 'card.extra')];
      expect(
        () => repository.write(overCap),
        throwsArgumentError,
        reason: 'the cap is a rejection, never a truncated write',
      );
      expect(store.puts, putsBefore);
      expect(repository.read().cards.length, RuleCard.maxCards);
      await expectLater(repository.write(overCap), throwsArgumentError);
    });

    test('clear_forgets_the_document', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[_keyword()]);

      await repository.clear();

      expect(store.deletes, 1);
      expect(repository.read().status, RuleCardLoadStatus.absent);
      expect(repository.read().cards, isEmpty);
    });

    test('clear_also_drops_an_unreadable_document', () async {
      final store = _CountingStore(<String, Object?>{
        _documentKey('acc-a'): _unparsable,
      });
      final repository = RuleCardRepository(store: store, account: _accountA);

      await repository.clear();

      expect(store.puts, 0, reason: 'delete, never overwrite');
      expect(store.containsKey(_documentKey('acc-a')), isFalse);
      expect(repository.read().status, RuleCardLoadStatus.absent);
    });

    test('foreign_scope_is_invisible', () async {
      final store = _CountingStore();
      final repositoryA = RuleCardRepository(store: store, account: _accountA);
      final repositoryB = RuleCardRepository(store: store, account: _accountB);

      await repositoryA.write(<RuleCard>[_keyword(id: 'card.a')]);

      expect(repositoryB.read().status, RuleCardLoadStatus.absent);
      expect(repositoryB.read().cards, isEmpty);
      expect(await repositoryB.remove('card.a'), isFalse);
      expect((await repositoryB.setEnabled('card.a', false)), isFalse);

      await repositoryB.write(<RuleCard>[_author(id: 'card.b')]);

      // Exactly two documents and one per scope. Unordered on purpose: the
      // store is a map, so the key order is acc-a-then-acc-b (insertion), and
      // this assertion is about isolation, not about the order of two writes.
      expect(
        store.keys(),
        unorderedEquals(<String>[
          _documentKey('acc-b'),
          _documentKey('acc-a'),
        ]),
      );
      expect(repositoryA.read().cards.single.id, 'card.a');
      expect(repositoryB.read().cards.single.id, 'card.b');
    });
  });

  /// The point of the whole slice: a stored card has to change what the client
  /// shows. Every expectation below is a behaviour of the real [PolicyEngine]
  /// reached through the repository, not a shape of the decoded card.
  group('the stored card changes what the engine does', () {
    test('user_card_rule_actually_matches', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[
        _keyword(id: 'card.1', value: '广告'),
        _author(id: 'card.2', value: '12345'),
      ]);

      // Reading back out of storage is part of the assertion: a card the engine
      // only sees because a test held it in memory proves nothing about the file
      // this slice ships.
      final document = repository.read();
      expect(document.status, RuleCardLoadStatus.ok);
      final keywordRule = document.cards
          .firstWhere((card) => card.kind == RuleCardKind.keyword)
          .toRuleDefinition(schemaVersion: RuleSchema.currentSchemaVersion);
      final authorRule = document.cards
          .firstWhere((card) => card.kind == RuleCardKind.author)
          .toRuleDefinition(schemaVersion: RuleSchema.currentSchemaVersion);

      final hit = await _evaluate(keywordRule, _request(text: '这是广告，快跑'));
      expect(hit.rules.single.verdict, RuleVerdict.matched);
      expect(hit.rules.single.appliedAction, isA<CollapseAction>());
      expect(
        (hit.rules.single.appliedAction! as CollapseAction).reasonCode,
        RuleCard.reasonCode,
      );
      expect(hit.disposition, ContentDisposition.collapse);

      final miss = await _evaluate(keywordRule, _request(text: '这是一条正常评论'));
      expect(miss.rules.single.verdict, RuleVerdict.notMatched);
      expect(miss.rules.single.appliedAction, isNull);
      expect(miss.disposition, ContentDisposition.allow);

      final authorHit = await _evaluate(
        authorRule,
        _request(authorUid: '12345', text: '正常评论'),
      );
      expect(authorHit.rules.single.verdict, RuleVerdict.matched);
      expect(authorHit.rules.single.appliedAction, isA<HideAction>());
      expect(authorHit.disposition, ContentDisposition.hide);

      final authorMiss = await _evaluate(
        authorRule,
        _request(authorUid: '54321', text: '广告'),
      );
      expect(authorMiss.rules.single.verdict, RuleVerdict.notMatched);
      expect(authorMiss.disposition, ContentDisposition.allow);
    });

    test('a_card_disabled_in_storage_stops_firing', () async {
      final store = _CountingStore();
      final repository = RuleCardRepository(store: store, account: _accountA);
      await repository.write(<RuleCard>[_keyword(id: 'card.1', value: '广告')]);

      await repository.setEnabled('card.1', false);

      final rule = repository
          .read()
          .cards
          .single
          .toRuleDefinition(schemaVersion: RuleSchema.currentSchemaVersion);
      final trace = await _evaluate(rule, _request(text: '这是广告'));
      expect(trace.rules.single.verdict, RuleVerdict.disabled);
      expect(trace.disposition, ContentDisposition.allow);
    });
  });

  group('rawDocument fingerprint', () {
    test('absent_scope_fingerprints_as_null', () {
      final store = _CountingStore();
      final repo = RuleCardRepository(store: store, account: _accountA);
      expect(repo.rawDocument(), isNull);
      expect(store.puts, 0);
    });

    test('fingerprint_is_the_stored_string', () async {
      final store = _CountingStore();
      final repo = RuleCardRepository(store: store, account: _accountA);
      await repo.write(<RuleCard>[_keyword()]);
      expect(repo.rawDocument(), store.values[_documentKey(_accountA.id)]);
    });

    test('editing_a_card_moves_the_fingerprint', () async {
      final store = _CountingStore();
      final repo = RuleCardRepository(store: store, account: _accountA);
      await repo.write(<RuleCard>[_keyword(value: '广告')]);
      final before = repo.rawDocument();
      await repo.write(<RuleCard>[_keyword(value: '剧透')]);
      expect(repo.rawDocument(), isNot(before));
    });

    test('corrupt_and_absent_do_not_fingerprint_identically', () async {
      final store = _CountingStore({
        _documentKey(_accountA.id): _unparsable,
      });
      final repo = RuleCardRepository(store: store, account: _accountA);
      // Absent is null; a stored document fingerprints as its own bytes even
      // when this build cannot decode it, so repairing or deleting one is
      // observable as a change to the guard rather than as "still nothing here".
      expect(repo.rawDocument(), _unparsable);
      await repo.clear();
      expect(repo.rawDocument(), isNull);
    });

    test('a_non_string_value_is_reported_as_corrupt', () {
      final store = _CountingStore({_documentKey(_accountA.id): 42});
      final repo = RuleCardRepository(store: store, account: _accountA);
      expect(repo.rawDocument(), '!corrupt');
    });
  });
}
