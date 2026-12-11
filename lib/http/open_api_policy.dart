import 'dart:io';

import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:dio/dio.dart';

/// Official Bilibili Open Platform documentation used as the single source of
/// truth for the `open` branch allowlist.
const String openApiDocUrl = 'https://open.bilibili.com/doc';

/// Bilibili-owned root domains. Every request to one of these (or a
/// sub-domain) must match an explicitly documented Open Platform endpoint.
const Set<String> bilibiliRootDomains = {
  'bilibili.com',
  'biliapi.com',
  'biliapi.net',
  'bilivideo.com',
  'bilivideo.cn',
  'hdslb.com',
  'b23.tv',
  'biliimg.com',
  'bilibili.tv',
  'bilivideo.net',
  'szbdyd.com',
  'acg.tv',
  'bili22.cn',
  'bili23.cn',
  'bili33.cn',
  'bili2233.cn',
};

/// One documented endpoint: exact HTTPS scheme + host + path.
final class OpenApiEndpoint {
  const OpenApiEndpoint(this.url, {this.description = ''});

  final String url;
  final String description;

  String get scheme => Uri.parse(url).scheme;
  String get host => Uri.parse(url).host;
  String get path => Uri.parse(url).path;
}

/// A blocked transport call.
///
/// This is deliberately a plain `Exception` (not a `DioException`) so callers
/// can recognise it inside `DioException.error` and surface the explanation to
/// the user.
final class OpenApiBlockedException implements Exception {
  OpenApiBlockedException(
    this.uri, {
    this.reason = '未在 open.bilibili.com 文档中登记',
  });

  /// Marker embedded in the user-facing message so UI layers that only receive
  /// a string (for example the shared [HttpError] widget) can recognise a
  /// blocked call and offer the WebView fallback.
  static const String blockedMarker = '[open-api-blocked]';

  final Uri uri;
  final String reason;

  /// Message shown in toasts, logs and error states. It intentionally carries
  /// no credentials, cookies or signatures.
  String get userMessage =>
      '$blockedMarker Open API 安全模式：已拦截未公开的 Bilibili 接口'
      '（${uri.scheme}://${uri.host}${uri.path}）。'
      '本分支仅允许 $openApiDocUrl 中登记的官方接口，'
      '你可以打开 Bilibili 官方网页继续操作。';

  /// Whether a rendered message originated from this exception.
  static bool isBlockedText(String? message) =>
      message != null && message.contains(blockedMarker);

  @override
  String toString() => '$userMessage [$reason]';
}

abstract final class OpenApiPolicy {
  // ── OAuth2 (open.bilibili.com/doc) ──────────────────────────────────────
  static const String oauthTokenUrl =
      'https://api.bilibili.com/x/account-oauth2/v1/token';
  static const String oauthRefreshTokenUrl =
      'https://api.bilibili.com/x/account-oauth2/v1/refresh_token';
  static const String oauthAuthorizeUrl =
      'https://passport.bilibili.com/register/pc_oauth2.html';

  // ── Archive / account / data / article / comment (arcopen) ──────────────
  static const String arcopenBaseUrl = 'https://member.bilibili.com';
  static const String arcopenPrefix = '/arcopen/fn';

  // ── Live Open Platform ─────────────────────────────────────────────────
  static const String liveOpenBaseUrl = 'https://live-open.biliapi.com';
  static const String liveOpenWssHost = 'live-open.biliapi.com';

