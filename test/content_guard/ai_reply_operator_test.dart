import 'dart:async';

import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/content_context.dart';
import 'package:PiliPlus/services/content_guard/model/content_types.dart';
import 'package:PiliPlus/services/content_guard/model/filter_result.dart';
import 'package:PiliPlus/services/content_guard/model/guard_content.dart';
import 'package:PiliPlus/services/content_guard/model/media_ref.dart';
import 'package:PiliPlus/services/content_guard/model/operator_status.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_reply_filter_operator.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';
import 'package:flutter_test/flutter_test.dart';

/// Transport double. Records every call so a test can prove that
/// evaluate/evaluateBatch never reached the network.
final class _RecordingTransport implements AiVerdictTransport {
  _RecordingTransport({this.script = const <String>[], this.throws = false});

  final List<AiBatchRequest> calls = <AiBatchRequest>[];
  final List<String> script;

  /// When true, [streamBatch] throws synchronously.
  final bool throws;

  @override
  Stream<String> streamBatch(AiBatchRequest request) {
    calls.add(request);
    if (throws) throw StateError('transport exploded');
    return Stream<String>.fromIterable(script);
  }
}

/// Transport that hands the operator an externally driven stream.
final class _ManualTransport implements AiVerdictTransport {
  _ManualTransport(this.stream);

  final Stream<String> stream;

  @override
  Stream<String> streamBatch(AiBatchRequest request) => stream;
}

/// Transport that fails on the stream's error channel.
final class _FailingTransport implements AiVerdictTransport {
  _FailingTransport(this.error);

  final Object error;

  @override
  Stream<String> streamBatch(AiBatchRequest request) =>
      Stream<String>.error(error);
}

const AccountScope _scope = AccountScope(id: 'cgs1_test', isGuest: true);

GuardContent _comment(String id) => GuardContent(
  contentId: id,
  contentType: ContentType.comment,
  surface: ContentSurface.rootComments,
  occurrenceKey: id,
  authorUid: null,
  parentId: null,
  text: 'comment body',
  title: null,
  tags: const <String>[],
  media: const <MediaRef>[],
  account: _scope,
  context: ContentContext.empty,
  contentVersion: 'v1',
);

const OperatorRunContext _runContext = OperatorRunContext(
  account: _scope,
  ruleVersion: 'test-rules',
  generation: 1,
);

AiBatchRequest _request({int rows = 3}) {
  final List<AiBatchRow> batch = <AiBatchRow>[];
  for (var i = 0; i < rows; i++) {
    batch.add(AiBatchRow(rowId: 'r$i', text: 'text $i'));
  }
  return AiBatchRequest(rows: batch, mediaTitle: 'title');
}

String _verdictLine(String rowId, {String verdict = 'suspect'}) =>
    '{"rowId":"$rowId","verdict":"$verdict","confidence":"high","category":"insult","reason":"语气刻薄"}\n';

Future<List<AiCallResult>> _collect(
  Stream<AiCallResult> stream,
) => stream.toList();

