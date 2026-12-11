import 'dart:convert';
import 'dart:typed_data';

import 'dart:io';

import 'package:PiliPlus/http/open_api_interceptor.dart';
import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/http/open_bilibili_client.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

/// Capturing adapter; the gRPC short-circuit test proves it is never touched.
final class _CaptureAdapter implements HttpClientAdapter {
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
        jsonEncode({
          'code': 0,
          'data': {'mid': 1, 'name': 'tester'},
        }),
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

Dio _capturingDio(_CaptureAdapter adapter) => Dio(
  BaseOptions(validateStatus: (status) => status != null && status < 300),
)..httpClientAdapter = adapter;

/// A Dio with the *real* production interception stack for Open Platform calls:
/// the allowlist enforcement interceptor plus a real `AccountManager`.
Dio _realStackDio(_CaptureAdapter adapter) {
  final dio = Dio(
    BaseOptions(validateStatus: (status) => status != null && status < 300),
  );
  dio.interceptors
    ..add(OpenApiEnforcementInterceptor(customHosts: const []))
    ..add(AccountManager());
  dio.httpClientAdapter = adapter;
  return dio;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    // `AccountManager` reads `Pref.blockServer` on first use, which needs the
    // real (temporary) Hive box.
    tempDir = await Directory.systemTemp.createTemp('pili_open_client_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  group('OAuth2 authorize URL', () {
    late OpenBilibiliClient client;

    setUp(() {
      client = OpenBilibiliClient(dio: Dio());
    });

    test('uses the documented passport page and required parameters', () {
      final uri = client.buildAuthorizeUrl(
        clientId: 'my-client-id',
        state: 'csrf-state',
      );
      expect(
        '${uri.scheme}://${uri.host}${uri.path}',
        'https://passport.bilibili.com/register/pc_oauth2.html',
      );
      expect(uri.queryParameters['client_id'], 'my-client-id');
      expect(uri.queryParameters['response_type'], 'code');
      expect(uri.queryParameters['state'], 'csrf-state');
      expect(uri.queryParameters.containsKey('redirect_uri'), isFalse);
    });

    test('includes redirect_uri only when provided', () {
      final uri = client.buildAuthorizeUrl(
        clientId: 'my-client-id',
        redirectUri: 'https://app.example.com/oauth/callback',
      );
      expect(
        uri.queryParameters['redirect_uri'],
        'https://app.example.com/oauth/callback',
      );
    });
  });

  group('Live Open Platform signer', () {
    const credentials = LiveOpenCredentials(
      accessKeyId: 'access-key-id',
      appSecret: 'app-secret',
    );

    test('content MD5 is lowercase hex of the raw body', () {
      expect(
        LiveOpenSigner.contentMd5('{"a":1}'),
        'bb6cb5c68df4652941caf652a366f2d8',
      );
    });

    test('signature is deterministic for fixed timestamp/nonce', () {
      final first = LiveOpenSigner.sign(
        credentials: credentials,
        body: '{"room_id":1}',
        timestamp: '1700000000',
        nonce: 'fixed-nonce',
      );
      final second = LiveOpenSigner.sign(
        credentials: credentials,
        body: '{"room_id":1}',
        timestamp: '1700000000',
        nonce: 'fixed-nonce',
      );
      expect(first.values, equals(second.values));
      expect(first.authorization, second.authorization);
      expect(
        first.authorization,
        matches(RegExp(r'^[0-9a-f]{64}$')),
        reason: 'HMAC-SHA256 十六进制签名',
      );
    });

    test('signature changes when the body changes', () {
      final a = LiveOpenSigner.sign(
        credentials: credentials,
        body: '{"room_id":1}',
        timestamp: '1700000000',
        nonce: 'fixed-nonce',
      );
      final b = LiveOpenSigner.sign(
        credentials: credentials,
        body: '{"room_id":2}',
        timestamp: '1700000000',
        nonce: 'fixed-nonce',
      );
      expect(a.authorization, isNot(b.authorization));
    });

    test('contains every required documented header', () {
      final headers = LiveOpenSigner.sign(
        credentials: credentials,
        body: '{}',
        timestamp: '1700000000',
        nonce: 'n',
      );
      for (final header in [
        LiveOpenSignedHeaders.accessKeyIdHeader,
        LiveOpenSignedHeaders.contentMd5Header,
        LiveOpenSignedHeaders.signatureMethodHeader,
        LiveOpenSignedHeaders.nonceHeader,
        LiveOpenSignedHeaders.signatureVersionHeader,
        LiveOpenSignedHeaders.timestampHeader,
        LiveOpenSignedHeaders.authorizationHeader,
      ]) {
        expect(headers.values, contains(header));
        expect(headers.values[header], isNotEmpty);
      }
      expect(
        headers.values[LiveOpenSignedHeaders.signatureMethodHeader],
        'HMAC-SHA256',
      );
      expect(
        headers.values[LiveOpenSignedHeaders.signatureVersionHeader],
        '1.0',
      );
      expect(LiveOpenSigner.signatureVersion, '1.0');
      expect(headers.values['x-bili-accesskeyid'], 'access-key-id');
    });
  });

