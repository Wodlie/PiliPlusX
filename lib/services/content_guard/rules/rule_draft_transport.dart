/// The abstract transport a rule draft rides on.
///
/// A sibling of `operator/ai/ai_transport.dart` rather than a variant of it:
/// verdict batches and rule drafts answer different questions, have different
/// failure semantics, and one must never be handed the other's exception type.
/// The shared shape is deliberate — pure Dart interface, stable string code —
/// because both run behind the same rule: the judging path never sees Dio.
///
/// ## Why the transport does not know the answer's shape
///
/// [RuleDraftTransport.draftRules] takes a whole prompt and returns the
/// assistant's raw text. Decoding belongs to `RuleDraftResult.decode`, which
/// reads model output as hostile input and turns every failure into "this is
/// not a rule". Were the transport to parse, it would have to decide what a
/// half-valid answer means — and a transport that reconstructs a candidate
/// could invent one the decoder would have rejected.
library;

/// Sends one prompt and returns the assistant's raw answer text.
///
/// Implementations never throw a Dio, socket or platform type: every failure
/// arrives as a [RuleDraftException] carrying a stable [RuleDraftException.code].
abstract interface class RuleDraftTransport {
  /// Sends one prompt and returns the assistant's raw text.
  ///
  /// [prompt] is the complete request as `RuleDraftPrompt.buildPrompt` built
  /// it; nothing here adds instructions. The returned string is returned
  /// **unmodified** — untrimmed, unbounded, still possibly invalid JSON — so
  /// that exactly one layer decides what the text means.
  ///
  /// Never throws a Dio/network type: failures are [RuleDraftException].
  Future<String> draftRules(String prompt);
}

/// Stable failure a rule-draft transport reports.
///
/// An exception rather than a stream error channel (the verdict transport's
/// choice), because a draft is one request with one answer: there is no
/// partial result to hand back, so the caller gets either text or a code.
///
/// The [code] is the whole message. A Dio error's own text carries the
/// endpoint, the status line and sometimes a response body — and a body here
/// is model output derived from the user's own preference sentence, which
/// reaches logs, crash reports and debugger panes.
final class RuleDraftException implements Exception {
  const RuleDraftException(this.code, {this.retryable = true});

  /// No credential configured. Never retried: the same empty key fails the
  /// same way, and sending the request anyway would collect a 401 body.
  static const String missingApiKey = 'missing_api_key';

  /// The request exceeded its timeout.
  static const String timeout = 'timeout';

  /// The socket failed for a reason other than timeout.
  static const String network = 'network';

  /// The answer parsed but held no usable text.
  static const String empty = 'empty';

  /// Stable machine value (`missing_api_key`, `timeout`, `network`,
  /// `http_401`, `empty`), never localised and never a message.
  final String code;

  /// Whether re-running the same prompt could plausibly succeed.
  ///
  /// A rejected credential or a malformed-capability 4xx is not retryable; a
  /// 5xx, a timeout or a dropped socket is. Guessing "retryable" for a 4xx
  /// would make a configuration error look like a flaky network.
  final bool retryable;

  /// `http_<status>` for every non-2xx response.
  static String httpStatus(int status) => 'http_$status';

  @override
  String toString() => 'RuleDraftException($code)';
}
