// edit from package:dio_cookie_manager
import 'dart:io';

import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/open_api_interceptor.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/accounts/account_health.dart';
import 'package:PiliPlus/utils/accounts/api_type.dart';
import 'package:PiliPlus/utils/accounts/identity_core/identity_snapshot.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, kDebugMode, visibleForTesting;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';

final _setCookieReg = RegExp('(?<=)(,)(?=[^;]+?=)');

/// Cookie / 身份注入拦截器（`open` 分支裁剪版）。
///
/// 已随私有接口一起删除：gRPC 元数据注入、`mobi_app` 公共参数 +
/// appkey/appsec 签名（`AppSign`）、自定义 API 主机还原（`api_hosts`）、
/// 私有 heartbeat 拦截。只保留官方网页请求需要的 cookie jar 注入、
/// 账号代际核对、鉴权探针隔离与脱敏错误提示。
class AccountManager extends Interceptor {
  AccountManager();

  static String blockServer = Pref.blockServer;

  /// 生命周期账号校验请求标记。
  ///
  /// 由 `AccountService` 的 probe 函数设置，普通请求不含这些键，
  /// 因此行为完全不变。
  static const authProbeExtra = 'pili.authProbe';

  /// token-only：请求该实例不带任何 cookie。
  static const tokenOnlyExtra = 'pili.tokenOnly';

  /// 发送前核对「发起校验的账号」是否仍然是当前选中的那个账号。
  static const expectedIdentityExtra = 'pili.expectedAccountIdentity';

  /// 完全跳过账号身份注入：不解析账号、不写回 `options.extra['account']`、
  /// 不注入 referer / cookie，响应也不落 cookie jar。
  ///
  /// 供 `OpenBilibiliClient` 的 OAuth2 / `arcopen` / Live Open Platform 请求
  /// 使用：这些请求的签名（`x-bili-*` HMAC）与匿名性都不能被应用账号身份污染。
  /// 必须在 `_resolveAccountSelection` **之前**检查，否则 `NoAccount` 会被
  /// 归一成 `AnonymousAccount` 并写回，使后续的 `NoAccount` 判断变成死代码。
  static const String skipAccountExtra = 'pili.skipAccount';

  static bool shouldSkipAccount(RequestOptions options) =>
      options.extra[skipAccountExtra] == true;

  static bool isAuthProbe(RequestOptions options) =>
      options.extra[authProbeExtra] == true;

  /// Toast output hook. Defaults to `SmartDialog.showToast`; tests can capture
  /// the **production message** without re-computing it.
  @visibleForTesting
  static void Function(String message)? debugToastSink;

  static void _notify(String message) {
    final sink = debugToastSink;
    if (sink != null) {
      sink(message);
      return;
    }
    SmartDialog.showToast(message);
  }

