/// The AI judgement operator: a batch-shaped judge that never blocks a row by
/// itself.
///
/// Pure Dart. It reaches the network only through an injected
/// [AiVerdictTransport], so the judging path is executable and testable without
/// Flutter, Dio or credentials; the OpenAI-compatible transport lives in
/// `lib/http/content_guard_ai_provider.dart` and is wired in from outside.
///
/// ## Why single-row [evaluate] never calls the transport
///
/// One request per comment is both slow and expensive, and the model is asked
/// for a *batch* judgement anyway. A per-row call would also have to invent the
/// thread context it lacks. So [evaluate] reports [FilterStatus.unknown] with
/// [awaitingBatchReason]: the row has not been judged yet, which is exactly what
/// `unknown` means. The composer's unknown action for this rule is Continue,
/// so a pending row is shown, not hidden — the conservative direction.
///
/// Real verdicts arrive from [streamVerdicts], which 1C drives per visible
/// batch.
///
/// ## Why this operator never attributes a violation
///
/// Every [FilterResult] here carries `attributeViolation: false`. A model's
/// self-reported confidence is not evidence that the *author* violated a rule;
/// the violation ledger is fed only by static deterministic rules and by user
/// reports. Marking this verdict as an attribution would turn a probabilistic
/// guess into a permanent record about a person.
library;

import 'dart:async';

import 'package:PiliPlus/services/content_guard/model/content_types.dart';
import 'package:PiliPlus/services/content_guard/model/filter_result.dart';
import 'package:PiliPlus/services/content_guard/model/guard_content.dart';
import 'package:PiliPlus/services/content_guard/model/operator_status.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_jsonl_decoder.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';
import 'package:PiliPlus/services/content_guard/operator/filter_operator.dart';

/// One item a [AiReplyFilterOperator.streamVerdicts] call emits.
///
/// A stream can end because the transport failed, and that must be an *item*
/// rather than a thrown error: the consumer is a list UI, and an exception
/// crossing that boundary would surface as a crash on the page. Sealed so a
/// consumer's switch is exhaustive.
sealed class AiCallResult {
  const AiCallResult();
}

/// One accepted row verdict from the batch.
///
/// [batchIndex] is the ordinal of this item inside the emitted sequence, so a
/// consumer can tell "third verdict of this batch" without re-counting.
final class AiCallVerdict extends AiCallResult {
  const AiCallVerdict({required this.verdict, required this.batchIndex});

  final AiRowVerdict verdict;

  final int batchIndex;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AiCallVerdict &&
          verdict == other.verdict &&
          batchIndex == other.batchIndex;

  @override
  int get hashCode => Object.hash(verdict, batchIndex);

  @override
  String toString() => 'AiCallVerdict(#$batchIndex: $verdict)';
}

/// Terminal item: the batch could not be judged.
///
/// Carries a stable [errorCode] and never the exception's own text, which could
/// contain a provider URL or a partial response body.
final class AiCallFailure extends AiCallResult {
  const AiCallFailure({required this.errorCode, required this.retryable});

  /// Stable machine value; never localised and never parsed by the UI.
  final String errorCode;

  /// Whether re-running the same batch could plausibly succeed.
  final bool retryable;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AiCallFailure &&
          errorCode == other.errorCode &&
          retryable == other.retryable;

  @override
  int get hashCode => Object.hash(errorCode, retryable);

  @override
  String toString() => 'AiCallFailure($errorCode, retryable: $retryable)';
}

/// Judge for AI-reported comment quality signals.
final class AiReplyFilterOperator implements FilterOperator {
  AiReplyFilterOperator({
    required AiVerdictTransport transport,
    required this.modelId,
    this.promptVersion,
  }) : _transport = transport;

  /// Stable operator id used by rules, cache keys and the registry.
  static const String operatorId = 'ai.reply.verdict';

  /// Reason code of a row that has not been through a batch yet.
  static const String awaitingBatchReason = 'ai_reply.awaiting_batch';

  /// Reason code of a batch whose transport failed.
  static const String transportFailureReason = 'ai_reply.transport_error';

  /// Stable reason codes this operator can report.
  static const Set<String> reasonCodes = {
    awaitingBatchReason,
    transportFailureReason,
  };

  final AiVerdictTransport _transport;

  /// Which model this run is configured for. Metadata only: it appears in 1C's
  /// prompt version and cache key, and is never sent from here.
  final String modelId;

  /// Opaque prompt revision, when the caller has one.
  final String? promptVersion;

  @override
  String get id => operatorId;

  @override
  Set<ContentType> get supportedContentTypes => const {ContentType.comment};

  @override
  Set<MediaType> get supportedMediaTypes => const {};

  @override
  Set<ContentInput> get requiredInputs => const {};

  @override
  bool get needsNetwork => true;

  @override
  bool get needsLocalInference => false;

  @override
  bool get batchable => true;

  @override
  OperatorAvailability availability = OperatorAvailability.uninitialized;