  /// Complete documented allowlist. Paths are exact (no prefix matching).
  static const List<OpenApiEndpoint> allowedEndpoints = [
    OpenApiEndpoint(
      oauthTokenUrl,
      description: 'OAuth2 授权码换取 access_token',
    ),
    OpenApiEndpoint(
      oauthRefreshTokenUrl,
      description: 'OAuth2 刷新 access_token',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/user/account/info',
      description: '开放平台账号信息',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/user/account/scopes',
      description: '开放平台账号授权范围',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/view',
      description: '稿件详情',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/viewlist',
      description: '稿件列表',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/type/list',
      description: '稿件分区列表',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/init',
      description: '创建稿件',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/upload',
      description: '上传稿件视频',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/complete',
      description: '完成稿件上传',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/add-it',
      description: '追加稿件内容',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/edit',
      description: '编辑稿件',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/delete',
      description: '删除稿件',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/archive/cover/upload',
      description: '上传稿件封面',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/data/user/stat',
      description: '账号数据统计',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/data/arc/stat',
      description: '稿件数据统计',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/data/arc/inc-stats',
      description: '稿件增量数据统计',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/data/art/stat',
      description: '专栏数据统计',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/v2/comment/list',
      description: '开放平台评论列表',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/v2/comment/reply',
      description: '开放平台回复评论',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/v2/comment/delete',
      description: '开放平台删除评论',
    ),
    OpenApiEndpoint(
      '$arcopenBaseUrl$arcopenPrefix/v2/comment/top',
      description: '开放平台置顶评论',
    ),
    OpenApiEndpoint(
      '$liveOpenBaseUrl/v2/app/start',
      description: '直播开放平台开始场次',
    ),
    OpenApiEndpoint(
      '$liveOpenBaseUrl/v2/app/end',
      description: '直播开放平台结束场次',
    ),
    OpenApiEndpoint(
      '$liveOpenBaseUrl/v2/app/heartbeat',
      description: '直播开放平台心跳',
    ),
    OpenApiEndpoint(
      '$liveOpenBaseUrl/v2/app/batchHeartbeat',
      description: '直播开放平台批量心跳',
    ),
  ];

  static final Set<String> _allowedAuthorityPaths = {
    for (final endpoint in allowedEndpoints) _authorityPath(endpoint.url),
  };