  group('typed arcopen methods', () {
    late _CaptureAdapter adapter;
    late OpenBilibiliClient client;

    setUp(() {
      adapter = _CaptureAdapter();
      client = OpenBilibiliClient(dio: _capturingDio(adapter));
    });

    test('accountInfo maps the documented payload', () async {
      final info = await client.accountInfo(accessToken: 'TOKEN');
      expect(info.mid, 1);
      expect(info.name, 'tester');
      expect(adapter.calls, 1);
      expect(
        adapter.requests.single.uri.toString(),
        'https://member.bilibili.com/arcopen/fn/user/account/info',
      );
      expect(
        adapter.requests.single.headers['Authorization'],
        'Bearer TOKEN',
      );
    });

    test('rejects endpoints outside the documented allowlist', () {
      // The client has no typed method for these; the transport interceptor is
      // the enforcement point. Guard the contract directly instead.
      for (final url in [
        'https://api.bilibili.com/x/web-interface/view',
        'https://api.bilibili.com/x/v2/feed/index',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
        );
      }
    });
  });

  group('account isolation and request encoding', () {
    late _CaptureAdapter adapter;
    late OpenBilibiliClient client;

    setUp(() {
      adapter = _CaptureAdapter();
      client = OpenBilibiliClient(
        dio: _capturingDio(adapter),
        liveCredentials: const LiveOpenCredentials(
          accessKeyId: 'access-key-id',
          appSecret: 'app-secret',
        ),
      );
    });

    test(
      'every request opts out of AccountManager identity injection',
      () async {
        await client.accountInfo(accessToken: 'TOKEN');
        expect(
          AccountManager.shouldSkipAccount(adapter.requests.single),
          isTrue,
          reason: 'OAuth2/arcopen 请求不得注入私有 x-bili-* 头或会话 cookie',
        );
      },
    );

    test('exchangeCode uses form-urlencoded content type', () async {
      await expectLater(
        client.exchangeCode(
          clientId: 'client',
          clientSecret: 'secret',
          code: 'code',
        ),
        throwsA(isA<OpenApiException>()),
        reason: 'capture adapter intentionally returns no token',
      );
      final options = adapter.requests.single;
      expect(options.contentType, Headers.formUrlEncodedContentType);
      expect(AccountManager.shouldSkipAccount(options), isTrue);
    });

    test('refreshToken uses form-urlencoded content type', () async {
      await expectLater(
        client.refreshToken(
          clientId: 'client',
          clientSecret: 'secret',
          refreshToken: 'refresh',
        ),
        throwsA(isA<OpenApiException>()),
        reason: 'capture adapter intentionally returns no token',
      );
      final options = adapter.requests.single;
      expect(options.contentType, Headers.formUrlEncodedContentType);
      expect(AccountManager.shouldSkipAccount(options), isTrue);
    });

    test('Live Open requests send the exact signed JSON string', () async {
      final payload = {'room_id': 1, 'uid': 42};
      await client.liveAppStart(
        payload: payload,
        now: DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000),
        nonce: 'fixed-nonce',
      );
      final options = adapter.requests.single;
      expect(options.data, isA<String>());
      final body = options.data as String;
      expect(body, jsonEncode(payload));
      expect(
        options.contentType,
        Headers.jsonContentType,
        reason: 'JSON 内容必须显式声明 application/json',
      );
      expect(options.headers['Accept'], Headers.jsonContentType);
      expect(AccountManager.shouldSkipAccount(options), isTrue);
      final signed = LiveOpenSigner.sign(
        credentials: const LiveOpenCredentials(
          accessKeyId: 'access-key-id',
          appSecret: 'app-secret',
        ),
        body: body,
        timestamp: '1700000000',
        nonce: 'fixed-nonce',
      );
      expect(
        options.headers[LiveOpenSignedHeaders.contentMd5Header],
        signed.values[LiveOpenSignedHeaders.contentMd5Header],
        reason: 'MD5 必须覆盖实际发送的那个 JSON 字符串',
      );
      expect(
        options.headers[LiveOpenSignedHeaders.authorizationHeader],
        signed.authorization,
      );
    });
  });

  group('AccountManager isolation with the real interceptor stack', () {
    late _CaptureAdapter adapter;
    late OpenBilibiliClient client;

    setUp(() {
      adapter = _CaptureAdapter();
      client = OpenBilibiliClient(
        dio: _realStackDio(adapter),
        liveCredentials: const LiveOpenCredentials(
          accessKeyId: 'access-key-id',
          appSecret: 'app-secret',
        ),
      );
    });

    void expectNoAccountInjection(RequestOptions options) {
      expect(
        options.extra[AccountManager.skipAccountExtra],
        isTrue,
        reason: 'Open Platform 请求必须带 skipAccountExtra 标记',
      );
      for (final header in [
        'env',
        'app-key',
        'x-bili-aurora-zone',
        'referer',
        'cookie',
      ]) {
        expect(
          options.headers.keys.map((key) => key.toLowerCase()),
          isNot(contains(header)),
          reason: 'AccountManager 不得注入 $header',
        );
      }
    }

    test('OAuth2 exchangeCode is not polluted by account identity', () async {
      await expectLater(
        client.exchangeCode(
          clientId: 'client',
          clientSecret: 'TOP_SECRET&access_key=KEY123',
          code: 'code',
        ),
        throwsA(isA<OpenApiException>()),
        reason: 'capture adapter intentionally returns no token',
      );
      expect(adapter.calls, 1);
      final options = adapter.requests.single;
      expectNoAccountInjection(options);
      expect(
        options.extra['account'],
        isNull,
        reason: 'skip 标记必须先于 _resolveAccountSelection 生效',
      );
    });

    test('OAuth2 refreshToken is not polluted by account identity', () async {
      await expectLater(
        client.refreshToken(
          clientId: 'client',
          clientSecret: 'TOP_SECRET&access_key=KEY123',
          refreshToken: 'refresh',
        ),
        throwsA(isA<OpenApiException>()),
      );
      expectNoAccountInjection(adapter.requests.single);
    });

    test('arcopen requests are not polluted by account identity', () async {
      await client.accountInfo(accessToken: 'TOKEN');
      expect(adapter.calls, 1);
      final options = adapter.requests.single;
      expectNoAccountInjection(options);
      expect(options.headers['Authorization'], 'Bearer TOKEN');
    });

    test(
      'Live Open Platform keeps its signed headers and stays account-free',
      () async {
        await client.liveAppStart(
          payload: {'room_id': 1},
          now: DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000),
          nonce: 'fixed-nonce',
        );
        expect(adapter.calls, 1);
        final options = adapter.requests.single;
        expectNoAccountInjection(options);
        for (final header in [
          LiveOpenSignedHeaders.accessKeyIdHeader,
          LiveOpenSignedHeaders.contentMd5Header,
          LiveOpenSignedHeaders.signatureMethodHeader,
          LiveOpenSignedHeaders.nonceHeader,
          LiveOpenSignedHeaders.signatureVersionHeader,
          LiveOpenSignedHeaders.timestampHeader,
          LiveOpenSignedHeaders.authorizationHeader,
        ]) {
          expect(
            options.headers[header],
            isNotEmpty,
            reason: 'Live Open Platform 签名头 $header 不得被账号拦截器覆盖',
          );
        }
      },
    );
  });

}
