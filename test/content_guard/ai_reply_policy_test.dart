import 'package:PiliPlus/services/content_guard/decision/decision_composer.dart';
import 'package:PiliPlus/services/content_guard/decision/decision_precedence.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/content_context.dart';
import 'package:PiliPlus/services/content_guard/model/content_presentation.dart';
import 'package:PiliPlus/services/content_guard/model/content_types.dart';
import 'package:PiliPlus/services/content_guard/model/filter_evidence.dart';
import 'package:PiliPlus/services/content_guard/model/filter_result.dart';
import 'package:PiliPlus/services/content_guard/model/guard_content.dart';
import 'package:PiliPlus/services/content_guard/model/media_ref.dart';
import 'package:PiliPlus/services/content_guard/model/operator_status.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';
import 'package:PiliPlus/services/content_guard/operator/filter_operator.dart';
import 'package:PiliPlus/services/content_guard/operator/operator_registry.dart';
import 'package:PiliPlus/services/content_guard/policy/policy_engine.dart';
import 'package:PiliPlus/services/content_guard/policy/policy_evaluator.dart';
import 'package:PiliPlus/services/content_guard/policy/policy_request.dart';
import 'package:PiliPlus/services/content_guard/policy/rule_ast.dart';
import 'package:PiliPlus/services/content_guard/presenter/content_presenter.dart';
import 'package:PiliPlus/services/content_guard/presenter/reply_presentation.dart';
import 'package:PiliPlus/services/content_guard/slice/content_guard_pipeline.dart';
import 'package:PiliPlus/services/content_guard/source/ai_verdict_source.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/services/content_guard/suggestion/blacklist_suggestion_machine.dart';
import 'package:PiliPlus/services/content_guard/violation/violation_ledger.dart';
import 'package:PiliPlus/services/content_guard/violation/violation_record.dart';
import 'package:flutter_test/flutter_test.dart';

/// Map-backed [KeyValueStore]. No Hive, no Flutter binding.
final class _FakeKeyValueStore implements KeyValueStore {
  final Map<String, Object?> values = <String, Object?>{};

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }

  @override
  Iterable<String> keys() => values.keys.toList(growable: false);

  @override
  bool containsKey(String key) => values.containsKey(key);
}

/// A resolver with no operator at all: every id it is asked for becomes an
/// error verdict, which is how an unresolved rule is produced below.
final class _NoOperatorResolver implements FilterOperatorResolver {
  const _NoOperatorResolver();

  @override
  FilterOperator? resolve(String operatorId) => null;
}

/// One operator that always positively matches. It carries no attribution
/// opinion of its own: whether a match may be attributed is the rule's flag.
final class _AlwaysMatchedOperator implements FilterOperator {
  @override
  String get id => 'test.agent.always';

  @override
  Set<ContentType> get supportedContentTypes => const <ContentType>{
    ContentType.comment,
  };

  @override
  Set<MediaType> get supportedMediaTypes => const <MediaType>{};

  @override
  Set<ContentInput> get requiredInputs => const <ContentInput>{};

  @override
  bool get needsNetwork => false;

  @override
  bool get needsLocalInference => false;

  @override
  bool get batchable => false;

  @override
  OperatorAvailability availability = const OperatorAvailability(
    state: OperatorInitState.ready,
  );

  @override
  Future<void> initialize(OperatorInitContext context) async {}

  @override
  Future<FilterResult> evaluate(
    GuardContent content,
    OperatorRunContext context,
  ) async => FilterResult(
    operatorId: id,
    status: FilterStatus.matched,
    reasonCode: 'test.agent.hit',
    explanation: null,
    evidence: const <FilterEvidence>[],
  );

  @override
  Future<List<FilterResult>> evaluateBatch(
    List<GuardContent> contents,
    OperatorRunContext context,
  ) => Future.wait(contents.map((content) => evaluate(content, context)));
}

const AccountScope _scope = AccountScope(id: 'cgs1_ai_policy', isGuest: true);

