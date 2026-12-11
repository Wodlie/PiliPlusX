import 'dart:io';

import 'package:PiliPlus/http/auth_probe_log_interceptor.dart';
import 'package:PiliPlus/http/open_api_interceptor.dart';
import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/http/sensitive_log.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Regression: a blocked request never surfaces its URI/query in a toast or
/// debug log. Query strings can carry `access_key`, `client_secret`,
/// `refresh_token` or `csrf`.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  final List<String> toasts = [];
  final List<String> printed = [];
  late DebugPrintCallback originalDebugPrint;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_open_toast_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();

    originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) printed.add(message);
    };
    AccountManager.debugToastSink = toasts.add;
  });

  tearDownAll(() async {
    AccountManager.debugToastSink = null;
    debugPrint = originalDebugPrint;
    await GStorage.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  setUp(() {
    toasts.clear();
    printed.clear();
  });

  DioException blockedError(String url) {
    final options = RequestOptions(path: url);
    return DioException(
      requestOptions: options,
      type: DioExceptionType.cancel,
      error: OpenApiBlockedException(
        Uri.parse(url),
        reason: '未登记',
      ),
      message: 'blocked',
    );
  }

  test('blocked errors toast only the sanitized explanation', () async {
    const url =
        'https://api.bilibili.com/x/web-interface/view'
        '?access_key=SECRET_KEY&client_secret=SECRET_CLIENT'
        '&refresh_token=SECRET_REFRESH&csrf=SECRET_CSRF';
    AccountManager.toast(blockedError(url));
    // dioError resolves asynchronously.
    await Future<void>.delayed(Duration.zero);

    expect(toasts, hasLength(1));
    final toast = toasts.single;
    expect(
      OpenApiBlockedException.isBlockedText(toast),
      isTrue,
      reason: '必须保留 blocked 标记以便 UI 展示回退卡片',
    );
    for (final secret in [
      'SECRET_KEY',
      'SECRET_CLIENT',
      'SECRET_REFRESH',
      'SECRET_CSRF',
      'access_key',
      'client_secret',
      'refresh_token',
      'csrf',
    ]) {
      expect(toast, isNot(contains(secret)), reason: 'toast 泄漏 $secret');
      expect(
        printed.join('\n'),
        isNot(contains(secret)),
        reason: 'debugPrint 泄漏 $secret',
      );
    }
    expect(printed, isEmpty, reason: '被拦截请求不得打印原始 URL');
  });

  test(
    'a blocked request emits zero log lines through the real log chain',
    () async {
      // Production order: enforcement first, then the masked logger.
      final dio = Dio()
        ..interceptors.add(OpenApiEnforcementInterceptor(customHosts: const []))
        ..interceptors.add(AuthProbeLogInterceptor());
      final logger = dio.interceptors
          .whereType<AuthProbeLogInterceptor>()
          .single;
      final original = logger.logPrint;
      final lines = <String>[];
      logger.logPrint = (object) => lines.add('$object');
      addTearDown(() => logger.logPrint = original);

      const url =
          'https://api.bilibili.com/x/web-interface/view'
          '?client_secret=TOP_SECRET&access_key=KEY123';
      await expectLater(
        dio.get(url),
        throwsA(isA<DioException>()),
        reason: '未登记接口必须在 adapter I/O 之前被拒绝',
      );

      expect(lines, isEmpty, reason: '被拦截请求不得产生任何日志（含 client_secret 的 URL）');
      expect(lines.join('\n'), isNot(contains('client_secret')));
      expect(lines.join('\n'), isNot(contains('TOP_SECRET&access_key=KEY123')));
    },
  );

  test(
    'SensitiveLog masks client_secret / app_secret / appsec / authorization',
    () {
      const raw =
          'uri: https://api.bilibili.com/x?client_secret=TOP_SECRET&access_key=KEY123'
          '&app_secret=APPSECRET_VALUE&appsec=APPSEC_VALUE'
          '&authorization=Bearer AUTH_VALUE&mid=1';
      final masked = SensitiveLog.maskLine(raw);
      for (final secret in [
        'TOP_SECRET&access_key=KEY123',
        'APPSECRET_VALUE',
        'APPSEC_VALUE',
        'AUTH_VALUE',
      ]) {
        expect(masked, isNot(contains(secret)), reason: secret);
      }
      expect(masked, contains('mid=1'), reason: '非敏感参数保持原样');
      expect(masked, contains('***'));

      // JSON-quoted forms are the same regex family.
      final maskedJson = SensitiveLog.maskLine(
        'body: {"client_secret":"TOP_SECRET&access_key=KEY123",'
        '"app_secret":"APPSECRET_VALUE","appsec":"APPSEC_VALUE",'
        '"authorization":"Bearer AUTH_VALUE","mid":1}',
      );
      for (final secret in [
        'TOP_SECRET&access_key=KEY123',
        'APPSECRET_VALUE',
        'APPSEC_VALUE',
        'AUTH_VALUE',
      ]) {
        expect(maskedJson, isNot(contains(secret)), reason: secret);
      }
      expect(maskedJson, contains('"mid":1'));
    },
  );

  test('blocked errors are recognised regardless of transport wrapper', () {
    final error = DioException(
      requestOptions: RequestOptions(
        path: 'https://api.bilibili.com/x/web-interface/view',
        extra: const {OpenApiEnforcementInterceptor.blockedExtraKey: true},
      ),
      type: DioExceptionType.cancel,
    );
    expect(OpenApiEnforcementInterceptor.isBlocked(error), isTrue);
  });
}