  /// Custom API hosts configured in settings, if any.
  ///
  /// Reading `Pref` before Hive is initialized would throw; the policy is also
  /// used by pure unit tests, so an unavailable box simply means "no custom
  /// hosts" rather than an exception at request time.
  static List<String> configuredCustomHosts() {
    try {
      return <String>[
        // The HK proxy host is a transport-level override independent from the
        // `enableCustomApiHost` toggle, so it is always part of the policy
        // whenever configured.
        Pref.apiHKUrl,
        if (Pref.enableCustomApiHost) ...[
          Pref.customBaseUrl,
          Pref.customApiBaseUrl,
          Pref.customTUrl,
          Pref.customAppBaseUrl,
          Pref.customLiveBaseUrl,
          Pref.customPassBaseUrl,
          Pref.customMessageBaseUrl,
          Pref.customDynamicShareBaseUrl,
          Pref.customSpaceBaseUrl,
          Pref.customAccountBaseUrl,
          Pref.customMallBaseUrl,
          Pref.customSearchBaseUrl,
        ],
      ].where((value) => value.isNotEmpty).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  static String _authorityPath(String url) {
    final uri = Uri.parse(url);
    return '${uri.scheme}://${uri.host}${uri.path}';
  }

  /// Whether [host] belongs to Bilibili (official root domain, sub-domain or a
  /// user-configured custom API host).
  static bool isBilibiliHost(
    String host, {
    Iterable<String>? customHosts,
  }) {
    final normalized = _normalizeHost(host);
    if (normalized == null) return false;
    for (final root in bilibiliRootDomains) {
      if (normalized == root || normalized.endsWith('.$root')) return true;
    }
    // Bilibili's Akamai UPOS mirror (`upos-*.akamaized.net`) is a Bilibili CDN
    // destination, but `akamaized.net` itself is a shared Akamai root: only the
    // `upos-` prefix is Bilibili-owned, every other Akamai host stays unrelated.
    if (normalized.startsWith('upos-') &&
        normalized.endsWith('.akamaized.net')) {
      return true;
    }
    for (final custom in customHosts ?? const <String>[]) {
      if (_customHost(custom) == normalized) return true;
    }
    return false;
  }

  /// Lowercase host with every trailing dot stripped so `api.bilibili.com.`
  /// cannot slip past the exact/suffix checks (FQDNs may legally end in a dot
  /// and resolve to the same host). Returns `null` when nothing is left.
  static String? _normalizeHost(String host) {
    final normalized = host.toLowerCase().replaceFirst(RegExp(r'\.+$'), '');
    return normalized.isEmpty ? null : normalized;
  }

  /// Extracts the lowercase host from either a full URL (`https://host/path`)
  /// or a bare `host[:port]` string (`mirror.example.com`) used for custom API
  /// host settings.
  static String? _customHost(String custom) {
    final trimmed = custom.trim();
    if (trimmed.isEmpty) return null;
    // A bare `host[:port]` has no authority, so `Uri.parse('host').host` is
    // empty (and `host:port` parses as a scheme); forcing an HTTPS scheme makes
    // both forms resolve to a host component.
    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.host.isNotEmpty) {
      return _normalizeHost(parsed.host);
    }
    final withScheme = Uri.tryParse('https://$trimmed');
    final host = withScheme?.host;
    return host == null || host.isEmpty ? null : _normalizeHost(host);
  }

  /// Hardens a user-owned third-party `Dio` (AI endpoints) against Bilibili.
  ///
  /// A user-configured AI endpoint is allowed to be anything **except** a
  /// Bilibili destination, and it must never 3xx-bounce onto one:
  /// * `followRedirects` is pinned to `false` for the client and every request;
  /// * a request whose host [isBilibiliHost] (custom hosts included) is
  ///   rejected with [DioException.requestCancelled] carrying an
  ///   [OpenApiBlockedException].
  ///
  /// Local/private endpoints (for example a local Ollama over plain HTTP stay
  /// usable: no scheme or private-host rule is applied here.
  static void hardenThirdPartyDio(Dio dio) {
    dio.options.followRedirects = false;
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          options.followRedirects = false;
          if (isBilibiliHost(
            options.uri.host,
            customHosts: configuredCustomHosts(),
          )) {
            return handler.reject(
              DioException.requestCancelled(
                requestOptions: options,
                reason: OpenApiBlockedException(
                  options.uri,
                  reason: '第三方 AI 端点不得指向 Bilibili 域名',
                ),
              ),
            );
          }
          return handler.next(options);
        },
      ),
    );
  }

  static bool isAllowedEndpoint(Uri uri) {
    final host = _normalizeHost(uri.host);
    if (host == null) return false;
    final key = '${uri.scheme}://$host${uri.path}';
    return uri.scheme == 'https' &&
        (!uri.hasPort || uri.port == 443) &&
        uri.userInfo.isEmpty &&
        _allowedAuthorityPaths.contains(key);
  }

  /// Returns `null` when the request may leave the process, otherwise the
  /// blocking exception that the Dio interceptor must reject with.
  ///
  /// Rules:
  /// * HTTPS only (the Open Platform documents HTTPS exclusively).
  /// * Local / private / link-local destinations are always rejected.
  /// * Bilibili-family destinations must exactly match an allowlisted endpoint.
  /// * Non-Bilibili public HTTPS destinations (GitHub update checks, SponsorBlock,
  ///   user-configured AI providers using their own Dio) pass through unchanged.
  static OpenApiBlockedException? validateRequest(
    Uri uri, {
    Iterable<String>? customHosts,
  }) {
    final hosts = customHosts ?? configuredCustomHosts();
    if (!uri.hasScheme || uri.host.isEmpty) {
      return OpenApiBlockedException(uri, reason: '缺少有效主机');
    }
    if (uri.scheme != 'https') {
      return OpenApiBlockedException(uri, reason: '仅允许 HTTPS 请求');
    }
    if (_isPrivateHost(uri.host)) {
      return OpenApiBlockedException(uri, reason: '禁止访问本地或私有网络地址');
    }
    if (uri.userInfo.isNotEmpty) {
      return OpenApiBlockedException(uri, reason: '禁止在 URL 中携带用户信息');
    }
    if (isBilibiliHost(uri.host, customHosts: hosts)) {
      if (uri.hasPort && uri.port != 443) {
        return OpenApiBlockedException(uri, reason: '仅允许标准 HTTPS 端口');
      }
      if (!isAllowedEndpoint(uri)) {
        return OpenApiBlockedException(uri);
      }
    }
    return null;
  }

  /// Convenience boolean used by tests/docs.
  static bool isAllowed(
    Uri uri, {
    Iterable<String>? customHosts,
  }) => validateRequest(uri, customHosts: customHosts) == null;

  /// Live Open Platform session sockets are the only WSS endpoints that may be
  /// opened on this branch. The room chat socket from playback is undocumented.
  static bool isAllowedLiveOpenWebSocket(Uri uri) {
    final host = _normalizeHost(uri.host);
    return uri.scheme == 'wss' &&
        host == liveOpenWssHost &&
        (!uri.hasPort || uri.port == 443) &&
        uri.userInfo.isEmpty;
  }

  /// The official OAuth2 authorization page. It is opened in the WebView, not
  /// through the API transport, so it is validated here for completeness.
  static Uri buildOAuthAuthorizeUrl({
    required String clientId,
    String responseType = 'code',
    String? state,
    String? redirectUri,
  }) {
    if (clientId.trim().isEmpty) {
      throw ArgumentError.value(clientId, 'clientId', 'client_id 不能为空');
    }
    final uri = Uri.parse(oauthAuthorizeUrl).replace(
      queryParameters: {
        'client_id': clientId,
        'response_type': responseType,
        if (state != null && state.isNotEmpty) 'state': state,
        if (redirectUri != null && redirectUri.isNotEmpty)
          'redirect_uri': redirectUri,
      },
    );
    return uri;
  }

  static bool _isPrivateHost(String host) {
    final normalized = _normalizeHost(host);
    if (normalized == null) return true;
    if (normalized == 'localhost' ||
        normalized.endsWith('.localhost') ||
        normalized.endsWith('.local')) {
      return true;
    }
    // `InternetAddress.tryParse` understands every canonical/expanded IPv6
    // notation (including IPv4-mapped forms), so byte inspection is reliable
    // for `[0:0:0:0:0:0:0:1]` and `[0:0:0:0:0:ffff:127.0.0.1]` too. Public
    // domain names such as `fcm.googleapis.com` do not parse and fall through
    // to the textual IPv4 check below.
    var address = normalized;
    if (address.startsWith('[') && address.endsWith(']')) {
      address = address.substring(1, address.length - 1);
    }
    // IPv6 zone identifier (`fe80::1%eth0`, URL-encoded as `%25eth0`) is not
    // part of the address: strip it so a scoped link-local literal is still
    // recognised as private instead of falling through as a hostname.
    final zoneIndex = address.indexOf('%');
    if (zoneIndex != -1) {
      address = address.substring(0, zoneIndex);
    }
    final parsed = InternetAddress.tryParse(address);
    if (parsed != null) {
      final raw = parsed.rawAddress;
      if (raw.length == 4) return _isPrivateIpv4Bytes(raw);
      if (raw.length == 16) return _isPrivateIpv6Bytes(raw);
    }
    return _isPrivateIpv4(address);
  }

  static bool _isPrivateIpv4Bytes(List<int> raw) {
    final b0 = raw[0];
    final b1 = raw[1];
    if (b0 == 0 || b0 == 10 || b0 == 127) return true;
    if (b0 == 192 && b1 == 168) return true;
    if (b0 == 169 && b1 == 254) return true;
    if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
    // RFC 6598 carrier-grade NAT (100.64.0.0/10).
    if (b0 == 100 && b1 >= 64 && b1 <= 127) return true;
    return false;
  }

  static bool _isPrivateIpv6Bytes(List<int> raw) {
    var allZero = true;
    for (final byte in raw) {
      if (byte != 0) {
        allZero = false;
        break;
      }
    }
    // Unspecified (`::`) and loopback (`::1`).
    if (allZero || (raw.sublist(0, 15).every((b) => b == 0) && raw[15] == 1)) {
      return true;
    }
    // Unique-local `fc00::/7`.
    if (raw[0] & 0xfe == 0xfc) return true;
    // Link-local `fe80::/10`.
    if (raw[0] == 0xfe && raw[1] & 0xc0 == 0x80) return true;
    // IPv4-mapped `::ffff:a.b.c.d`: validate the embedded IPv4 address.
    if (raw.sublist(0, 10).every((b) => b == 0) &&
        raw[10] == 0xff &&
        raw[11] == 0xff) {
      return _isPrivateIpv4Bytes(raw.sublist(12));
    }
    return false;
  }

  /// Whether [address] is a private/loopback/link-local/unspecified IPv4
  /// literal. Non-IPv4 input returns `false`.
  static bool _isPrivateIpv4(String address) {
    final parts = address.split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final part in parts) {
      final value = int.tryParse(part);
      if (value == null || value < 0 || value > 255) return false;
      octets.add(value);
    }
    return _isPrivateIpv4Bytes(octets);
  }
}
