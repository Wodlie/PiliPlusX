import 'dart:convert';
import 'dart:math';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/utils/accounts/account_manager/account_mgr.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

/// Typed result for one documented Open Platform call.
final class OpenApiResponse {
  const OpenApiResponse({required this.code, required this.message, this.data});

  final int code;
  final String message;
  final Object? data;

  bool get isSuccess => code == 0;
}

/// Credentials for the Live Open Platform HMAC-SHA256 request signature.
final class LiveOpenCredentials {
  const LiveOpenCredentials({
    required this.accessKeyId,
    required this.appSecret,
  }) : assert(accessKeyId != '', 'accessKeyId 不能为空'),
       assert(appSecret != '', 'appSecret 不能为空');

  final String accessKeyId;
  final String appSecret;
}

/// The signed headers required by the Live Open Platform
/// (`https://open.bilibili.com/doc`, `live-open.biliapi.com`).
final class LiveOpenSignedHeaders {
  const LiveOpenSignedHeaders(this.values);

  static const String accessKeyIdHeader = 'x-bili-accesskeyid';
  static const String contentMd5Header = 'x-bili-content-md5';
  static const String signatureMethodHeader = 'x-bili-signature-method';
  static const String nonceHeader = 'x-bili-signature-nonce';
  static const String signatureVersionHeader = 'x-bili-signature-version';
  static const String timestampHeader = 'x-bili-timestamp';
  static const String authorizationHeader = 'Authorization';

  final Map<String, String> values;

  String get authorization => values[authorizationHeader]!;
}

/// Builds deterministic HMAC-SHA256 signatures for the documented Live Open
/// Platform endpoints.
///
/// Signature algorithm (per `open.bilibili.com/doc`):
///   1. `x-bili-content-md5` = lowercase hex MD5 of the raw request body;
///   2. take the `x-bili-*` request headers, sort by header name;
///   3. join each `name:value` pair with `\n` (a trailing `\n` is allowed);
///   4. `Authorization` = HMAC-SHA256(signing string, appSecret), hex lowercase.
abstract final class LiveOpenSigner {
  static const String signatureMethod = 'HMAC-SHA256';
  static const String signatureVersion = '1.0';

  /// Lowercase hex MD5 of [body], as required by `x-bili-content-md5`.
  static String contentMd5(String body) =>
      md5.convert(utf8.encode(body)).toString();

  /// Deterministic (non-random) signature entry point: callers that need
  /// replay protection pass a fresh [nonce], tests pass a fixed one.
  static LiveOpenSignedHeaders sign({
    required LiveOpenCredentials credentials,
    required String body,
    required String timestamp,
    required String nonce,
  }) {
    final headers = <String, String>{
      LiveOpenSignedHeaders.accessKeyIdHeader: credentials.accessKeyId,
      LiveOpenSignedHeaders.contentMd5Header: contentMd5(body),
      LiveOpenSignedHeaders.signatureMethodHeader: signatureMethod,
      LiveOpenSignedHeaders.nonceHeader: nonce,
      LiveOpenSignedHeaders.signatureVersionHeader: signatureVersion,
      LiveOpenSignedHeaders.timestampHeader: timestamp,
    };

    final signingString = (headers.keys.toList()..sort())
        .map((key) => '$key:${headers[key]}')
        .join('\n');
    final signature = Hmac(
      sha256,
      utf8.encode(credentials.appSecret),
    ).convert(utf8.encode(signingString)).toString();

    return LiveOpenSignedHeaders({
      ...headers,
      LiveOpenSignedHeaders.authorizationHeader: signature,
    });
  }

  /// Signs a JSON body and returns a fresh nonce + current second timestamp.
  static LiveOpenSignedHeaders signJson({
    required LiveOpenCredentials credentials,
    required Object json,
    DateTime? now,
    String? nonce,
  }) {
    final body = jsonEncode(json);
    final seconds = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    return sign(
      credentials: credentials,
      body: body,
      timestamp: '$seconds',
      nonce: nonce ?? generateNonce(),
    );
  }

  /// Random 16-character nonce (digits + lowercase letters).
  static String generateNonce() {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final random = Random.secure();
    return String.fromCharCodes(
      Iterable.generate(
        16,
        (_) => chars.codeUnitAt(random.nextInt(chars.length)),
      ),
    );
  }
}