void main() {
  group('AiReplyFilterOperator – contract', () {
    final AiReplyFilterOperator operator = AiReplyFilterOperator(
      transport: _RecordingTransport(),
      modelId: 'test-model',
    );

    test('declares the frozen id and capability set', () {
      expect(operator.id, 'ai.reply.verdict');
      expect(operator.supportedContentTypes, <ContentType>{ContentType.comment});
      expect(operator.supportedMediaTypes, isEmpty);
      expect(operator.requiredInputs, isEmpty);
      expect(operator.needsNetwork, isTrue);
      expect(operator.needsLocalInference, isFalse);
      expect(operator.batchable, isTrue);
    });

    test('initialize follows featureEnabled to ready or disabled', () async {
      expect(operator.availability.state, OperatorInitState.uninitialized);
      await operator.initialize(
        const OperatorInitContext(buildVariant: 'with_ai', featureEnabled: true),
      );
      expect(operator.availability.state, OperatorInitState.ready);
      await operator.initialize(
        const OperatorInitContext(
          buildVariant: 'with_ai',
          featureEnabled: false,
        ),
      );
      expect(operator.availability.state, OperatorInitState.disabled);
    });
  });

  group('AiReplyFilterOperator – no network, no attribution', () {
    test('evaluate reports unknown and never calls the transport', () async {
      final _RecordingTransport transport = _RecordingTransport();
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final FilterResult result = await operator.evaluate(
        _comment('1'),
        _runContext,
      );
      expect(result.status, FilterStatus.unknown);
      expect(result.reasonCode, AiReplyFilterOperator.awaitingBatchReason);
      expect(result.errorCode, isNull);
      expect(result.attributeViolation, isFalse);
      expect(transport.calls, isEmpty);
    });

    test('evaluateBatch is positional and never calls the transport', () async {
      final _RecordingTransport transport = _RecordingTransport();
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<FilterResult> results = await operator.evaluateBatch(
        <GuardContent>[_comment('1'), _comment('2'), _comment('3')],
        _runContext,
      );
      expect(results, hasLength(3));
      for (final FilterResult result in results) {
        expect(result.status, FilterStatus.unknown);
        expect(result.reasonCode, AiReplyFilterOperator.awaitingBatchReason);
        expect(result.attributeViolation, isFalse);
        expect(result.isUnresolved, isTrue);
        expect(result.isNegative, isFalse);
      }
      expect(transport.calls, isEmpty);
    });

    test('an empty batch yields an empty, positional result list', () async {
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: _RecordingTransport(),
        modelId: 'test-model',
      );
      final List<FilterResult> results = await operator.evaluateBatch(
        <GuardContent>[],
        _runContext,
      );
      expect(results, isEmpty);
    });
  });

  group('AiReplyFilterOperator – batch sizing and row ids', () {
    test('batchSizeFor never pads a short tail and never exceeds 12', () {
      expect(AiReplyFilterOperator.batchSizeFor(0), 1);
      expect(AiReplyFilterOperator.batchSizeFor(1), 1);
      expect(AiReplyFilterOperator.batchSizeFor(3), 3);
      expect(AiReplyFilterOperator.batchSizeFor(8), 8);
      expect(AiReplyFilterOperator.batchSizeFor(12), 12);
      expect(AiReplyFilterOperator.batchSizeFor(13), 12);
      expect(AiReplyFilterOperator.batchSizeFor(200), 12);
    });

    test('row ids are batch-local ordinals', () {
      expect(AiReplyFilterOperator.rowIdFor(0), 'r0');
      expect(AiReplyFilterOperator.rowIdFor(11), 'r11');
      expect(
        AiReplyFilterOperator.rowIdsFor(3),
        <String>['r0', 'r1', 'r2'],
      );
      expect(AiReplyFilterOperator.rowIdsFor(0), isEmpty);
    });
  });

  group('AiReplyFilterOperator – streamVerdicts', () {
    test('emits one verdict item per accepted row', () async {
      final _RecordingTransport transport = _RecordingTransport(
        script: <String>[
          _verdictLine('r0'),
          _verdictLine('r1', verdict: 'block'),
        ],
      );
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<AiCallResult> results = await _collect(
        operator.streamVerdicts(
          _request(),
          expectedRowIds: const <String>{'r0', 'r1', 'r2'},
          isActive: () => true,
        ),
      );
      expect(transport.calls, hasLength(1));
      expect(results, hasLength(2));
      final AiCallVerdict first = results[0] as AiCallVerdict;
      final AiCallVerdict second = results[1] as AiCallVerdict;
      expect(first.batchIndex, 0);
      expect(first.verdict.rowId, 'r0');
      expect(second.batchIndex, 1);
      expect(second.verdict.verdict, AiVerdict.block);
    });

    test('verdicts for rows outside expectedRowIds are not emitted', () async {
      final _RecordingTransport transport = _RecordingTransport(
        script: <String>[_verdictLine('r7'), _verdictLine('r0')],
      );
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<AiCallResult> results = await _collect(
        operator.streamVerdicts(
          _request(),
          expectedRowIds: const <String>{'r0'},
          isActive: () => true,
        ),
      );
      expect(results, hasLength(1));
      expect((results.single as AiCallVerdict).verdict.rowId, 'r0');
    });

    test('an inactive list ends the stream silently', () async {
      final _RecordingTransport transport = _RecordingTransport(
        script: <String>[_verdictLine('r0')],
      );
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<AiCallResult> results = await _collect(
        operator.streamVerdicts(
          _request(),
          expectedRowIds: const <String>{'r0'},
          isActive: () => false,
        ),
      );
      expect(results, isEmpty);
      expect(transport.calls, isEmpty);
    });

    test('becoming inactive mid-stream stops emission', () async {
      final StreamController<String> source = StreamController<String>();
      final _ManualTransport transport = _ManualTransport(source.stream);
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      var active = true;
      final List<AiCallResult> results = <AiCallResult>[];
      final StreamSubscription<AiCallResult> subscription = operator
          .streamVerdicts(
            _request(),
            expectedRowIds: const <String>{'r0', 'r1'},
            isActive: () => active,
          )
          .listen(results.add);

      source.add(_verdictLine('r0'));
      await pumpEventQueue();
      expect(results, hasLength(1));

      active = false;
      source.add(_verdictLine('r1'));
      await pumpEventQueue();
      expect(results, hasLength(1));
      await subscription.cancel();
      await source.close();
    });

    test('an opaque transport error becomes one generic failure item', () async {
      final _FailingTransport transport = _FailingTransport(
        StateError('endpoint=https://internal.example key=sk-xxx'),
      );
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<AiCallResult> results = await _collect(
        operator.streamVerdicts(
          _request(),
          expectedRowIds: const <String>{'r0'},
          isActive: () => true,
        ),
      );
      expect(results, hasLength(1));
      final AiCallFailure failure = results.single as AiCallFailure;
      expect(failure.errorCode, AiReplyFilterOperator.transportFailureReason);
      expect(failure.retryable, isTrue);
      // The exception's message never reaches the consumer.
      expect(failure.toString(), isNot(contains('sk-xxx')));
      expect(failure.toString(), isNot(contains('internal.example')));
    });

    test('a transport exception keeps its own stable code', () async {
      final _FailingTransport transport = _FailingTransport(
        const AiTransportException('missing_api_key', retryable: false),
      );
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<AiCallResult> results = await _collect(
        operator.streamVerdicts(
          _request(),
          expectedRowIds: const <String>{'r0'},
          isActive: () => true,
        ),
      );
      final AiCallFailure failure = results.single as AiCallFailure;
      expect(failure.errorCode, 'missing_api_key');
      expect(failure.retryable, isFalse);
    });

    test('a synchronously throwing transport is also a failure item', () async {
      final _RecordingTransport transport = _RecordingTransport(throws: true);
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<AiCallResult> results = await _collect(
        operator.streamVerdicts(
          _request(),
          expectedRowIds: const <String>{'r0'},
          isActive: () => true,
        ),
      );
      expect(results, hasLength(1));
      expect(results.single, isA<AiCallFailure>());
    });

    test('no item carries raw model text or a thrown exception', () async {
      final _RecordingTransport transport = _RecordingTransport(
        script: <String>['not json\n', _verdictLine('r0')],
      );
      final AiReplyFilterOperator operator = AiReplyFilterOperator(
        transport: transport,
        modelId: 'test-model',
      );
      final List<AiCallResult> results = await _collect(
        operator.streamVerdicts(
          _request(),
          expectedRowIds: const <String>{'r0'},
          isActive: () => true,
        ),
      );
      expect(results, hasLength(1));
      final AiCallVerdict verdict = results.single as AiCallVerdict;
      expect(verdict.verdict.reason, isNotNull);
      // The reason is normalised model text, never the raw line.
      expect(verdict.verdict.reason, isNot(contains('{')));
    });
  });

  group('AI batch payload privacy', () {
    test('AiBatchRequest exposes no identity field', () {
      final AiBatchRequest request = _request();
      expect(request.rows, hasLength(3));
      expect(request.mediaTitle, 'title');
      expect(request.mediaSummary, isNull);
      expect(request.stance, isNull);
      // toString must not leak comment text.
      expect(request.toString(), isNot(contains('text 0')));
      expect(
        request.rows.first.toString(),
        isNot(contains('text 0')),
      );
    });

    test('free-text fields are collapsed and bounded', () {
      final AiBatchRequest request = AiBatchRequest(
        rows: <AiBatchRow>[AiBatchRow(rowId: 'r0', text: 'x')],
        mediaTitle: 'a' * 400,
        mediaSummary: 'b\n\nc',
        stance: '  ',
      );
      expect(
        request.mediaTitle!.length,
        lessThanOrEqualTo(AiBatchRequest.mediaTitleMaxLength),
      );
      expect(request.mediaSummary, 'b c');
      expect(request.stance, isNull);
    });
  });
}
