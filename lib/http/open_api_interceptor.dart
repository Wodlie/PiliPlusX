import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:dio/dio.dart';

/// Transport-level enforcement for the `open` branch.
///
/// Registered as the **first** interceptor on `Request.dio` and on the HTTP/1.1
/// fallback client, so a blocked request is rejected before the retry/custom
/// host/HK/log interceptors and, most importantly, before any adapter I/O.
///
/// Only Bilibili-family destinations are restricted: this branch is a
/// "Bilibili Open Platform only" client, not a general-purpose network lockdown
/// (update checks to GitHub and the user's own third-party AI endpoints still
/// use their documented public HTTPS URLs).
final class OpenApiEnforcementInterceptor extends Interceptor {
  OpenApiEnforcementInterceptor({this.customHosts});

  /// Optional explicit custom-host list for tests; production reads `Pref`.
  final Iterable<String>? customHosts;

  static const String blockedExtraKey = 'pili.openApiBlocked';

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final exception = OpenApiPolicy.validateRequest(
      options.uri,
      customHosts: customHosts,
    );
    // Never let the adapter follow a 3xx: even an allowlisted Open Platform
    // URL could redirect to an undocumented Bilibili endpoint or private IP,
    // which would bypass the policy because redirects happen below Dio's
    // interceptor chain. Every request (allowed or rejected) is pinned here.
    options.followRedirects = false;
    if (exception == null) {
      return handler.next(options);
    }
    options.extra[blockedExtraKey] = true;
    handler.reject(
      DioException(
        requestOptions: options,
        type: DioExceptionType.cancel,
        error: exception,
        message: exception.userMessage,
      ),
    );
  }

  /// Whether [error] originated from the Open API allowlist (as opposed to a
  /// user cancellation, which uses the same `DioExceptionType.cancel`).
  static bool isBlocked(DioException error) =>
      error.error is OpenApiBlockedException ||
      error.requestOptions.extra[blockedExtraKey] == true;

  /// Extract the user-facing message from a `DioException` or from a
  /// `Request` wrapper response (`Map{'message': ...}`).
  static String? blockedUserMessage(Object? value) {
    if (value is OpenApiBlockedException) return value.userMessage;
    if (value is DioException && isBlocked(value)) {
      final inner = value.error;
      return inner is OpenApiBlockedException
          ? inner.userMessage
          : value.message;
    }
    if (value is Map) {
      final message = value['message'];
      if (message is String && OpenApiBlockedException.isBlockedText(message)) {
        return message;
      }
    }
    if (value is String && OpenApiBlockedException.isBlockedText(value)) {
      return value;
    }
    return null;
  }
}
