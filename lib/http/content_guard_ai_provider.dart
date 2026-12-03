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
library;

import 'dart:async';
import 'dart:convert';

import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';
import 'package:dio/dio.dart';

/// Streams verdict text from an OpenAI-compatible `/chat/completions` endpoint.
final class ContentGuardAiProvider implements AiVerdictTransport {
  ContentGuardAiProvider({
    required this.endpoint,
    required String apiKey,
    required this.model,
    this.timeout = const Duration(seconds: 30),
  }) : _apiKey = apiKey.trim();

  /// Full chat-completions URL, for example `https://host/v1/chat/completions`.
  /// Supplied by the caller: nothing here is hardcoded.
  final String endpoint;

  /// Model name sent in the payload.
  final String model;

  /// Connect/send/receive timeout applied to every request.
  final Duration timeout;

  final String _apiKey;

  static const String _doneSentinel = '[DONE]';
  static const String _dataPrefix = 'data:';

  @override
  Stream<String> streamBatch(AiBatchRequest request) {
    // No key means no request: reporting a stable failure beats sending an
    // unauthenticated call whose 401 body would then be parsed as a stream.
    if (_apiKey.isEmpty) {
      return Stream<String>.error(
        const AiTransportException('missing_api_key', retryable: false),
      );
    }

    final StreamController<String> controller = StreamController<String>();
    final CancelToken cancelToken = CancelToken();
    StreamSubscription<List<int>>? bodySubscription;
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
      controller.addError(AiTransportException(code, retryable: retryable));
      controller.close();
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
          final StreamSubscription<List<int>>? body = bodySubscription;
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
        bodySubscription = body.stream.cast<List<int>>().transform(
          utf8.decoder,
        ).listen(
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

  Dio _dio() => Dio(
    BaseOptions(
      connectTimeout: timeout,
      receiveTimeout: timeout,
      sendTimeout: timeout,
      // Every status is read as a normal response: a 4xx body carries no delta
      // and must not become a thrown request error.
      validateStatus: (_) => true,
      headers: <String, String>{
        'authorization': 'Bearer $_apiKey',
        'content-type': Headers.jsonContentType,
        'accept': 'text/event-stream',
      },
    ),
  );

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