const int _nowMs = 1700000000000;

GuardContent _comment(
  String id, {
  List<String> tags = const <String>[],
}) => GuardContent(
  contentId: id,
  contentType: ContentType.comment,
  surface: ContentSurface.rootComments,
  occurrenceKey: id,
  authorUid: '9001',
  parentId: null,
  text: 'comment body',
  title: null,
  tags: tags,
  media: const <MediaRef>[],
  account: _scope,
  context: ContentContext.empty,
  contentVersion: 'v1',
);

OperatorRunContext _runContext() => const OperatorRunContext(
  account: _scope,
  ruleVersion: 'test-rules',
  generation: 1,
);

DecisionComposerOutput _compose(
  PolicyTrace trace, {
  GuardContent? content,
  ManualOverride manualOverride = ManualOverride.none,
}) => const DefaultDecisionComposer().compose(
  content: content ?? _comment('1'),
  trace: trace,
  manualOverride: manualOverride,
  authorWhitelisted: false,
  authorFollowed: false,
);

/// A rule whose only job is to make the pass unresolved while hiding nothing,
/// so a de-emphasised decision can be observed next to it.
RuleDefinition _unresolvedRule() => const RuleDefinition(
  schemaVersion: 1,
  id: 'test.unresolved.probe',
  when: OperatorNode(operatorId: 'test.agent.missing'),
  then: ContinueAction(),
  unknownAction: ContinueAction(),
  errorAction: ContinueAction(),
);

/// The static-shaped rule the AI rules must never disturb.
RuleDefinition _staticRule() => const RuleDefinition(
  schemaVersion: 1,
  id: 'static.reply.demo.collapse',
  when: CompareNode(
    field: RuleField.tags,
    operator: CompareOperator.inList,
    value: <Object?>['demo.flag'],
  ),
  then: CollapseAction(reasonCode: 'static_reply.demo'),
  unknownAction: ContinueAction(),
  errorAction: ContinueAction(),
  attributeViolation: true,
);

/// A rule that attributes the collapse it applies — the shape the ledger
/// records and the AI signal must never reach.
RuleDefinition _attributingRule() => const RuleDefinition(
  schemaVersion: 1,
  id: 'test.agent.collapse',
  when: OperatorNode(operatorId: 'test.agent.always'),
  then: CollapseAction(reasonCode: 'test.agent.hit'),
  unknownAction: ContinueAction(),
  errorAction: ContinueAction(),
  attributeViolation: true,
);

/// One composed decision plus the comment row derived from it.
RenderedReply _rendered(
  GuardContent content,
  DecisionComposerOutput decision,
) => RenderedReply(
  decision: decision,
  presentation: ReplyPresentation.fromContentPresentation(
    const ContentPresenter().presentContent(
      content: content,
      decision: decision,
      generation: 1,
    ),
    contentVersion: content.contentVersion,
  ),
);

final class RenderedReply {
  const RenderedReply({required this.decision, required this.presentation});

  final DecisionComposerOutput decision;
  final ReplyPresentation presentation;
}

