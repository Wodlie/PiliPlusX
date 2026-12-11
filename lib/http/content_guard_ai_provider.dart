/// OpenAI-compatible transport for the AI verdict operator.
///
/// The one file in this slice allowed to depend on Dio. It exists so the judging
/// path (`lib/services/content_guard/operator/ai/`) can stay pure Dart: the
/// operator only sees [AiVerdictTransport], and this implementation is wired in
/// from outside.
///
/// ## Why a private Dio, not `Request()`
///
/// `Request().dio` carries the account interceptor chain: cookies, app access
/// key, device headers. Sending a third-party AI request through that chain
/// would hand the Bilibili account material to an unrelated host, so this
/// builds its own bare client with no interceptors — the same isolation
/// `openai_compatible_summary_provider.dart` uses.
///
/// ## Why nothing here throws or logs
///
/// The consumer is a comment list, where both a thrown exception and a logged
/// response body are defects: the first would cross into a page, the second
/// would put user comments into app logs. Timeouts, non-2xx responses and
/// network errors are reported on the stream's *error channel* as an
/// [AiTransportException] carrying a stable code, followed by a normal end of
/// stream. The operator above turns that into one explicit failure item, so no
/// exception ever reaches a page and nothing is written to a log.
///
/// ## Why this class carries the rule-draft call too
///
/// `RuleDraftTransport` is a separate contract with the same endpoint, the same
/// credential and the same isolation decision. A second file assembling its own
/// client would be a second place to keep "no account material leaves here"
/// true, and the one that got forgotten would still look correct. So the draft
/// call lives here, reuses [_dio], and differs only in payload and extraction.
///
/// It is non-streaming because a rule answer is decoded in one shot: a partial
/// array is not a partial rule set, it is a malformed one.
library;

import 'dart:async';
import 'dart:convert';

import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft_transport.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// Whether a credential strategy exists: a key, or the user's explicit
/// "this endpoint needs no auth" declaration.
///
/// The single judgment behind all three gates — [ContentGuardAiProvider.streamBatch],
/// [ContentGuardAiProvider.draftRules], and the two factories that decide whether
/// to build a provider at all — so "key empty" cannot mean "refuse" in one place
/// and "send anonymously" in another. It takes the trimmed key and the flag
/// instead of reading either: the credential lives in a box this file may not
/// touch, and the caller already owns the read.
///
/// `allowNoKey` defaults to false, which is also what a settings backup without
/// that key yields. A restored backup of "endpoint filled, no key" therefore
/// stays stuck at [missing_api_key] instead of beginning to emit comment bodies.
bool contentGuardAiCredentialReady(
  String? apiKey, {
  bool allowNoKey = false,
}) {
  // Whitespace is not a key. `AiCredentials.read` already normalises blank to
  // null, and this trim covers the other callers (and a raw string passed in
  // directly) without making the trim the sole defense.
  if (apiKey != null && apiKey.trim().isNotEmpty) return true;
  return allowNoKey;
}

/// Validation reason for a blank AI endpoint.
const String contentGuardAiEndpointEmptyMessage = '端点不能为空';

/// Validation reason for a value that is not an `http(s)` URL at all.
const String contentGuardAiEndpointSchemeMessage = '仅支持 http:// 或 https:// 端点';

/// Validation reason for an `http(s)` URL without a host.
const String contentGuardAiEndpointHostMessage = '端点缺少主机名';

/// Validation reason for a public plaintext endpoint, which would carry comment
/// bodies in clear text.
const String contentGuardAiPublicHttpMessage = '公网 http:// 端点不安全，请改用 https://';

/// Validates a user-entered AI endpoint before it is stored or used.
///
/// The comment body is the payload, so a plaintext `http://` URL is only
/// acceptable when it cannot leave the local network: loopback, RFC 1918,
/// IPv6 unique-local / link-local, or a `.local` name. A public `http://`
/// endpoint would put every judged comment on the wire in clear text, and any
/// non-`http(s)` scheme is not an OpenAI-compatible chat endpoint at all.
///
/// Returns a user-facing Chinese reason, or null for an acceptable endpoint.
/// An empty value is an error here; the settings dialog treats a blank field as
/// "unconfigured" and deliberately skips this call, while both transport gates
/// reject it before reaching here.
String? validateContentGuardAiEndpoint(String raw) {
  final String trimmed = raw.trim();
  if (trimmed.isEmpty) {
    return contentGuardAiEndpointEmptyMessage;
  }
  final Uri? uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) {
    return contentGuardAiEndpointSchemeMessage;
  }
  final String scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    return contentGuardAiEndpointSchemeMessage;
  }
  if (uri.host.isEmpty) {
    return contentGuardAiEndpointHostMessage;
  }
  if (scheme == 'http' && !_isLocalOrPrivateHost(uri.host)) {
    return contentGuardAiPublicHttpMessage;
  }
  return null;
}