/// Typed client for endpoints that are explicitly documented on
/// `https://open.bilibili.com/doc`.
///
/// All Bilibili traffic goes through the app's single Dio instance so the
/// [OpenApiEnforcementInterceptor] guarantees only allowlisted endpoints reach
/// the network. A [Dio] can be injected for tests.
final class OpenBilibiliClient {
  OpenBilibiliClient({Dio? dio, this.liveCredentials}) : _dioOverride = dio;

  final Dio? _dioOverride;
  final LiveOpenCredentials? liveCredentials;

  /// Lazily resolves the app singleton; tests always inject their own [Dio].
  Dio get _dio => _dioOverride ?? Request.dio;

  // ── OAuth2 ──────────────────────────────────────────────────────────────

  Uri buildAuthorizeUrl({
    required String clientId,
    String? state,
    String? redirectUri,
  }) => OpenApiPolicy.buildOAuthAuthorizeUrl(
    clientId: clientId,
    state: state,
    redirectUri: redirectUri,
  );

  /// Exchange the OAuth2 authorization code for an access token.
  Future<OAuth2Token> exchangeCode({
    required String clientId,
    required String clientSecret,
    required String code,
    String? redirectUri,
  }) async {
    final response = await _dio.post<dynamic>(
      OpenApiPolicy.oauthTokenUrl,
      data: {
        'client_id': clientId,
        'client_secret': clientSecret,
        'grant_type': 'authorization_code',
        'code': code,
        if (redirectUri != null && redirectUri.isNotEmpty)
          'redirect_uri': redirectUri,
      },
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
        extra: const {AccountManager.skipAccountExtra: true},
      ),
    );
    return OAuth2Token.fromResponse(response.data);
  }

  /// Refresh an expired access token with its refresh token.
  Future<OAuth2Token> refreshToken({
    required String clientId,
    required String clientSecret,
    required String refreshToken,
  }) async {
    final response = await _dio.post<dynamic>(
      OpenApiPolicy.oauthRefreshTokenUrl,
      data: {
        'client_id': clientId,
        'client_secret': clientSecret,
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
      },
      options: Options(
        contentType: Headers.formUrlEncodedContentType,
        extra: const {AccountManager.skipAccountExtra: true},
      ),
    );
    return OAuth2Token.fromResponse(response.data);
  }

  // ── Archive / account / data (arcopen) ──────────────────────────────────

  Future<OpenAccountInfo> accountInfo({
    required String accessToken,
  }) async => OpenAccountInfo.fromData(
    await _arcopen('/user/account/info', accessToken: accessToken),
  );

  Future<OpenAccountScopes> accountScopes({
    required String accessToken,
  }) async => OpenAccountScopes.fromData(
    await _arcopen('/user/account/scopes', accessToken: accessToken),
  );

  Future<OpenArchiveView> archiveView({
    required String accessToken,
    required int aid,
  }) async => OpenArchiveView.fromData(
    await _arcopen(
      '/archive/view',
      accessToken: accessToken,
      query: {'aid': aid},
    ),
  );

  Future<List<OpenArchiveSummary>> archiveViewList({
    required String accessToken,
    int page = 1,
    int pageSize = 20,
  }) async {
    final data = await _arcopen(
      '/archive/viewlist',
      accessToken: accessToken,
      query: {'pn': page, 'ps': pageSize},
    );
    final list = data is Map ? data['list'] : data;
    if (list is! List) return const [];
    return list
        .whereType<Map>()
        .map(
          (raw) => OpenArchiveSummary.fromJson(Map<String, dynamic>.from(raw)),
        )
        .toList(growable: false);
  }

  Future<OpenUserStat> userStat({required String accessToken}) async =>
      OpenUserStat.fromData(
        await _arcopen('/data/user/stat', accessToken: accessToken),
      );

  Future<OpenArchiveStat> archiveStat({
    required String accessToken,
    required int aid,
  }) async => OpenArchiveStat.fromData(
    await _arcopen(
      '/data/arc/stat',
      accessToken: accessToken,
      query: {'aid': aid},
    ),
  );

  Future<OpenArchiveStat> archiveIncStats({
    required String accessToken,
    required int aid,
  }) async => OpenArchiveStat.fromData(
    await _arcopen(
      '/data/arc/inc-stats',
      accessToken: accessToken,
      query: {'aid': aid},
    ),
  );

  Future<Object?> _arcopen(
    String path, {
    required String accessToken,
    Map<String, dynamic>? query,
  }) async {
    final response = await _dio.get<dynamic>(
      '${OpenApiPolicy.arcopenBaseUrl}${OpenApiPolicy.arcopenPrefix}$path',
      queryParameters: query,
      options: Options(
        headers: {'Authorization': 'Bearer $accessToken'},
        extra: const {AccountManager.skipAccountExtra: true},
      ),
    );
    final parsed = OpenApiResponse(
      code: _intOf(response.data is Map ? response.data['code'] : null),
      message: '${response.data is Map ? response.data['message'] ?? '' : ''}',
      data: response.data is Map ? response.data['data'] : null,
    );
    if (!parsed.isSuccess) {
      throw OpenApiException(parsed.code, parsed.message);
    }
    return parsed.data;
  }

  // ── Live Open Platform ──────────────────────────────────────────────────

  Future<Map<String, dynamic>> liveAppStart({
    required Map<String, dynamic> payload,
    LiveOpenCredentials? credentials,
    DateTime? now,
    String? nonce,
  }) => _liveSigned(
    '/v2/app/start',
    payload: payload,
    credentials: credentials,
    now: now,
    nonce: nonce,
  );

  Future<Map<String, dynamic>> liveAppEnd({
    required Map<String, dynamic> payload,
    LiveOpenCredentials? credentials,
    DateTime? now,
    String? nonce,
  }) => _liveSigned(
    '/v2/app/end',
    payload: payload,
    credentials: credentials,
    now: now,
    nonce: nonce,
  );

  Future<Map<String, dynamic>> liveHeartbeat({
    required Map<String, dynamic> payload,
    LiveOpenCredentials? credentials,
    DateTime? now,
    String? nonce,
  }) => _liveSigned(
    '/v2/app/heartbeat',
    payload: payload,
    credentials: credentials,
    now: now,
    nonce: nonce,
  );

  Future<Map<String, dynamic>> liveBatchHeartbeat({
    required Map<String, dynamic> payload,
    LiveOpenCredentials? credentials,
    DateTime? now,
    String? nonce,
  }) => _liveSigned(
    '/v2/app/batchHeartbeat',
    payload: payload,
    credentials: credentials,
    now: now,
    nonce: nonce,
  );

  Future<Map<String, dynamic>> _liveSigned(
    String path, {
    required Map<String, dynamic> payload,
    LiveOpenCredentials? credentials,
    DateTime? now,
    String? nonce,
  }) async {
    final effective = credentials ?? liveCredentials;
    if (effective == null) {
      throw StateError('未配置 Live Open Platform accessKeyId/appSecret');
    }
    // Serialize once and sign (and send) that exact byte sequence: a second
    // `jsonEncode` could order/escape differently and invalidate the content
    // MD5 / signature check on the server.
    final body = jsonEncode(payload);
    final signedHeaders = LiveOpenSigner.sign(
      credentials: effective,
      body: body,
      timestamp: '${(now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000}',
      nonce: nonce ?? LiveOpenSigner.generateNonce(),
    );
    final response = await _dio.post<dynamic>(
      '${OpenApiPolicy.liveOpenBaseUrl}$path',
      data: body,
      options: Options(
        contentType: Headers.jsonContentType,
        headers: {...signedHeaders.values, 'Accept': Headers.jsonContentType},
        extra: const {AccountManager.skipAccountExtra: true},
      ),
    );
    final data = response.data;
    if (data is Map) {
      final code = _intOf(data['code']);
      if (code != 0) {
        throw OpenApiException(code, '${data['message'] ?? ''}');
      }
      return Map<String, dynamic>.from(
        data['data'] is Map ? data['data'] : data,
      );
    }
    throw const OpenApiException(-1, '响应格式异常');
  }

  static int _intOf(Object? value) =>
      value is int ? value : int.tryParse('$value') ?? -1;
}