  static String getCookies(List<Cookie> cookies) {
    // Sort cookies by path (longer path first).
    cookies.sort((a, b) {
      if (a.path == null && b.path == null) {
        return 0;
      } else if (a.path == null) {
        return -1;
      } else if (b.path == null) {
        return 1;
      } else {
        return b.path!.length.compareTo(a.path!.length);
      }
    });
    return cookies.map((cookie) => '${cookie.name}=${cookie.value}').join('; ');
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    // 先于账号解析判断：`_resolveAccountSelection` 会把 `NoAccount` 换成
    // `AnonymousAccount` 并写回 extra，检查晚一步就没有「真正匿名」可言了。
    if (shouldSkipAccount(options)) return handler.next(options);

    final path = options.path;

    final resolved = _resolveAccountSelection(options, path);
    final account = resolved.account;

    if (account is NoAccount || _skipCookie(path)) return handler.next(options);

    // 代际核对：发起校验的账号若已被替换（同 mid 重新登录换 key/设备/cookie，
    // 或角色被切到别的账号），不能拿旧身份继续发这次请求。
    final expected = options.extra[expectedIdentityExtra];
    if (expected is AccountHealthIdentity && !expected.matches(account)) {
      return handler.reject(
        DioException.requestCancelled(requestOptions: options, reason: null),
        false,
      );
    }

    if (options.extra[tokenOnlyExtra] == true) {
      // token-only 校验：保留所选账号的公共身份头，但**不带任何 cookie**。
      // 否则「cookie 有效 + access_key 已失效」会被 cookie 洗成有效。
      options.headers.removeWhere(
        (key, _) => key.toLowerCase() == HttpHeaders.cookieHeader,
      );
      return handler.next(options);
    } else {
      // 注入 referer + 账号 cookie（官方网页视角，无任何私有身份头）。
      options.headers['referer'] ??= HttpString.baseUrl;
      account.cookieJar
          .loadForRequest(options.uri)
          .then((cookies) {
            final previousCookies =
                options.headers[HttpHeaders.cookieHeader] as String?;
            final newCookies = getCookies([
              ...?previousCookies
                  ?.split(';')
                  .where((e) => e.isNotEmpty)
                  .map(Cookie.fromSetCookieValue),
              ...cookies,
            ]);
            options.headers[HttpHeaders.cookieHeader] = newCookies.isNotEmpty
                ? newCookies
                : '';
            handler.next(options);
          })
          .catchError((Object e, StackTrace s) {
            final err = DioException(
              requestOptions: options,
              error: e,
              stackTrace: s,
            );
            handler.reject(err, true);
          });
      return;
    }
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    final options = response.requestOptions;
    // 跳过账号的请求不写回 cookie jar（见 [skipAccountExtra]）。
    if (shouldSkipAccount(options)) return handler.next(response);
    final path = options.path;
    if (options.extra['account'] is NoAccount ||
        isAuthProbe(options) ||
        _skipCookie(path)) {
      return handler.next(response);
    } else {
      final future = _saveCookies(
        response,
      ).whenComplete(() => handler.next(response));
      assert(() {
        future.catchError(
          (Object e, StackTrace s) {
            throw DioException(
              requestOptions: response.requestOptions,
              error: e,
              stackTrace: s,
            );
          },
        );
        return true;
      }());
    }
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final options = err.requestOptions;
    // 跳过账号的请求既不改动 cookie，也不进入账号相关的错误提示。
    if (shouldSkipAccount(options)) return handler.next(err);
    if (options.responseType == ResponseType.stream) {
      return handler.next(err);
    }
    if (err.requestOptions.method != 'POST' &&
        !isAuthProbe(err.requestOptions)) {
      toast(err);
    }
    // 校验请求不得把 Set-Cookie 写回 jar：校验过程本身不能改动被检查的凭证。
    if (isAuthProbe(err.requestOptions)) {
      return handler.next(err);
    }
    if (err.response != null) {
      _saveCookies(
        err.response!,
      ).whenComplete(() => handler.next(err)).catchError(
        (Object e, StackTrace s) {
          final error = DioException(
            requestOptions: err.response!.requestOptions,
            error: e,
            stackTrace: s,
          );
          handler.next(error);
        },
      );
    } else {
      handler.next(err);
    }
  }

  static void toast(DioException err) {
    // 校验请求可能带着 access_key，绝不进入 toast/debug 输出。
    if (isAuthProbe(err.requestOptions)) return;
    // 被 Open API 白名单拦截的请求：URL 的 query 里可能有
    // `access_key` / `client_secret` / `refresh_token` / `csrf`，因此只展示
    // 脱敏后的说明，绝不拼接原始 URI，也不 debugPrint 它。
    if (OpenApiEnforcementInterceptor.isBlocked(err)) {
      dioError(err).then(_notify).catchError((e) {
        debugPrint('dioError handler error: $e');
      });
      return;
    }
    String url = err.requestOptions.uri.toString();
    if (kDebugMode) debugPrint('🌹🌹ApiInterceptor: $url\n$err');
    dioError(err).then((res) => _notify(res + url)).catchError((e) {
      debugPrint('dioError handler error: $e');
    });
  }