/// Whether [raw] is a usable, safe AI endpoint.
///
/// Empty is not usable: callers that have not configured the feature yet must
/// keep the transport gate closed.
bool isValidContentGuardAiEndpoint(String raw) =>
    validateContentGuardAiEndpoint(raw) == null;

/// Whether [host] is a loopback/private/link-local address or a `.local` name.
///
/// Hand-parsed instead of resolved: DNS is not part of validation, and a name
/// that only *resolves* to a private address must not be treated as private
/// here. `Uri.host` has already stripped brackets and lowercased the value.
bool _isLocalOrPrivateHost(String host) {
  final String normalized = host.toLowerCase();
  if (normalized.isEmpty) return false;
  if (normalized == 'localhost' || normalized == '::1') return true;
  if (normalized.endsWith('.local')) return true;
  return _isPrivateIpv4(normalized) || _isPrivateIpv6(normalized);
}

/// RFC 1918 plus the whole 127.0.0.0/8 loopback block.
bool _isPrivateIpv4(String host) {
  final List<String> parts = host.split('.');
  if (parts.length != 4) return false;
  final List<int> octets = <int>[];
  for (final String part in parts) {
    if (part.isEmpty || part.length > 3) return false;
    final int? octet = int.tryParse(part);
    if (octet == null || octet < 0 || octet > 255) return false;
    // Reject a leading zero spelling such as `010.0.0.1`: it is ambiguous and
    // some resolvers read it as octal, which is not a host shape worth trusting.
    if (part.length > 1 && part.startsWith('0')) return false;
    octets.add(octet);
  }
  final int first = octets[0];
  final int second = octets[1];
  if (first == 127) return true;
  if (first == 10) return true;
  if (first == 172 && second >= 16 && second <= 31) return true;
  if (first == 192 && second == 168) return true;
  return false;
}

/// IPv6 unique-local `fc00::/7` and link-local `fe80::/10`.
bool _isPrivateIpv6(String host) {
  if (host == '::1') return true;
  // IPv6 addresses are written as hextets; the leading one decides both ranges.
  // Hosts with a leading `::` have an empty first token and are not in either
  // range (other than ::1, handled above).
  final List<String> tokens = host.split(':');
  final String first = tokens.first;
  if (first.isEmpty) return false;
  final int? value = int.tryParse(first, radix: 16);
  if (value == null || value > 0xffff) return false;
  if ((value & 0xfe00) == 0xfc00) return true;
  if ((value & 0xffc0) == 0xfe80) return true;
  return false;
}

/// The request headers this provider sends: `Bearer <key>` when a key was
/// configured and **nothing** when the user declared the endpoint as needing no
/// auth.
///
/// Separate from [_dio] so the header decision is executable without a socket:
/// an empty `Bearer ` is a malformed credential rather than the absence of one,
/// and "the header is missing" is the whole point of the no-auth mode.
///
/// `allowNoKey` must be honoured even when [apiKey] is non-empty: a stale key
/// left in the box from an old cloud endpoint must never be sent to the new
/// unauthenticated endpoint the user just configured.
Map<String, String> contentGuardAiHeaders({
  String? apiKey,
  bool allowNoKey = false,
  String accept = 'text/event-stream',
}) {
  final String key = apiKey?.trim() ?? '';
  return <String, String>{
    'content-type': Headers.jsonContentType,
    'accept': accept,
    if (!allowNoKey && key.isNotEmpty) 'authorization': 'Bearer $key',
  };
}

