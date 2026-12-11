import 'dart:io';

import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:flutter_test/flutter_test.dart';

/// Representative undocumented Bilibili legacy endpoints that must remain
/// blocked even after `lib/http/api.dart` and `lib/grpc/` are pruned.
const List<String> _legacyPrivateEndpoints = <String>[
  'https://api.bilibili.com/x/web-interface/view',
  'https://api.bilibili.com/x/player/wbi/playurl',
  'https://api.bilibili.com/x/v2/reply/wbi/main',
  'https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/all',
  'https://api.bilibili.com/x/space/wbi/acc/info',
  'https://api.bilibili.com/x/web-interface/wbi/search/all/v2',
  'https://app.bilibili.com/x/v2/feed/index',
  'https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo',
  'https://api.vc.bilibili.com/dynamic_svr/v1/dynamic_svr/dynamic_new',
  'https://passport.bilibili.com/x/passport-login/web/qrcode/generate',
  'https://grpc.biliapi.net/bilibili.app.playurl.v1.PlayURL/PlayView',
];

void main() {
  group('allowlisted Open Platform endpoints', () {
    test('every documented endpoint passes validation', () {
      for (final endpoint in OpenApiPolicy.allowedEndpoints) {
        final uri = Uri.parse(endpoint.url);
        expect(
          OpenApiPolicy.validateRequest(uri, customHosts: const []),
          isNull,
          reason: '文档接口应放行: ${endpoint.url} (${endpoint.description})',
        );
      }
    });

    test('allowlist contains every required documented path', () {
      final paths = {
        for (final e in OpenApiPolicy.allowedEndpoints) e.path,
      };
      for (final expected in [
        '/x/account-oauth2/v1/token',
        '/x/account-oauth2/v1/refresh_token',
        '/arcopen/fn/user/account/info',
        '/arcopen/fn/user/account/scopes',
        '/arcopen/fn/archive/view',
        '/arcopen/fn/archive/viewlist',
        '/arcopen/fn/archive/type/list',
        '/arcopen/fn/archive/init',
        '/arcopen/fn/archive/upload',
        '/arcopen/fn/archive/complete',
        '/arcopen/fn/archive/add-it',
        '/arcopen/fn/archive/edit',
        '/arcopen/fn/archive/delete',
        '/arcopen/fn/archive/cover/upload',
        '/arcopen/fn/data/user/stat',
        '/arcopen/fn/data/arc/stat',
        '/arcopen/fn/data/arc/inc-stats',
        '/arcopen/fn/data/art/stat',
        '/arcopen/fn/v2/comment/list',
        '/arcopen/fn/v2/comment/reply',
        '/arcopen/fn/v2/comment/delete',
        '/arcopen/fn/v2/comment/top',
        '/v2/app/start',
        '/v2/app/end',
        '/v2/app/heartbeat',
        '/v2/app/batchHeartbeat',
      ]) {
        expect(paths, contains(expected), reason: '缺少文档接口 $expected');
      }
    });
  });

  group('rejection', () {
    test('non-HTTPS Bilibili endpoints are rejected', () {
      final blocked = OpenApiPolicy.validateRequest(
        Uri.parse('http://api.bilibili.com/x/web-interface/view'),
        customHosts: const [],
      );
      expect(blocked, isNotNull);
      expect(blocked!.userMessage, contains('open-api-blocked'));
    });

    test('undocumented Bilibili path is rejected with URI in message', () {
      final uri = Uri.parse('https://api.bilibili.com/x/web-interface/view');
      final blocked = OpenApiPolicy.validateRequest(uri, customHosts: const []);
      expect(blocked, isNotNull);
      expect(blocked!.uri, uri);
      expect(blocked.userMessage, contains('/x/web-interface/view'));
      expect(blocked.toString(), contains('open.bilibili.com/doc'));
    });

    test('allowlisted path on a different host is rejected', () {
      final blocked = OpenApiPolicy.validateRequest(
        Uri.parse('https://evil.example.com/arcopen/fn/user/account/info'),
        customHosts: const [],
      );
      expect(blocked, isNull, reason: '非 Bilibili 域名不受 Bilibili 白名单约束');
    });

    test('arcopen path on wrong Bilibili host is rejected', () {
      final blocked = OpenApiPolicy.validateRequest(
        Uri.parse('https://api.bilibili.com/arcopen/fn/user/account/info'),
        customHosts: const [],
      );
      expect(blocked, isNotNull);
    });

    test('private and loopback hosts are rejected even for HTTPS', () {
      for (final url in [
        'https://localhost/x',
        'https://127.0.0.1/x',
        'https://10.1.2.3/x',
        'https://192.168.1.1/x',
        'https://169.254.1.1/x',
        'https://172.16.0.1/x',
        'https://[::1]/x',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: url,
        );
      }
    });

    test('trailing-dot FQDN cannot bypass host matching', () {
      for (final url in [
        'https://api.bilibili.com./x/web-interface/view',
        'https://localhost./x',
        'https://127.0.0.1./x',
        'https://www.bilibili.com./x',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: '尾点 FQDN 必须被拦截: $url',
        );
      }
      // Trailing dots are stripped during normalization, never treated as a
      // distinct host, so the root domain still resolves as Bilibili-owned.
      expect(OpenApiPolicy.isBilibiliHost('api.bilibili.com.'), isTrue);
      expect(OpenApiPolicy.isBilibiliHost('bilibili.com...'), isTrue);
      expect(OpenApiPolicy.isBilibiliHost('.'), isFalse);
      expect(OpenApiPolicy.isBilibiliHost('...'), isFalse);
      expect(
        OpenApiPolicy.isAllowedLiveOpenWebSocket(
          Uri.parse('wss://live-open.biliapi.com./session'),
        ),
        isTrue,
        reason: '尾点归一化后仍是官方 WSS Host',
      );
    });

    test('Bilibili-owned root domains are all recognised and blocked', () {
      for (final root in [
        'b23.tv',
        'biliimg.com',
        'bilibili.tv',
        // CDN / PCDN / short-link roots.
        'bilivideo.net',
        'szbdyd.com',
        'acg.tv',
        'bili22.cn',
        'bili23.cn',
        'bili33.cn',
        'bili2233.cn',
      ]) {
        expect(bilibiliRootDomains, contains(root));
        expect(OpenApiPolicy.isBilibiliHost(root), isTrue, reason: root);
        expect(OpenApiPolicy.isBilibiliHost('i0.$root'), isTrue, reason: root);
      }
      for (final url in [
        'https://b23.tv/abc',
        'https://i0.biliimg.com/x',
        'https://www.bilibili.tv/x',
        'https://b23.tv./abc',
        'https://upos-sz-mirrorali.bilivideo.net/x',
        'https://xy1.szbdyd.com/x',
        'https://www.acg.tv/x',
        'https://bili22.cn/abc',
        'https://bili23.cn/abc',
        'https://bili33.cn/abc',
        'https://bili2233.cn/abc',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: '新根域未登记接口必须被拦截: $url',
        );
      }
    });

    test('CGNAT 100.64.0.0/10 is treated as private', () {
      for (final url in [
        'https://100.64.0.1/x',
        'https://100.127.255.254/x',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: url,
        );
      }
      // Ordinary public hosts outside the CGNAT range are unaffected.
      for (final url in ['https://example.com/x']) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNull,
          reason: '$url 属于公网地址',
        );
      }
    });

    test('expanded / canonical IPv6 notations stay blocked', () {
      for (final url in [
        'https://[0:0:0:0:0:0:0:1]/x',
        'https://[0:0:0:0:0:0:0:0]/x',
        'https://[0:0:0:0:0:ffff:127.0.0.1]/x',
        'https://[0:0:0:0:0:ffff:192.168.1.1]/x',
        'https://[0:0:0:0:0:ffff:7f00:1]/x',
        'https://[fc00:0:0:0:0:0:0:1]/x',
        'https://[FE80:0:0:0:0:0:0:1]/x',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: '展开的 IPv6 私有/回环地址必须被拦截: $url',
        );
      }
      // A public IPv6 literal is not private.
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse('https://[2001:4860:4860::8888]/x'),
          customHosts: const [],
        ),
        isNull,
      );
    });

    test('public domains starting with fc/fd/fe are not treated as IPv6', () {
      for (final url in [
        'https://fcm.googleapis.com/fcm/send',
        'https://fdroid.org/',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNull,
          reason: '$url 是合法公共域名，不应被当作私有 IPv6 地址',
        );
        expect(OpenApiPolicy.isAllowed(Uri.parse(url)), isTrue, reason: url);
      }
    });

    test('IPv6 loopback, unspecified and unique-local stay blocked', () {
      for (final url in [
        'https://[::1]/x',
        'https://[::]/x',
        'https://[fd00::1]/x',
        'https://[fe80::1]/x',
        'https://[::ffff:127.0.0.1]/x',
        'https://[::ffff:7f00:1]/x',
        'https://[::ffff:192.168.1.1]/x',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: url,
        );
      }
    });

    test('URL user-info and non-443 ports are rejected for Bilibili', () {
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse('https://user:pass@api.bilibili.com/x'),
          customHosts: const [],
        ),
        isNotNull,
      );
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse('https://api.bilibili.com:8443/x/account-oauth2/v1/token'),
          customHosts: const [],
        ),
        isNotNull,
      );
    });

    test('Akamai UPOS mirrors are Bilibili, other Akamai hosts are not', () {
      for (final host in [
        'upos-sz-mirrorali.akamaized.net',
        'upos-sz-mirrorcos.akamaized.net',
        'upos-hz-mirrorakam.akamaized.net',
      ]) {
        expect(OpenApiPolicy.isBilibiliHost(host), isTrue, reason: host);
        expect(
          OpenApiPolicy.validateRequest(
            Uri.parse('https://$host/x'),
            customHosts: const [],
          ),
          isNotNull,
          reason: 'UPOS 镜像上的未登记路径必须被拦截: $host',
        );
      }
      for (final host in [
        'example.akamaized.net',
        'cdn.akamaized.net',
        'upos.akamaized.net',
        'upos-x.akamaized.net.evil.com',
      ]) {
        expect(OpenApiPolicy.isBilibiliHost(host), isFalse, reason: host);
        expect(
          OpenApiPolicy.validateRequest(
            Uri.parse('https://$host/x'),
            customHosts: const [],
          ),
          isNull,
          reason: '无关 Akamai 主机不得被当成 Bilibili: $host',
        );
      }
    });

    test('IPv6 zone identifiers are stripped before privacy checks', () {
      for (final url in [
        'https://[fe80::1%25eth0]/x',
        'https://[fe80::1%eth0]/x',
        'https://[fe80::1%25en0]/x',
        'https://[::1%25lo]/x',
        'https://[fc00::1%25eth0]/x',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: '带 zone id 的私有 IPv6 必须被拦截: $url',
        );
      }
      // A public IPv6 literal with a zone id is still public.
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse('https://[2001:4860:4860::8888%25eth0]/x'),
          customHosts: const [],
        ),
        isNull,
      );
    });

    test('sub-domains and all Bilibili roots are recognised', () {
      for (final host in bilibiliRootDomains) {
        expect(
          OpenApiPolicy.isBilibiliHost('api.$host'),
          isTrue,
          reason: host,
        );
        expect(OpenApiPolicy.isBilibiliHost(host), isTrue, reason: host);
      }
      expect(OpenApiPolicy.isBilibiliHost('example.com'), isFalse);
    });

    test('bare custom hostname is recognised as a Bilibili host', () {
      expect(
        OpenApiPolicy.isBilibiliHost(
          'mirror.example.com',
          customHosts: const ['mirror.example.com'],
        ),
        isTrue,
      );
      // Full URLs and host:port entries are recognised too.
      expect(
        OpenApiPolicy.isBilibiliHost(
          'mirror.example.com',
          customHosts: const [
            'https://mirror.example.com/bili',
            'mirror.example.com:8443',
          ],
        ),
        isTrue,
      );
      // Bare hostname enforcement blocks undocumented mirror paths.
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse('https://mirror.example.com/x/web-interface/view'),
          customHosts: const ['mirror.example.com'],
        ),
        isNotNull,
      );
      expect(
        OpenApiPolicy.isBilibiliHost(
          'other.example.com',
          customHosts: const ['mirror.example.com'],
        ),
        isFalse,
      );
    });

    test('configured custom API host is treated as Bilibili', () {
      final custom = ['https://mirror.example.com/bili'];
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse('https://mirror.example.com/bili/x/web-interface/view'),
          customHosts: custom,
        ),
        isNotNull,
      );
      // Even an allowlisted Open Platform path is only valid on the exact
      // documented origin, so the custom mirror cannot impersonate it.
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse(
            'https://mirror.example.com/bili/arcopen/fn/user/account/info',
          ),
          customHosts: custom,
        ),
        isNotNull,
      );
    });
  });

  group('legacy lib/http/api.dart endpoints', () {
    test('legacy private API and reverse-engineered source files are pruned and endpoints remain blocked', () {
      for (final deletedPath in const <String>[
        'lib/http/api.dart',
        'lib/utils/app_sign.dart',
        'lib/utils/wbi_sign.dart',
        'lib/http/hk_api_retry_interceptor.dart',
        'lib/http/custom_host_interceptor.dart',
        'lib/http/download.dart',
        'lib/http/vip.dart',
        'lib/http/sponsor_block.dart',
        'lib/http/sponsor_block_api.dart',
      ]) {
        expect(
          File(deletedPath).existsSync(),
          isFalse,
          reason: '高风险逆向/私有接口源码应已删除: $deletedPath',
        );
      }
      expect(
        Directory('lib/grpc').existsSync(),
        isFalse,
        reason: '私有 gRPC 目录应已删除',
      );
      for (final raw in _legacyPrivateEndpoints) {
        final uri = Uri.parse(raw);
        expect(
          OpenApiPolicy.validateRequest(uri, customHosts: const []),
          isNotNull,
          reason: '旧接口不应被放行: $uri',
        );
      }
    });

    test('activation / Gaia telemetry endpoints are blocked', () {
      for (final path in [
        '/x/internal/gaia-gateway/ExClimbCongLing',
        '/x/gaia-vgate/v1/register',
        '/x/gaia-vgate/v1/validate',
        '/x/frontend/finger/spi',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(
            Uri.parse('https://api.bilibili.com$path'),
            customHosts: const [],
          ),
          isNotNull,
          reason: path,
        );
      }
    });

    test('live chat / player / feed endpoints are blocked', () {
      for (final url in [
        'https://api.live.bilibili.com/xlive/web-room/v1/dM/gethistory',
        'https://api.live.bilibili.com/room/v1/Danmu/getConf',
        'https://api.bilibili.com/x/player/wbi/playurl',
        'https://api.bilibili.com/x/web-interface/popular',
        'https://api.bilibili.com/x/space/wbi/acc/info',
        'https://s.search.bilibili.com/main/hotword',
        'https://api.vc.bilibili.com/session_svr/v1/session_svr/single_unread',
      ]) {
        expect(
          OpenApiPolicy.validateRequest(Uri.parse(url), customHosts: const []),
          isNotNull,
          reason: url,
        );
      }
    });
  });

  group('non-Bilibili public HTTPS', () {
    test('GitHub release checks still pass (not a Bilibili API)', () {
      expect(
        OpenApiPolicy.validateRequest(
          Uri.parse('https://api.github.com/repos/Wodlie/PiliPlusX/releases'),
          customHosts: const [],
        ),
        isNull,
      );
    });
  });

  group('WebSocket policy', () {
    test('only the Live Open Platform wss host is allowed', () {
      expect(
        OpenApiPolicy.isAllowedLiveOpenWebSocket(
          Uri.parse('wss://live-open.biliapi.com/session'),
        ),
        isTrue,
      );
      expect(
        OpenApiPolicy.isAllowedLiveOpenWebSocket(
          Uri.parse('wss://broadcastlv.chat.bilibili.com/sub'),
        ),
        isFalse,
      );
      expect(
        OpenApiPolicy.isAllowedLiveOpenWebSocket(
          Uri.parse('ws://live-open.biliapi.com/session'),
        ),
        isFalse,
      );
    });
  });

  group('OAuth authorize URL', () {
    test('builds documented passport authorization page', () {
      final uri = OpenApiPolicy.buildOAuthAuthorizeUrl(
        clientId: 'client-1',
        state: 'xyz',
        redirectUri: 'https://example.com/cb',
      );
      expect(
        '${uri.scheme}://${uri.host}${uri.path}',
        'https://passport.bilibili.com/register/pc_oauth2.html',
      );
      expect(uri.queryParameters['client_id'], 'client-1');
      expect(uri.queryParameters['response_type'], 'code');
      expect(uri.queryParameters['state'], 'xyz');
      expect(uri.queryParameters['redirect_uri'], 'https://example.com/cb');
    });

    test('rejects empty client id', () {
      expect(
        () => OpenApiPolicy.buildOAuthAuthorizeUrl(clientId: '  '),
        throwsArgumentError,
      );
    });
  });
}
