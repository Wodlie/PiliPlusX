import 'package:PiliPlus/common/widgets/selection_text.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// Safe builders for the official Bilibili web pages that replace unsupported
/// consumer features on the `open` branch.
///
/// Every builder validates the resulting URI against an explicit HTTPS +
/// official-host rule, so a malformed id (for example one containing `@` or a
/// scheme) can never turn into an arbitrary URL injected into the in-app
/// WebView.
abstract final class OpenApiWebviewFallback {
  static const String wwwHost = 'www.bilibili.com';
  static const String spaceHost = 'space.bilibili.com';
  static const String liveHost = 'live.bilibili.com';
  static const String searchHost = 'search.bilibili.com';

  /// Default destination when a blocked request has no specific official page:
  /// the Bilibili home page.
  static final Uri homePage = Uri.https(wwwHost, '/');

  static const Set<String> allowedHosts = {
    wwwHost,
    spaceHost,
    liveHost,
    searchHost,
  };

  static Uri video(String bvid) =>
      _build(wwwHost, '/video/${_safeId(bvid, 'bvid')}');

  static Uri space(int mid) =>
      _build(spaceHost, '/${_safeNumeric(mid, 'mid')}');

  static Uri liveRoom(int roomId) =>
      _build(liveHost, '/${_safeNumeric(roomId, 'roomId')}');

  static Uri search(String keyword) =>
      _build(searchHost, '/all', queryParameters: {'keyword': keyword});

  static Uri dynamics(int mid) =>
      _build(spaceHost, '/${_safeNumeric(mid, 'mid')}/dynamic');

  static Uri article(int cvId) =>
      _build(wwwHost, '/read/cv${_safeNumeric(cvId, 'cvId')}');

  static Uri bangumi(int epId) =>
      _build(wwwHost, '/bangumi/play/ep${_safeNumeric(epId, 'epId')}');

  /// Generic escape hatch that still enforces the official host set and HTTPS.
  static Uri official(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) {
      throw ArgumentError.value(url, 'url', '不是合法的 URL');
    }
    _validateOfficial(uri);
    return uri;
  }

  static bool isOfficialWebUri(Uri uri) =>
      uri.scheme == 'https' &&
      (!uri.hasPort || uri.port == 443) &&
      uri.userInfo.isEmpty &&
      allowedHosts.contains(uri.host);

  static void _validateOfficial(Uri uri) {
    if (!isOfficialWebUri(uri)) {
      throw ArgumentError.value(
        uri.toString(),
        'url',
        '仅允许 HTTPS 的官方 Bilibili 网页域名 (${allowedHosts.join(', ')})',
      );
    }
  }

  static Uri _build(
    String host,
    String path, {
    Map<String, String>? queryParameters,
  }) {
    final uri = Uri(
      scheme: 'https',
      host: host,
      path: path,
      queryParameters: queryParameters,
    );
    _validateOfficial(uri);
    return uri;
  }

  /// Path segments must not smuggle separators, schemes or user-info syntax.
  static String _safeId(String value, String name) {
    final trimmed = value.trim();
    if (trimmed.isEmpty || !RegExp(r'^[0-9A-Za-z_-]+$').hasMatch(trimmed)) {
      throw ArgumentError.value(value, name, '非法标识');
    }
    return trimmed;
  }

  static int _safeNumeric(int value, String name) {
    if (value <= 0) {
      throw ArgumentError.value(value, name, '必须为正整数');
    }
    return value;
  }
}

/// Explains why a request was blocked and offers to continue on the official
/// Bilibili web page inside the in-app WebView (`/webview`).
///
/// Uses only `package:material_ui/material_ui.dart` per repo rules.
class OpenApiWebviewFallbackCard extends StatelessWidget {
  const OpenApiWebviewFallbackCard({
    super.key,
    this.message,
    this.targetUri,
    this.buttonText = '在官方网页中打开',
    this.compact = false,
  });

  /// Blocked exception text (usually [OpenApiBlockedException.userMessage]).
  final String? message;

  /// Official Bilibili web page to open. When null only the explanation shows.
  final Uri? targetUri;

  final String buttonText;

  /// `true` renders a slimmer card suitable for embedding in list errors.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final target = targetUri;
    return Card(
      margin: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 16,
        vertical: compact ? 4 : 8,
      ),
      color: colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: EdgeInsets.all(compact ? 12 : 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.shield_outlined,
                  size: 18,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Open API 安全模式',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SelectionText(
              message ?? '此功能依赖未公开的 Bilibili 接口，已在本分支禁用。',
              style: theme.textTheme.bodySmall,
            ),
            if (target != null) ...[
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.tonalIcon(
                  onPressed: () => _openOfficialPage(target),
                  icon: const Icon(Icons.open_in_browser, size: 18),
                  label: Text(buttonText),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _openOfficialPage(Uri target) {
    // Re-validate at the click site so a mutated widget can never navigate to
    // a non-official page.
    if (!OpenApiWebviewFallback.isOfficialWebUri(target)) {
      throw ArgumentError.value(target.toString(), 'target', '非官方网页地址');
    }
    Get.toNamed(
      '/webview',
      parameters: {'url': target.toString()},
    );
  }
}