/// Streams verdict text from an OpenAI-compatible `/chat/completions` endpoint.
final class ContentGuardAiProvider
    implements AiVerdictTransport, RuleDraftTransport {
  ContentGuardAiProvider({
    required this.endpoint,
    required String apiKey,
    required this.model,
    this.allowNoKey = false,
    this.timeout = const Duration(seconds: 30),
  }) : _apiKey = apiKey.trim();

  /// Full chat-completions URL, for example `https://host/v1/chat/completions`.
  /// Supplied by the caller: nothing here is hardcoded.
  final String endpoint;

  /// Model name sent in the payload.
  final String model;

  /// Whether the user declared this endpoint as needing no credential.
  ///
  /// An opt-in, not a fallback: without it a keyless provider still refuses to
  /// send (see [contentGuardAiCredentialReady]), so an upgraded install cannot
  /// start emitting comment bodies merely because the key field is empty.
  final bool allowNoKey;

  /// Connect/send/receive timeout applied to every request.
  final Duration timeout;

  final String _apiKey;

  /// Whether this provider has a credential strategy at all: a key, or an
  /// explicit no-auth declaration from the user.
  ///
  /// Keyless without the declaration reads as "unconfigured", never as "send
  /// anonymously": a silent unauthenticated request to a third party is the one
  /// outcome this file exists to make impossible.
  bool get _canSend =>
      contentGuardAiCredentialReady(_apiKey, allowNoKey: allowNoKey);

  static const String _doneSentinel = '[DONE]';
  static const String _dataPrefix = 'data:';
  static const String _acceptEventStream = 'text/event-stream';
  static const String _acceptJson = 'application/json';

  @override
  Stream<String> streamBatch(AiBatchRequest request) {
    // No credential strategy means no request: reporting a stable failure beats
    // sending an unauthenticated call whose 401 body would then be parsed as a
    // stream. An endpoint that really needs nothing is declared by the user
    // through [allowNoKey], so this stays a hard stop by default.
    if (!_canSend) {
      return Stream<String>.error(
        const AiTransportException('missing_api_key', retryable: false),
      );
    }

    final StreamController<String> controller = StreamController<String>();
    final CancelToken cancelToken = CancelToken();
    // The stream is UTF-8 decoded before it is listened to, so the
    // subscription is over the decoded text, not the byte chunks.
    StreamSubscription<String>? bodySubscription;
    var closed = false;
    var cancelled = false;

    void finish() {
      if (closed) return;
      closed = true;
      controller.close();
    }

    void finishWithFailure(String code, {bool retryable = true}) {
      if (closed) return;
      closed = true;
      controller
        ..addError(AiTransportException(code, retryable: retryable))
        ..close();
    }

    void emit(String delta) {
      if (closed || cancelled || delta.isEmpty) return;
      controller.add(delta);
    }

    Future<void> pump() async {
      final List<String> buffer = <String>[];

      void handleLine(String rawLine) {
        if (closed || cancelled) return;
        final String line = rawLine.trim();
        if (line.isEmpty) return;
        // ': ping' heartbeats plus event/id/retry fields carry no delta.
        if (!line.startsWith(_dataPrefix)) return;
        final String payload = line.substring(_dataPrefix.length).trim();
        if (payload == _doneSentinel) {
          // The provider's own end marker: stop reading even though the socket
          // may still be open.
          finish();
          final StreamSubscription<String>? body = bodySubscription;
          if (body != null) unawaited(body.cancel());
          return;
        }
        final Object? decoded;
        try {
          decoded = jsonDecode(payload);
        } on Object {
          // A malformed frame carries no usable delta; skip it rather than
          // abort a response that is otherwise fine.
          return;
        }
        emit(_extractDelta(decoded));
      }

      void onText(String text) {
        if (closed || cancelled) return;
        buffer.add(text);
        // SSE frames are newline separated and a frame may be split across
        // chunks, so only the text before the last newline is a whole frame.
        var joined = buffer.join();
        buffer.clear();
        while (true) {
          final int newlineAt = joined.indexOf('\n');
          if (newlineAt < 0) break;
          handleLine(joined.substring(0, newlineAt));
          joined = joined.substring(newlineAt + 1);
        }
        if (joined.isNotEmpty) buffer.add(joined);
      }

      try {
        final Response<ResponseBody> response = await _dio().post<ResponseBody>(
          endpoint,
          data: _payload(request),
          cancelToken: cancelToken,
          options: Options(responseType: ResponseType.stream),
        );
        final int? statusCode = response.statusCode;
        if (statusCode == null || statusCode < 200 || statusCode >= 300) {
          // 4xx is a configuration or credential problem: re-running the same
          // batch unchanged fails the same way.
          finishWithFailure(
            'http_status',
            retryable: statusCode != null && statusCode >= 500,
          );
          return;
        }
        final ResponseBody? body = response.data;
        if (body == null) {
          finishWithFailure('empty_body');
          return;
        }
        bodySubscription = body.stream
            .cast<List<int>>()
            .transform(
              utf8.decoder,
            )
            .listen(
              onText,
              onError: (Object _) {
                finishWithFailure('stream_error');
              },
              onDone: finish,
              cancelOnError: true,
            );
      } on Object {
        finishWithFailure('connection');
      }
    }

    controller
      ..onListen = () {
        unawaited(pump());
      }
      ..onCancel = () async {
        cancelled = true;
        if (!cancelToken.isCancelled) cancelToken.cancel();
        await bodySubscription?.cancel();
      };

    return controller.stream;
  }

  /// Sends one prompt and returns the assistant's raw answer text.
  ///
  /// Non-streaming, unlike [streamBatch]: a draft arrives as one JSON array
  /// which `RuleDraftResult.decode` reads in one shot, and a half-arrived array
  /// is not a half-usable rule set — it is an unparsable one. Asking for a full
  /// body also means the failure above an unreadable answer is one `empty`
  /// code instead of an error buried mid-stream.
  ///
  /// The returned text is returned **as-is**: no trimming, no fence stripping,
  /// no repair. The decoder owns every decision about the answer's shape, and
  /// a transport that "helpfully" cleaned it would discard the exact evidence
  /// that makes a model answer recognisably unusable.
  @override
  Future<String> draftRules(String prompt) async {
    // Same reason as [streamBatch]: an unauthenticated request would only
    // collect a 401 body, so report the real cause without opening a socket.
    if (!_canSend) {
      throw const RuleDraftException(
        RuleDraftException.missingApiKey,
        retryable: false,
      );
    }

    final Response<Object?> response;
    try {
      response = await _dio(accept: _acceptJson).post<Object?>(
        endpoint,
        data: _draftPayload(prompt),
      );
    } on DioException catch (error) {
      // Only the exception's kind is read. Its message and any response body
      // would carry the endpoint and model output derived from the user's
      // preference sentence.
      throw switch (error.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => const RuleDraftException(
          RuleDraftException.timeout,
        ),
        _ => const RuleDraftException(RuleDraftException.network),
      };
    } on Object {
      throw const RuleDraftException(RuleDraftException.network);
    }

    final int? statusCode = response.statusCode;
    if (statusCode == null) {
      // No status on a completed round trip: nothing identifies what answered.
      throw const RuleDraftException(RuleDraftException.network);
    }
    if (statusCode < 200 || statusCode >= 300) {
      throw RuleDraftException(
        RuleDraftException.httpStatus(statusCode),
        // 4xx is a credential or configuration answer: the same prompt with
        // the same settings fails identically. 5xx is the provider's problem.
        retryable: statusCode >= 500,
      );
    }

    // A provider that answered 200 with an unusable shape is a tool failure,
    // not a sentence the user wrote: an empty draft is a result the decoder can
    // carry, but an empty *content* means the model never replied at all.
    final String content = _extractMessageContent(response.data);
    if (content.trim().isEmpty) {
      throw const RuleDraftException(RuleDraftException.empty);
    }
    return content;
  }

  /// The one client both calls share.
  ///
  /// Built per request, not cached: a cached client would pin the key it was
  /// assembled with, so a caller that reuses this provider after the credential
  /// changes would keep sending the old one. Construction is cheap — a bare
  /// [Dio] with no adapter work — while the account-scoped request singleton
  /// stays out of reach on purpose (see the header).
  /// The configured third-party client, exposed for tests so the redirect pin
  /// and the Bilibili-host rejection can be exercised without a socket.
  @visibleForTesting
  Dio debugDio({String accept = _acceptEventStream}) => _dio(accept: accept);

  Dio _dio({String accept = _acceptEventStream}) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: timeout,
        receiveTimeout: timeout,
        sendTimeout: timeout,
        // Every status is read as a normal response: a 4xx body carries no delta
        // and must not become a thrown request error, and the draft call needs
        // the real status to build its `http_<status>` code.
        validateStatus: (_) => true,
        // One source of truth for the credential header: [contentGuardAiHeaders]
        // sends `Bearer <key>` only when a key exists AND the user did not
        // declare the endpoint as needing no auth, and omits the header entirely
        // otherwise. Its decision is what the offline header check exercises, so
        // this client cannot drift from the verified one.
        headers: contentGuardAiHeaders(
          apiKey: _apiKey,
          allowNoKey: allowNoKey,
          accept: accept,
        ),
        // A 3xx would be followed below Dio's interceptor chain, letting a
        // third-party endpoint bounce onto a Bilibili host.
        followRedirects: false,
      ),
    );
    // Same boundary as the summary provider: the user's AI endpoint (including
    // a local Ollama) may be anything except a Bilibili destination, and it
    // must never redirect to one.
    OpenApiPolicy.hardenThirdPartyDio(dio);
    return dio;
  }

  Map<String, Object?> _payload(AiBatchRequest request) => <String, Object?>{
    'model': model,
    'stream': true,
    // Deterministic sampling: the same batch must not change verdicts because of
    // sampling noise alone.
    'temperature': 0,
    'messages': <Object?>[
      <String, String>{'role': 'system', 'content': _systemPrompt()},
      <String, String>{'role': 'user', 'content': _userContent(request)},
    ],
  };

  /// Payload for one rule draft.
  ///
  /// No system message: `RuleDraftPrompt.buildPrompt` already carries the whole
  /// instruction text, and splitting it across two roles would let a future
  /// prompt edit leave half the rules outside the block it was written for.
  Map<String, Object?> _draftPayload(String prompt) => <String, Object?>{
    'model': model,
    'stream': false,
    'temperature': 0,
    'messages': <Object?>[
      <String, String>{'role': 'user', 'content': prompt},
    ],
  };

  String _systemPrompt() {
    final String categories = AiVerdictCategory.all.join(', ');
    return '你是一个评论质量判定器。对用户给出的每一条评论输出一个 JSON 对象，'
        '每行一个，除 JSON 外不要输出任何内容。字段：'
        'rowId（输入中的字符串，原样返回）、'
        'verdict（allow|suspect|block）、'
        'confidence（low|medium|high）、'
        'category（$categories 之一，无法判断时为 null）、'
        'reason（不超过 40 字的中性短语，不得包含链接、作者名或任何个人信息）。'
        '只根据文本内容判断，不要推测作者身份。';
  }

  String _userContent(AiBatchRequest request) {
    final List<String> lines = <String>[];
    final String? title = request.mediaTitle;
    if (title != null) lines.add('标题：$title');
    final String? summary = request.mediaSummary;
    if (summary != null) lines.add('简介：$summary');
    final String? stance = request.stance;
    if (stance != null) lines.add('读者立场：$stance');
    lines.add('待判定评论：');
    for (final AiBatchRow row in request.rows) {
      final Map<String, Object?> payload = <String, Object?>{
        'rowId': row.rowId,
        'text': row.text,
      };
      final String? parentText = row.parentText;
      if (parentText != null) payload['parentText'] = parentText;
      final String? threadHint = row.threadHint;
      if (threadHint != null) payload['threadHint'] = threadHint;
      lines.add(jsonEncode(payload));
    }
    return lines.join('\n');
  }

  /// Pulls `choices[0].message.content` out of one non-streaming body.
  ///
  /// Returns an empty string for every shape it cannot read, so the caller has
  /// exactly one "no content" case to map. The body is never logged here: it is
  /// model output about the user's own preference sentence. A provider that
  /// answers with a bare string (some compatible gateways do) yields that
  /// string, because the decoder — not this method — decides whether it is a
  /// usable answer.
  static String _extractMessageContent(Object? body) {
    final Object? decoded = body is String ? _tryDecode(body) : body;
    if (decoded is String) return decoded;
    if (decoded is! Map) return '';
    final Object? choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return '';
    final Object? first = choices.first;
    if (first is! Map) return '';
    final Object? message = first['message'];
    if (message is! Map) return '';
    final Object? content = message['content'];
    return content is String ? content : '';
  }

  static Object? _tryDecode(String raw) {
    try {
      return jsonDecode(raw);
    } on Object {
      return raw;
    }
  }

  /// Pulls `choices[0].delta.content` out of one SSE payload object.
  static String _extractDelta(Object? decoded) {
    if (decoded is! Map) return '';
    final Object? choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) return '';
    final Object? first = choices.first;
    if (first is! Map) return '';
    final Object? delta = first['delta'];
    if (delta is! Map) return '';
    final Object? content = delta['content'];
    return content is String ? content : '';
  }
}
