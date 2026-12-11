import 'dart:io' show Platform;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/main.dart' show webViewEnvironment;
import 'package:PiliPlus/utils/open_api_webview_fallback.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 官方网页浏览器（`open` 分支精简版）。
///
/// 只允许两类目标：
///  * [OpenApiWebviewFallback] 的四个内容网页 host（www/space/live/search）；
///  * `bilibiliRootDomains` 里的其它官方域（passport OAuth2、open.bilibili.com
///    文档、member/live-open 开放平台页），一律要求 HTTPS + 无端口 + 无 userinfo。
///
/// 不再做私有 cookie 注入、app-sign 伪装或 JS bridge：登录态完全来自用户在
/// 官方网页里自己完成的操作留在系统 WebView 会话里。
class WebviewPage extends StatefulWidget {
  const WebviewPage({super.key});

  /// 除 [OpenApiWebviewFallback.allowedHosts] 外显式放行的官方网页 / OAuth2 / 开放平台域。
  static const Set<String> extraAllowedHosts = {
    'bilibili.com',
    'm.bilibili.com',
    'passport.bilibili.com',
    'm.passport.bilibili.com',
    'open.bilibili.com',
    'openhome.bilibili.com',
    'member.bilibili.com',
    'account.bilibili.com',
    't.bilibili.com',
    'message.bilibili.com',
    'mall.bilibili.com',
  };

  /// 仅放行显式白名单内的官方网页 / OAuth2 / 开放平台 HTTPS 域，拒绝私有 API 子域与畸形主机名。
  static bool isAllowedWebUri(Uri uri) {
    if (OpenApiWebviewFallback.isOfficialWebUri(uri)) return true;
    if (uri.scheme != 'https') return false;
    if (uri.hasPort && uri.port != 443) return false;
    if (uri.userInfo.isNotEmpty) return false;
    final host = uri.host.toLowerCase();
    return extraAllowedHosts.contains(host);
  }

  @override
  State<WebviewPage> createState() => _WebviewPageState();
}

class _WebviewPageState extends State<WebviewPage> {
  double _progress = 0;
  bool _loading = true;
  InAppWebViewController? _controller;

  Uri? get _target {
    final raw = Get.parameters['url'];
    if (raw == null) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null || !WebviewPage.isAllowedWebUri(uri)) return null;
    return uri;
  }

  @override
  Widget build(BuildContext context) {
    final target = _target;
    if (target == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('官方网页')),
        body: const Center(child: Text('缺少或非法的 url 参数（仅支持官方 HTTPS 域名）')),
      );
    }
    // flutter_inappwebview 不支持 Linux：给出可复制的官方链接而不是崩溃。
    if (Platform.isLinux) {
      return Scaffold(
        appBar: AppBar(
          title: const Text('官方网页'),
          actions: [
            IconButton(
              tooltip: '复制链接',
              icon: const Icon(Icons.copy),
              onPressed: () => Utils.copyText(target.toString()),
            ),
          ],
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              '当前平台未内嵌浏览器，请复制链接到外部浏览器打开：\n\n${target.toString()}',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: Text(target.host, maxLines: 1, overflow: TextOverflow.ellipsis),
        bottom: _progress < 1 && _loading
            ? PreferredSize(
                preferredSize: const Size.fromHeight(2),
                child: LinearProgressIndicator(value: _progress),
              )
            : null,
        actions: [
          if (kDebugMode)
            IconButton(
              tooltip: '刷新',
              icon: const Icon(Icons.refresh),
              onPressed: () => _controller?.reload(),
            ),
        ],
      ),
      body: InAppWebView(
        webViewEnvironment: webViewEnvironment,
        initialUrlRequest: URLRequest(url: WebUri(target.toString())),
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          useShouldOverrideUrlLoading: true,
          supportZoom: false,
          // 普通浏览器 UA，不伪装任何私有客户端。
          userAgent: BrowserUa.platform,
        ),
        onWebViewCreated: (controller) => _controller = controller,
        onProgressChanged: (context, progress) =>
            setState(() => _progress = progress / 100),
        onLoadStart: (context, url) => setState(() => _loading = true),
        onLoadStop: (context, url) => setState(() => _loading = false),
        shouldOverrideUrlLoading: (context, navigationAction) async {
          // `WebUri` implements `Uri`; no conversion needed.
          final uri = navigationAction.request.url;
          if (uri == null || !WebviewPage.isAllowedWebUri(uri)) {
            SmartDialog.showToast('已阻止离开官方 Bilibili 域名');
            return NavigationActionPolicy.CANCEL;
          }
          return NavigationActionPolicy.ALLOW;
        },
      ),
    );
  }
}
