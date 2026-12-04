/// The seam between a prompt, a transport and the decoder.
///
/// Every test here drives a stub [RuleDraftTransport], so the chain
/// `RuleDraftPrompt.buildPrompt` → `draftRules` → `RuleDraftResult.decode` runs
/// without a socket, a credential or Dio. That is the point of the interface:
/// the transport is Dio-blind, so the layer that decides what an answer *means*
/// can be tested with no network at all.
///
/// What this file cannot assert: that `ContentGuardAiProvider` reuses one Dio
/// for both calls. [RuleDraftTransport] exposes no client to inspect, and a
/// test that reached into the implementation would pin an internal instead of a
/// contract — that property is verified by reading the provider (`_dio` is the
/// only construction site) rather than here.
library;

import 'dart:convert';

import 'package:PiliPlus/services/content_guard/rules/rule_card.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft_transport.dart';
import 'package:flutter_test/flutter_test.dart';

/// Answers from memory: returns exactly what it was told to, or throws what it
/// was told to throw.
///
/// It deliberately does no decoding, trimming or repair. A stub that helped
/// would let a transport that parses slip through the seam unnoticed.
final class StubTransport implements RuleDraftTransport {
  StubTransport.answering(String answer) : _answer = answer, _failure = null;

  StubTransport.failing(RuleDraftException failure)
    : _answer = null,
      _failure = failure;

  final String? _answer;
  final RuleDraftException? _failure;

  /// The exact prompt handed over, so a test can prove the whole built prompt
  /// travels through the transport rather than a rewritten fragment.
  String? receivedPrompt;

  @override
  Future<String> draftRules(String prompt) async {
    receivedPrompt = prompt;
    final RuleDraftException? failure = _failure;
    if (failure != null) throw failure;
    return _answer!;
  }
}

/// What one draft round produces for its caller: decoded candidates, or the
/// failure code plus whether a retry is worth offering.
final class DraftRound {
  const DraftRound.candidates(RuleDraftResult this.result)
    : code = null,
      retryable = false;

  const DraftRound.failure(String this.code, {required this.retryable})
    : result = null;

  final RuleDraftResult? result;
  final String? code;
  final bool retryable;
}

/// The caller's half of the seam: prompt → transport → decode.
///
/// Catches [RuleDraftException] only. Any other throwable escapes on purpose —
/// "the transport leaked a Dio or socket type" is a contract break and has to
/// fail the test, not be absorbed into a user-facing message.
Future<DraftRound> runDraft({
  required RuleDraftTransport transport,
  required String preference,
  List<RuleCard> existing = const <RuleCard>[],
}) async {
  final String prompt = RuleDraftPrompt.buildPrompt(
    preference: preference,
    existing: existing,
  );
  try {
    final String raw = await transport.draftRules(prompt);
    return DraftRound.candidates(
      RuleDraftResult.decode(raw, existing: existing),
    );
  } on RuleDraftException catch (error) {
    return DraftRound.failure(error.code, retryable: error.retryable);
  }
}

/// One candidate object as `RuleDraftPrompt` asks the model to produce it.
Map<String, Object?> item({
  String kind = 'keyword',
  String value = '广告',
  String action = 'collapse',
  String? rationale,
}) => <String, Object?>{
  'kind': kind,
  'value': value,
  'action': action,
  'rationale': ?rationale,
};

void main() {
  group('seam', () {
    test('stub_transport_feeds_the_decoder', () async {
      final StubTransport stub = StubTransport.answering(
        jsonEncode(<Object?>[
          item(value: '剧透', action: 'hide', rationale: '用户明确说不想看剧透'),
          item(kind: 'author', value: '12345'),
        ]),
      );

      const String preference = '别让我看到剧透和那个人的评论';
      final DraftRound round = await runDraft(
        transport: stub,
        preference: preference,
      );

      // The whole built prompt reached the transport, payload included: the
      // transport is not allowed to rewrite or re-scope what it was given.
      expect(
        stub.receivedPrompt,
        RuleDraftPrompt.buildPrompt(
          preference: preference,
          existing: const <RuleCard>[],
        ),
      );

      final RuleDraftResult? result = round.result;
      expect(round.code, isNull);
      expect(result, isNotNull);
      expect(result!.rejectedCount, 0);
      expect(result.candidates, hasLength(2));
      expect(result.candidates.first.kind, RuleCardKind.keyword);
      expect(result.candidates.first.value, '剧透');
      expect(result.candidates.first.action, RuleCardAction.hide);
      expect(result.candidates.first.rationale, '用户明确说不想看剧透');
      expect(result.candidates.last.kind, RuleCardKind.author);
      expect(result.candidates.last.value, '12345');
      expect(result.candidates.last.action, RuleCardAction.collapse);
    });

    test('garbage_answer_yields_no_candidates', () async {
      final StubTransport prose = StubTransport.answering(
        '抱歉，这句话太笼统了，我无法归纳成规则。',
      );
      final StubTransport truncated = StubTransport.answering(
        '[{"kind":"keyword","value":"剧透"',
      );

      for (final StubTransport stub in <StubTransport>[prose, truncated]) {
        final DraftRound round = await runDraft(
          transport: stub,
          preference: '别让我看到剧透',
        );
        final RuleDraftResult? result = round.result;
        // A garbage answer is a decoded "nothing", never an exception and never
        // a default-filled candidate: a hallucinated rule would hide comments
        // the user never asked about, with no error signal at all.
        expect(round.code, isNull);
        expect(result, isNotNull);
        expect(result!.candidates, isEmpty);
        expect(result.rejectedCount, 0);
      }
    });

    test('transport_failure_is_distinguishable', () async {
      final StubTransport stub = StubTransport.failing(
        const RuleDraftException(
          RuleDraftException.missingApiKey,
          retryable: false,
        ),
      );

      final DraftRound round = await runDraft(
        transport: stub,
        preference: '别让我看到剧透',
      );

      expect(round.result, isNull);
      expect(round.code, 'missing_api_key');
      // No credential means no request: offering a retry would only re-fail.
      expect(round.retryable, isFalse);

      // The codes are the two callers branch on, so they must stay distinct and
      // the default must stay "retryable" — a timeout is worth one more try.
      expect(
        RuleDraftException.timeout,
        isNot(RuleDraftException.missingApiKey),
      );
      expect(
        const RuleDraftException(RuleDraftException.timeout).retryable,
        isTrue,
      );
      expect(RuleDraftException.httpStatus(503), 'http_503');
      expect(RuleDraftException.httpStatus(401), isNot('http_500'));
    });
  });
}