  Future<void> _saveCookies(Response response) async {
    // 校验过程中的 Set-Cookie 不写回：检查凭证不能顺手改动凭证。
    if (isAuthProbe(response.requestOptions)) return;
    final Account account = Accounts.canonicalize(
      response.requestOptions.extra['account'] ??
          _findAccount(response.requestOptions.path),
    );
    final setCookies = response.headers[HttpHeaders.setCookieHeader];
    if (setCookies == null || setCookies.isEmpty) {
      return;
    }
    final List<Cookie> cookies = setCookies
        .map((str) => str.split(_setCookieReg))
        .expand((cookie) => cookie)
        .where((cookie) => cookie.isNotEmpty)
        .map(Cookie.fromSetCookieValue)
        .toList();
    final statusCode = response.statusCode ?? 0;
    final locations = response.headers[HttpHeaders.locationHeader] ?? const [];
    final isRedirectRequest = statusCode >= 300 && statusCode < 400;
    final originalUri = response.requestOptions.uri;
    final realUri = originalUri.resolveUri(response.realUri);
    await account.cookieJar.saveFromResponse(realUri, cookies);
    if (isRedirectRequest && locations.isNotEmpty) {
      final originalUri = response.realUri;
      await Future.wait(
        locations.map(
          (location) => account.cookieJar.saveFromResponse(
            // Resolves the location based on the current Uri.
            originalUri.resolve(location),
            cookies,
          ),
        ),
      );
    }
    await account.onChange();
  }

  static bool _skipCookie(String path) {
    return (blockServer.isNotEmpty && path.startsWith(blockServer)) ||
        path.contains('hdslb.com') ||
        path.contains('biliimg.com');
  }

  ({
    OwnerScopedIdentitySnapshot identity,
    Account account,
  })
  _resolveAccountSelection(
    RequestOptions options,
    String path,
  ) {
    final bound = options.extra['account'];
    // 将选定的账号绑定回请求，使响应/错误 cookie 落回到发起该请求的账号
    if (bound is Account && bound is! NoAccount) {
      final canonical = Accounts.canonicalize(bound);
      options.extra['account'] = canonical;
      return (
        identity: OwnerScopedIdentitySnapshot.fromAccount(canonical),
        account: canonical,
      );
    }
    // 当明确指定 NoAccount 时，使用真正匿名的身份
    if (bound is NoAccount) {
      final anonymous = AnonymousAccount();
      options.extra['account'] = anonymous;
      return (
        identity: OwnerScopedIdentitySnapshot.fromAccount(anonymous),
        account: anonymous,
      );
    }
    if (_isLoginApi(path)) {
      final anonymous = AnonymousAccount();
      options.extra['account'] = anonymous;
      return (
        identity: OwnerScopedIdentitySnapshot.fromAccount(anonymous),
        account: anonymous,
      );
    }
    final type = _accountTypeFor(path);
    final account = Accounts.get(type);
    options.extra['account'] = account;
    return (
      identity: Accounts.snapshot(type),
      account: account,
    );
  }

  Account _findAccount(String path) => _isLoginApi(path)
      ? AnonymousAccount()
      : Accounts.get(_accountTypeFor(path));

  /// 登录 / OAuth2 接口判定（匿名发出，不带已存 cookie）。
  static bool _isLoginApi(String path) => ApiType.loginApi.any(
    (prefix) => path.contains(prefix),
  );

  /// 账号类型判定：私有角色接口已删除，一律回落到主账号。
  static AccountType _accountTypeFor(String path) => AccountType.main;

  static Future<String> dioError(DioException error) async {
    final blocked = OpenApiEnforcementInterceptor.blockedUserMessage(error);
    if (blocked != null) return blocked;
    switch (error.type) {
      case .badCertificate:
        return '证书有误！';
      case .badResponse:
        return '服务器异常，请稍后重试！';
      case .cancel:
        return '请求已被取消，请重新请求';
      case .connectionError:
        return '连接错误，请检查网络设置';
      case .connectionTimeout:
        return '网络连接超时，请检查网络设置';
      case .receiveTimeout:
        return '响应超时，请稍后重试！';
      case .sendTimeout:
        return '发送请求超时，请检查网络设置';
      case .transformTimeout:
        return '转换响应数据超时！';
      case .unknown:
        String desc;
        try {
          desc = PlatformUtils.isMobile
              ? (await Connectivity().checkConnectivity()).first.desc
              : '';
        } catch (_) {
          desc = '';
        }
        return '$desc网络异常 ${error.error}';
    }
  }
}

extension _ConnectivityResultExt on ConnectivityResult {
  String get desc => const ['蓝牙', 'Wi-Fi', '局域', '流量', '无', '代理', '其他'][index];
}
