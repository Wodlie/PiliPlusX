import 'dart:typed_data';

import 'package:PiliPlus/http/content_guard_ai_provider.dart';
import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/http/openai_compatible_summary_provider.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

/// A capturing adapter: any call from a rejected request proves the third-party
/// AI client leaked into the Bilibili API.
final class _CountingAdapter implements HttpClientAdapter {
  int calls = 0;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    calls++;
    requests.add(options);
    return Future.value(
      ResponseBody.fromString(
        '{"choices":[{"message":{"content":"ok"}}]}',
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      ),
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Regression: user-configured third-party AI endpoints can never be pointed at
/// a Bilibili host and can never 3xx-bounce onto one, while local/private
/// endpoints (a local Ollama) stay usable.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _CountingAdapter adapter;

  setUp(() => adapter = _CountingAdapter());

  /// The production summary-provider client, pointed at a recorder.
  Dio summaryDio() => OpenAiCompatibleSummaryProvider.debugBuildDio(
    baseUrl: Uri.parse('https://ai.example.com/v1/'),
    apiKey: 'KEY',
    timeout: const Duration(seconds: 5),
  )..httpClientAdapter = adapter;

  /// The production content-guard client, pointed at a recorder.
  Dio guardDio() => ContentGuardAiProvider(
    endpoint: 'https://ai.example.com/v1/chat/completions',
    apiKey: 'KEY',
    model: 'model',
  ).debugDio()..httpClientAdapter = adapter;

  test('summary provider pins followRedirects = false', () {
    expect(summaryDio().options.followRedirects, isFalse);
    expect(guardDio().options.followRedirects, isFalse);
  });

  test('summary provider rejects Bilibili hosts before adapter I/O', () async {
    final dio = summaryDio();
    for (final url in [
      'https://api.bilibili.com/x/web-interface/view',
      'https://member.bilibili.com/arcopen/fn/user/account/info',
      'https://upos-sz-mirrorali.bilivideo.net/x',
      'https://upos-sz-mirrorali.akamaized.net/x',
      'https://b23.tv/abc',
    ]) {
      await expectLater(
        dio.get(url),
        throwsA(
          isA<DioException>()
              .having((e) => e.type, 'type', DioExceptionType.cancel)
              .having(
                (e) => e.error,
                'error',
                isA<OpenApiBlockedException>(),
              ),
        ),
        reason: url,
      );
    }
    expect(adapter.calls, 0, reason: 'Bilibili 目标不得触达 adapter');
  });

  test('content-guard provider rejects Bilibili hosts', () async {
    await expectLater(
      guardDio().post(
        'https://api.bilibili.com/x/web-interface/view',
        data: const {'model': 'm'},
      ),
      throwsA(
        isA<DioException>()
            .having((e) => e.type, 'type', DioExceptionType.cancel)
            .having((e) => e.error, 'error', isA<OpenApiBlockedException>()),
      ),
    );
    expect(adapter.calls, 0);
  });

  test('local/private AI endpoints remain usable', () async {
    for (final dio in [summaryDio(), guardDio()]) {
      final response = await dio.post(
        'http://127.0.0.1:11434/v1/chat/completions',
        data: const {'model': 'm'},
      );
      expect(response.statusCode, 200);
      expect(adapter.requests.last.uri.host, '127.0.0.1');
      expect(
        adapter.requests.last.followRedirects,
        isFalse,
        reason: '即使请求级 opt-in，也必须被 interceptor 钉死',
      );
    }
    expect(adapter.calls, 2);
  });

  test('non-Bilibili public AI endpoints still pass', () async {
    final response = await summaryDio().post(
      'https://ai.example.com/v1/chat/completions',
      data: const {'model': 'm'},
    );
    expect(response.statusCode, 200);
    expect(adapter.calls, 1);
  });
}
