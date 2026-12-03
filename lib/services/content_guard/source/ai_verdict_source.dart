/// The AI judgement expressed as **rule input**, never as an operator.
///
/// ## Why there is no AI operator here
///
/// The policy engine treats an operator verdict of `unknown` as an unresolved
/// condition, and the decision composer turns any unresolved rule into
/// [PresenterState.uncertain]. A single-row `evaluate` cannot call the batch
/// transport, so an AI operator would answer `unknown` for every row it is
/// asked about — and registering one would therefore mark every comment in
/// every list as "could not be confirmed". That is the one failure mode this
/// subsystem must not have.
///
/// The AI signal therefore arrives as a plain [GuardContent.tags] value, and
/// these rules are ordinary `tags IN [...]` conditions:
///
/// * no tag → the condition is positively unsatisfied, so no operator is
///   dispatched and nothing is recorded;
/// * tag present → the corresponding action applies, and the tag itself was
///   produced by a transport that already succeeded.
///
/// ## Why the AI never attributes a violation
///
/// Every rule here declares `attributeViolation: false`. A model's self-reported
/// confidence is not evidence that the *author* broke a rule, so this signal can
/// change how a row is drawn and nothing else; attribution belongs to static
/// deterministic rules and to user reports.
library;

import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';
import 'package:PiliPlus/services/content_guard/policy/rule_ast.dart';

/// Maps a validated [AiRowVerdict] onto the tags a rule set reads.
final class AiVerdictSource {
  const AiVerdictSource();

  /// Tag that collapses a row: the model is confident it should not be shown.
  static const String inputCollapse = 'ai.reply.input.collapse';

  /// Tag that demotes a row without withholding it: suspect, or a hedge.
  ///
  /// It exists because "shown but not endorsed" is a legitimate outcome; hiding
  /// a comment the model is unsure about costs the reader content it may well
  /// have wanted.
  static const String inputDeemphasize = 'ai.reply.input.deemphasize';

  /// Marker the deemphasize rule sets on the decision.
  ///
  /// A tag rather than a new [PresenterState] on purpose: the presentation
  /// vocabulary is closed and one-to-one with what a list can render, and
  /// "allowed, drawn quieter" is still an allowed row.
  static const String deemphasizedTag = 'ai.reply.deemphasized';

  /// Stable reason code of an AI collapse. Never model text.
  static const String collapseReasonCode = 'ai_reply.block';

  /// The only place the verdict-to-tag table is written down.
  ///
  /// | confidence | allow | suspect      | block        |
  /// | low        | []    | []           | []           |
  /// | medium     | []    | [deemphasize]| [deemphasize]|
  /// | high       | []    | [deemphasize]| [collapse]   |
  ///
  /// `allow` never contributes a tag at any confidence: a verdict that clears
  /// the row must not leave a trace a rule could act on. `low` never does either,
  /// in both directions — a hedge is not enough to change what the reader sees,
  /// and it is not enough to accuse anyone.
  static List<String> inputTagsFor({
    required AiVerdict verdict,
    required AiConfidence confidence,
  }) => switch (verdict) {
    AiVerdict.allow => const <String>[],
    AiVerdict.suspect => switch (confidence) {
      AiConfidence.low => const <String>[],
      AiConfidence.medium || AiConfidence.high => const <String>[
        inputDeemphasize,
      ],
    },
    AiVerdict.block => switch (confidence) {
      AiConfidence.low => const <String>[],
      AiConfidence.medium => const <String>[inputDeemphasize],
      AiConfidence.high => const <String>[inputCollapse],
    },
  };

  /// The two rules this signal contributes to a comment rule set.
  ///
  /// Every unresolved or failed condition is [ContinueAction]: a missing tag
  /// source must leave the row exactly as the static rules left it, which is
  /// also why no rule here can reach the ledger or the suggestion machine.
  List<RuleDefinition> createRules() => List<RuleDefinition>.unmodifiable(
    <RuleDefinition>[
      RuleDefinition(
        schemaVersion: 1,
        id: 'ai.reply.collapse.high',
        when: const CompareNode(
          field: RuleField.tags,
          operator: CompareOperator.inList,
          value: <Object?>[inputCollapse],
        ),
        then: const CollapseAction(reasonCode: collapseReasonCode),
        unknownAction: const ContinueAction(),
        errorAction: const ContinueAction(),
        attributeViolation: false,
      ),
      RuleDefinition(
        schemaVersion: 1,
        id: 'ai.reply.deemphasize',
        when: const CompareNode(
          field: RuleField.tags,
          operator: CompareOperator.inList,
          value: <Object?>[inputDeemphasize],
        ),
        then: const SetTagAction(tag: deemphasizedTag),
        unknownAction: const ContinueAction(),
        errorAction: const ContinueAction(),
        attributeViolation: false,
      ),
    ],
  );
}