void main() {
  group('AiVerdictSource – the verdict-to-tag table', () {
    test('input_tags_match_the_three_by_three_table', () {
      // low confidence never changes anything, in either direction.
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.allow,
          confidence: AiConfidence.low,
        ),
        isEmpty,
      );
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.suspect,
          confidence: AiConfidence.low,
        ),
        isEmpty,
      );
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.block,
          confidence: AiConfidence.low,
        ),
        isEmpty,
      );
      // medium: a block is still only a hedge, never a collapse.
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.allow,
          confidence: AiConfidence.medium,
        ),
        isEmpty,
      );
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.suspect,
          confidence: AiConfidence.medium,
        ),
        <String>[AiVerdictSource.inputDeemphasize],
      );
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.block,
          confidence: AiConfidence.medium,
        ),
        <String>[AiVerdictSource.inputDeemphasize],
      );
      // high: only a confident block may collapse a row.
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.allow,
          confidence: AiConfidence.high,
        ),
        isEmpty,
      );
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.suspect,
          confidence: AiConfidence.high,
        ),
        <String>[AiVerdictSource.inputDeemphasize],
      );
      expect(
        AiVerdictSource.inputTagsFor(
          verdict: AiVerdict.block,
          confidence: AiConfidence.high,
        ),
        <String>[AiVerdictSource.inputCollapse],
      );
      // Restated as whole rows: an allow contributes nothing at any
      // confidence, so it stays the sixth row of the same table.
      for (final AiConfidence confidence in AiConfidence.values) {
        expect(
          AiVerdictSource.inputTagsFor(
            verdict: AiVerdict.allow,
            confidence: confidence,
          ),
          isEmpty,
          reason: 'allow must not leave a tag at ${confidence.name}',
        );
      }
    });

    test('the constants are the frozen wire spellings', () {
      expect(AiVerdictSource.inputCollapse, 'ai.reply.input.collapse');
      expect(AiVerdictSource.inputDeemphasize, 'ai.reply.input.deemphasize');
      expect(AiVerdictSource.deemphasizedTag, 'ai.reply.deemphasized');
      expect(AiVerdictSource.collapseReasonCode, 'ai_reply.block');
    });
  });

  group('AiVerdictSource – the rules it contributes', () {
    test('rules_never_attribute_a_violation', () {
      final List<RuleDefinition> rules = const AiVerdictSource().createRules();
      expect(rules, hasLength(2));
      expect(
        rules.map((RuleDefinition rule) => rule.id).toList(),
        <String>['ai.reply.collapse.high', 'ai.reply.deemphasize'],
      );
      for (final RuleDefinition rule in rules) {
        expect(
          rule.attributeViolation,
          isFalse,
          reason: '${rule.id} must never accuse the author',
        );
        expect(
          rule.unknownAction,
          isA<ContinueAction>(),
          reason: '${rule.id} unknownAction',
        );
        expect(
          rule.errorAction,
          isA<ContinueAction>(),
          reason: '${rule.id} errorAction',
        );
        expect(
          rule.unknownAction.actionType,
          RuleActionTypes.continueRule,
        );
        expect(rule.errorAction.actionType, RuleActionTypes.continueRule);
        // A plain tags comparison: no operator is dispatched, so a missing
        // capability can never turn this into an unresolved verdict.
        expect(rule.when, isA<CompareNode>());
        final CompareNode compare = rule.when as CompareNode;
        expect(compare.field, RuleField.tags);
        expect(compare.operator, CompareOperator.inList);
        expect(compare.operatorId, isNull);
      }
      // Each rule reads exactly the one input tag it documents.
      expect(
        (rules[0].when as CompareNode).value! as List<Object?>,
        <Object?>[AiVerdictSource.inputCollapse],
      );
      expect(
        (rules[1].when as CompareNode).value! as List<Object?>,
        <Object?>[AiVerdictSource.inputDeemphasize],
      );
      // A collapse with a stable reason code, and a tag marker.
      expect(
        rules[0].then,
        isA<CollapseAction>(),
      );
      expect(
        (rules[0].then as CollapseAction).reasonCode,
        AiVerdictSource.collapseReasonCode,
      );
      expect(rules[1].then, isA<SetTagAction>());
      expect(
        (rules[1].then as SetTagAction).tag,
        AiVerdictSource.deemphasizedTag,
      );
      // The list cannot be extended by a caller.
      expect(
        () => rules.add(_staticRule()),
        throwsUnsupportedError,
      );
    });
  });

  group('AI rules leave a static decision alone', () {
    test('no_ai_input_preserves_static_decision', () async {
      final List<RuleDefinition> aiRules = const AiVerdictSource().createRules();
      final RuleDefinition staticRule = _staticRule();
      final GuardContent content = _comment(
        '1',
        tags: const <String>['demo.flag'],
      );
      final PolicyRequest request = PolicyRequest(
        content: content,
        runContext: _runContext(),
      );

      final PolicyTrace withAi = await PolicyEngine(<RuleDefinition>[
        ...aiRules,
        staticRule,
      ], const _NoOperatorResolver()).evaluate(request);
      final PolicyTrace withoutAi = await PolicyEngine(<RuleDefinition>[
        staticRule,
      ], const _NoOperatorResolver()).evaluate(request);

      // The AI conditions are positively unsatisfied on content carrying no AI
      // tag — not unknown, not an error, and never a match. That is why the
      // presence of these rules is not observable at all.
      for (final RuleTrace entry in withAi.rules) {
        if (!entry.rule.id.startsWith('ai.reply.')) continue;
        expect(entry.verdict, RuleVerdict.notMatched);
        expect(entry.appliedAction, isNull);
        expect(entry.operatorVerdict, isNull);
      }
      expect(withAi.operatorVerdicts, isEmpty);

      final DecisionComposerOutput composedWithAi = _compose(
        withAi,
        content: content,
      );
      final DecisionComposerOutput composedWithoutAi = _compose(
        withoutAi,
        content: content,
      );
      // Identical decision: same disposition, state, tags, reason codes,
      // attribution and explanation.
      expect(composedWithAi, composedWithoutAi);
      expect(composedWithAi.presentationState, PresenterState.collapsed);
      expect(
        composedWithAi.tags.contains(AiVerdictSource.deemphasizedTag),
        isFalse,
      );
      expect(_rendered(content, composedWithAi).presentation.isAiDeemphasized,
          isFalse);

      // And on content with no tags at all: nothing fires, nothing is marked.
      final GuardContent untagged = _comment('2');
      final PolicyTrace untaggedTrace = await PolicyEngine(<RuleDefinition>[
        ...aiRules,
        staticRule,
      ], const _NoOperatorResolver()).evaluate(
        PolicyRequest(content: untagged, runContext: _runContext()),
      );
      final DecisionComposerOutput untaggedDecision = _compose(
        untaggedTrace,
        content: untagged,
      );
      expect(untaggedDecision.presentationState, PresenterState.allowed);
      expect(untaggedDecision.tags, isEmpty);
      expect(untaggedDecision.attributeViolation, isFalse);
      expect(untaggedTrace.operatorVerdicts, isEmpty);
    });
  });

  group('AiVerdictSource – where the deemphasize marker may appear', () {
    test('deemphasized_tag_dropped_on_uncertain_and_override', () async {
      final List<RuleDefinition> aiRules = const AiVerdictSource().createRules();
      final GuardContent content = _comment(
        '1',
        tags: const <String>[AiVerdictSource.inputDeemphasize],
      );
      final PolicyRequest request = PolicyRequest(
        content: content,
        runContext: _runContext(),
      );

      // The one rung that keeps the marker: nothing applied a disposition, so
      // the body is drawn normally and may be drawn quietly.
      final PolicyTrace plain = await PolicyEngine(
        aiRules,
        const _NoOperatorResolver(),
      ).evaluate(request);
      final RenderedReply normal = _rendered(
        content,
        _compose(plain, content: content),
      );
      expect(normal.decision.presentationState, PresenterState.allowed);
      expect(
        normal.decision.tags.contains(AiVerdictSource.deemphasizedTag),
        isTrue,
      );
      expect(normal.presentation.isAiDeemphasized, isTrue);

      // (a) manual override: the user restored the row themselves, so it must
      // not render as if a model had endorsed it.
      final RenderedReply overridden = _rendered(
        content,
        _compose(
          plain,
          content: content,
          manualOverride: ManualOverride.restored,
        ),
      );
      expect(overridden.decision.presentationState, PresenterState.allowed);
      expect(
        overridden.decision.tags.contains(AiVerdictSource.deemphasizedTag),
        isFalse,
      );
      expect(overridden.presentation.isAiDeemphasized, isFalse);

      // (b) unresolved: an undecided verdict is not a pass, so the row must not
      // be drawn quietly either.
      final PolicyTrace unresolved = await PolicyEngine(<RuleDefinition>[
        ...aiRules,
        _unresolvedRule(),
      ], const _NoOperatorResolver()).evaluate(request);
      final RenderedReply uncertain = _rendered(
        content,
        _compose(unresolved, content: content),
      );
      expect(uncertain.decision.presentationState, PresenterState.uncertain);
      expect(
        uncertain.decision.tags.contains(AiVerdictSource.deemphasizedTag),
        isFalse,
      );
      expect(uncertain.presentation.isAiDeemphasized, isFalse);

      // A hiding rung drops it too: a collapsed row is not a quiet row.
      final GuardContent flagged = _comment(
        '1',
        tags: const <String>[
          AiVerdictSource.inputDeemphasize,
          'demo.flag',
        ],
      );
      final PolicyTrace hidden = await PolicyEngine(<RuleDefinition>[
        ...aiRules,
        _staticRule(),
      ], const _NoOperatorResolver()).evaluate(
        PolicyRequest(content: flagged, runContext: _runContext()),
      );
      final RenderedReply collapsed = _rendered(
        flagged,
        _compose(hidden, content: flagged),
      );
      expect(collapsed.decision.presentationState, PresenterState.collapsed);
      expect(
        collapsed.decision.tags.contains(AiVerdictSource.deemphasizedTag),
        isFalse,
      );
      expect(collapsed.presentation.isAiDeemphasized, isFalse);
    });
  });

  group('AI evidence never reaches the ledger', () {
    test('refinement_never_persists_ai_evidence', () async {
      final _FakeKeyValueStore store = _FakeKeyValueStore();
      final List<RuleDefinition> rules = <RuleDefinition>[_attributingRule()];
      final OperatorRegistry registry = OperatorRegistry()
        ..register(_AlwaysMatchedOperator());
      final PolicyEngine engine = PolicyEngine(
        rules,
        RegistryOperatorResolver(registry),
      );
      final ViolationLedger ledger = ViolationLedger(
        store,
        account: _scope,
        nowMs: () => _nowMs,
      );
      final BlacklistSuggestionMachine suggestions = BlacklistSuggestionMachine(
        store,
        account: _scope,
        nowMs: () => _nowMs,
      );
      await suggestions.load();
      final ContentGuardPipeline pipeline = ContentGuardPipeline(
        registry: registry,
        engine: engine,
        composer: const DefaultDecisionComposer(),
        presenter: const ContentPresenter(),
        ledger: ledger,
        suggestions: suggestions,
        account: _scope,
        rules: rules,
        nowMs: () => _nowMs,
      );

      // The recorded pass: an attributing rule matched, so the ledger writes the
      // one comment-keyed entry.
      final PipelineResult recorded = await pipeline.evaluate(_comment('701'));
      expect(recorded.recordedViolation, isTrue);
      expect(recorded.violation, ViolationRecordOutcome.inserted);
      expect(recorded.decision.attributeViolation, isTrue);
      final Set<String> keysAfterRecord = store.keys().toSet();
      expect(keysAfterRecord, isNotEmpty);

      // The display-only re-evaluation a caller makes when a probabilistic
      // signal arrives: same pass, no accounting at all.
      final PipelineResult refined = await pipeline.evaluate(
        _comment('701'),
        recordLedger: false,
      );
      expect(refined.violation, isNull);
      expect(refined.recordedViolation, isFalse);
      expect(refined.authorSuggestion, isNull);
      // Not one key was added by the refinement.
      expect(store.keys().toSet(), keysAfterRecord);
      // The verified decision itself is unchanged: the switch only stops the
      // side effects.
      expect(refined.decision, recorded.decision);
      expect(refined.presentation, recorded.presentation);
      expect(refined.isStale, isFalse);
      expect(refined.generation, recorded.generation);
    });
  });
}