/// Business error returned by an Open Platform endpoint.
final class OpenApiException implements Exception {
  const OpenApiException(this.code, this.message);

  final int code;
  final String message;

  @override
  String toString() => 'OpenApiException($code): $message';
}

/// Documented OAuth2 token payload.
final class OAuth2Token {
  const OAuth2Token({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresIn,
    this.scope,
    this.tokenType = 'Bearer',
    this.mid,
  });

  factory OAuth2Token.fromResponse(Object? body) {
    final map = body is Map
        ? Map<String, dynamic>.from(body)
        : const <String, dynamic>{};
    final data = map['data'] is Map
        ? Map<String, dynamic>.from(map['data'])
        : map;
    final accessToken = '${data['access_token'] ?? ''}';
    if (accessToken.isEmpty) {
      throw OpenApiException(
        map['code'] is int ? map['code'] : -1,
        '${map['message'] ?? 'OAuth2 响应缺少 access_token'}',
      );
    }
    return OAuth2Token(
      accessToken: accessToken,
      refreshToken: '${data['refresh_token'] ?? ''}',
      expiresIn: data['expires_in'] is int
          ? data['expires_in']
          : int.tryParse('${data['expires_in']}') ?? 0,
      scope: data['scope'] as String?,
      tokenType: '${data['token_type'] ?? 'Bearer'}',
      mid: data['mid'] is int
          ? data['mid']
          : int.tryParse('${data['mid'] ?? ''}'),
    );
  }