  @override
  Future<void> initialize(OperatorInitContext context) async {
    availability = OperatorAvailability(
      state: context.featureEnabled
          ? OperatorInitState.ready
          : OperatorInitState.disabled,
    );
  }

  /// Size of the next batch for [pending] rows waiting for a verdict.
  ///
  /// Never larger than [AiBatchRequest.maxRowsPerBatch] and never zero. A short
  /// tail is sent as its real size: padding a batch invents judgement targets
  /// the caller does not have, and waiting for a fuller batch would stall rows
  /// that are already on screen.
  static int batchSizeFor(int pending) {
    if (pending < 1) return 1;
    if (pending > AiBatchRequest.maxRowsPerBatch) {
      return AiBatchRequest.maxRowsPerBatch;
    }
    return pending;
  }

  /// Batch-local row id for the row at [index] ('r0', 'r1', ...).
  static String rowIdFor(int index) => 'r$index';

  /// Row ids of a batch of [count] rows, in the order the rows are built.
  static List<String> rowIdsFor(int count) {
    final List<String> ids = <String>[];
    for (var i = 0; i < count; i++) {
      ids.add(rowIdFor(i));
    }
    return List<String>.unmodifiable(ids);
  }

  FilterResult _result(FilterStatus status, String code) => FilterResult(
    operatorId: operatorId,
    status: status,
    reasonCode: code,
    explanation: null,
    evidence: const [],
    // Always false: see the library doc on non-attribution.
    attributeViolation: false,
  );

  @override
  Future<FilterResult> evaluate(
    GuardContent content,
    OperatorRunContext context,
  ) async => _result(FilterStatus.unknown, awaitingBatchReason);

  @override
  Future<List<FilterResult>> evaluateBatch(
    List<GuardContent> contents,
    OperatorRunContext context,
  ) async {
    final List<FilterResult> results = <FilterResult>[];
    for (var i = 0; i < contents.length; i++) {
      results.add(_result(FilterStatus.unknown, awaitingBatchReason));
    }
    return results;
  }

  /// Maps whatever the transport reported into one stable failure item.
  ///
  /// A transport that speaks [AiTransportException] keeps its own code, so the
  /// UI can distinguish "no API key" from "the server failed". Anything else
  /// becomes the operator's own generic code: its message is never read, which
  /// is what keeps an endpoint or a response fragment out of the failure.
  static AiCallFailure _failureFor(Object error) => error is AiTransportException
      ? AiCallFailure(errorCode: error.code, retryable: error.retryable)
      : const AiCallFailure(
          errorCode: transportFailureReason,
          retryable: true,
        );

  /// Streams one batch's verdicts to a caller that owns the list lifetime.
  ///
  /// Emission order is the model's order, not the row order, and the caller
  /// must key by [AiRowVerdict.rowId]: completion order is never list order.
  ///
  /// The stream ends silently when [isActive] turns false — the list was
  /// recycled and its rows no longer exist — and ends with one
  /// [AiCallFailure] when the transport fails. Nothing is thrown to the
  /// consumer, and nothing is emitted after cancellation.
  Stream<AiCallResult> streamVerdicts(
    AiBatchRequest request, {
    required Set<String> expectedRowIds,
    required bool Function() isActive,
  }) {
    late final StreamController<AiCallResult> controller;
    StreamSubscription<AiRowVerdict>? subscription;
    var cancelled = false;
    var batchIndex = 0;

    void closeSink() {
      if (!controller.isClosed) controller.close();
    }

    Future<void> abortSilently() async {
      cancelled = true;
      // Already inside this subscription's callback: cancel the source and
      // close, but never resubscribe or throw.
      await subscription?.cancel();
      closeSink();
    }

    controller = StreamController<AiCallResult>(
      onListen: () {
        if (!isActive()) {
          closeSink();
          return;
        }
        final Stream<String> chunks;
        try {
          chunks = _transport.streamBatch(request);
        } on Object catch (error) {
          // A synchronous transport throw is a failure item, not an exception
          // into the UI; its message is discarded by [_failureFor].
          if (controller.isClosed) return;
          cancelled = true;
          controller.add(_failureFor(error));
          closeSink();
          return;
        }

        subscription = const AiJsonlDecoder()
            .decode(chunks, expectedRowIds: expectedRowIds)
            .listen(
          (AiRowVerdict row) {
            if (cancelled || controller.isClosed) return;
            if (!isActive()) {
              abortSilently();
              return;
            }
            controller.add(
              AiCallVerdict(verdict: row, batchIndex: batchIndex),
            );
            batchIndex++;
          },
          onError: (Object error) {
            if (cancelled || controller.isClosed) return;
            cancelled = true;
            controller.add(_failureFor(error));
            closeSink();
          },
          onDone: () {
            if (cancelled) return;
            closeSink();
          },
          cancelOnError: true,
        );
      },
      onPause: () {
        subscription?.pause();
      },
      onResume: () {
        subscription?.resume();
      },
      onCancel: () async {
        cancelled = true;
        await subscription?.cancel();
      },
    );

    return controller.stream;
  }
}
