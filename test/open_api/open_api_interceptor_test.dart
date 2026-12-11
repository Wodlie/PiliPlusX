import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/http/open_api_interceptor.dart';
import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

/// An adapter that records every invocation; any call from a rejected request
/// proves the transport layer leaked.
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
        '{"code":0,"data":{}}',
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

Dio _dioWith(_CountingAdapter adapter) =>
    Dio(
        BaseOptions(
          baseUrl: 'https://api.bilibili.com',
          validateStatus: (status) => status != null && status < 300,
        ),
      )
      ..interceptors.add(OpenApiEnforcementInterceptor(customHosts: const []))
      ..httpClientAdapter = adapter;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OpenApiEnforcementInterceptor', () {
    late _CountingAdapter adapter;
    late Dio dio;

    setUp(() {
      adapter = _CountingAdapter();
      dio = _dioWith(adapter);
    });

    test('rejects undocumented Bilibili URL with zero adapter calls', () async {
      Object? caught;
      try {
        await dio.get('/x/web-interface/view?aid=1');
      } on DioException catch (e) {
        caught = e;
      }

      expect(caught, isA<DioException>());
      final error = caught as DioException;
      expect(error.type, DioExceptionType.cancel);
      expect(error.error, isA<OpenApiBlockedException>());
      expect(
        (error.error as OpenApiBlockedException).uri.path,
        '/x/web-interface/view',
      );
      expect(error.message, contains('open-api-blocked'));
      expect(adapter.calls, 0, reason: '被拒绝的请求不得触达 adapter');
      expect(OpenApiEnforcementInterceptor.isBlocked(error), isTrue);
    });

    test('rejects legacy app-host endpoint with zero adapter calls', () async {
      const absolute = 'https://app.bilibili.com/x/v2/feed/index';
      await expectLater(
        dio.get(absolute),
        throwsA(
          isA<DioException>()
              .having((e) => e.type, 'type', DioExceptionType.cancel)
              .having(
                (e) => e.requestOptions.uri.toString(),
                'uri',
                absolute,
              ),
        ),
      );
      expect(adapter.calls, 0);
    });

    test('rejects non-HTTPS Bilibili URL before I/O', () async {
      await expectLater(
        dio.get('http://api.bilibili.com/x/web-interface/nav'),
        throwsA(isA<DioException>()),
      );
      expect(adapter.calls, 0);
    });

    test('rejects Gaia activation telemetry before I/O', () async {
      await expectLater(
        dio.post(
          'https://api.bilibili.com/x/internal/gaia-gateway/ExClimbCongLing',
          data: const {'header': {}},
        ),
        throwsA(isA<DioException>()),
      );
      expect(adapter.calls, 0);
    });

    test(
      'allows an allowlisted OAuth endpoint and reaches the adapter',
      () async {
        final response = await dio.post(
          OpenApiPolicy.oauthTokenUrl,
          data: const {'grant_type': 'authorization_code'},
          options: Options(followRedirects: true, maxRedirects: 5),
        );
        expect(response.statusCode, 200);
        expect(adapter.calls, 1);
        expect(adapter.requests.single.uri.host, 'api.bilibili.com');
        expect(
          adapter.requests.single.followRedirects,
          isFalse,
          reason: '3xx 绝不能被 adapter 静默跟进（可能跳到未公开接口/私有 IP）',
        );
      },
    );

    test(
      'forces followRedirects = false even when the caller opts in',
      () async {
        await dio.get(
          'https://api.github.com/repos/Wodlie/PiliPlusX/releases',
          options: Options(followRedirects: true, maxRedirects: 10),
        );
        expect(adapter.calls, 1);
        expect(adapter.requests.single.followRedirects, isFalse);
      },
    );

    test('allows documented arcopen and live-open endpoints', () async {
      await dio.get(
        '${OpenApiPolicy.arcopenBaseUrl}/arcopen/fn/user/account/info',
      );
      await dio.post(
        '${OpenApiPolicy.liveOpenBaseUrl}/v2/app/start',
        data: const {'room_id': 1},
      );
      expect(adapter.calls, 2);
    });

    test('non-Bilibili HTTPS public endpoints pass through', () async {
      await dio.get('https://api.github.com/repos/Wodlie/PiliPlusX/releases');
      expect(adapter.calls, 1);
      expect(adapter.requests.single.uri.host, 'api.github.com');
    });

    test('custom API host is enforced as Bilibili', () async {
      final customDio =
          Dio(
              BaseOptions(
                validateStatus: (status) => status != null && status < 300,
              ),
            )
            ..interceptors.add(
              OpenApiEnforcementInterceptor(
                customHosts: const [
                  'https://mirror.example.com/bili',
                ],
              ),
            )
            ..httpClientAdapter = adapter;

      await expectLater(
        customDio.get('https://mirror.example.com/bili/x/web-interface/view'),
        throwsA(isA<DioException>()),
      );
      expect(adapter.calls, 0);
    });

    test('blockedUserMessage extracts the explanation', () async {
      Object? caught;
      try {
        await dio.get('/x/web-interface/view');
      } on DioException catch (e) {
        caught = e;
      }
      final message = OpenApiEnforcementInterceptor.blockedUserMessage(caught);
      expect(message, isNotNull);
      expect(message, contains('open-api-blocked'));
      expect(
        OpenApiEnforcementInterceptor.blockedUserMessage(
          {'message': message},
        ),
        message,
      );
      expect(
        OpenApiEnforcementInterceptor.blockedUserMessage(
          {'message': '正常错误'},
        ),
        isNull,
      );
    });

    test('pruned CDN speed-test dialog is removed and Request attaches enforcement interceptor', () {
      expect(
        File('lib/pages/setting/widgets/select_dialog.dart').existsSync(),
        isFalse,
        reason: '旧设置页 CDN 测速弹窗应已随消费端页面删除',
      );
      final initSource = File('lib/http/init.dart').readAsStringSync();
      expect(
        initSource,
        contains('OpenApiEnforcementInterceptor'),
        reason: 'lib/http/init.dart 必须挂载 OpenApiEnforcementInterceptor',
      );
    });
  });
}