  final String accessToken;
  final String refreshToken;
  final int expiresIn;
  final String? scope;
  final String tokenType;
  final int? mid;
}

/// `arcopen/fn/user/account/info` payload.
final class OpenAccountInfo {
  const OpenAccountInfo({
    required this.mid,
    required this.name,
    this.raw = const {},
  });

  factory OpenAccountInfo.fromData(Object? data) {
    final map = data is Map
        ? Map<String, dynamic>.from(data)
        : const <String, dynamic>{};
    return OpenAccountInfo(
      mid: OpenBilibiliClient._intOf(map['mid']),
      name: '${map['name'] ?? ''}',
      raw: map,
    );
  }

  final int mid;
  final String name;
  final Map<String, dynamic> raw;
}

/// `arcopen/fn/user/account/scopes` payload.
final class OpenAccountScopes {
  const OpenAccountScopes(this.scopes);

  factory OpenAccountScopes.fromData(Object? data) {
    final list = data is List
        ? data
        : data is Map && data['scopes'] is List
        ? data['scopes'] as List
        : const [];
    return OpenAccountScopes(
      list
          .whereType<Map>()
          .map((raw) => '${raw['scope'] ?? raw['name'] ?? ''}')
          .where((scope) => scope.isNotEmpty)
          .toList(growable: false),
    );
  }

  final List<String> scopes;
}

/// `arcopen/fn/archive/view` payload.
final class OpenArchiveView {
  const OpenArchiveView({
    required this.aid,
    required this.bvid,
    required this.title,
  });

  factory OpenArchiveView.fromData(Object? data) {
    final map = data is Map
        ? Map<String, dynamic>.from(data)
        : const <String, dynamic>{};
    return OpenArchiveView(
      aid: OpenBilibiliClient._intOf(map['aid']),
      bvid: '${map['bvid'] ?? ''}',
      title: '${map['title'] ?? ''}',
    );
  }

  final int aid;
  final String bvid;
  final String title;
}

/// One item of `arcopen/fn/archive/viewlist`.
final class OpenArchiveSummary {
  const OpenArchiveSummary({
    required this.aid,
    required this.bvid,
    required this.title,
  });

  factory OpenArchiveSummary.fromJson(Map<String, dynamic> json) =>
      OpenArchiveSummary(
        aid: OpenBilibiliClient._intOf(json['aid']),
        bvid: '${json['bvid'] ?? ''}',
        title: '${json['title'] ?? ''}',
      );

  final int aid;
  final String bvid;
  final String title;
}

/// `arcopen/fn/data/user/stat` payload.
final class OpenUserStat {
  const OpenUserStat({
    required this.view,
    required this.fans,
    required this.likes,
  });

  factory OpenUserStat.fromData(Object? data) {
    final map = data is Map
        ? Map<String, dynamic>.from(data)
        : const <String, dynamic>{};
    return OpenUserStat(
      view: OpenBilibiliClient._intOf(map['view'] ?? map['play']),
      fans: OpenBilibiliClient._intOf(map['fans']),
      likes: OpenBilibiliClient._intOf(map['likes']),
    );
  }

  final int view;
  final int fans;
  final int likes;
}

/// `arcopen/fn/data/arc/stat` and `inc-stats` payload.
final class OpenArchiveStat {
  const OpenArchiveStat({
    required this.view,
    required this.like,
    required this.coin,
  });

  factory OpenArchiveStat.fromData(Object? data) {
    final map = data is Map
        ? Map<String, dynamic>.from(data)
        : const <String, dynamic>{};
    return OpenArchiveStat(
      view: OpenBilibiliClient._intOf(map['view'] ?? map['play']),
      like: OpenBilibiliClient._intOf(map['like'] ?? map['likes']),
      coin: OpenBilibiliClient._intOf(map['coin'] ?? map['coins']),
    );
  }

  final int view;
  final int like;
  final int coin;
}
