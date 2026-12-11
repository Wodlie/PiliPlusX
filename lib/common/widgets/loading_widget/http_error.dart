import 'package:PiliPlus/common/assets.dart';
import 'package:PiliPlus/common/widgets/selection_text.dart';
import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/utils/open_api_webview_fallback.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

class HttpError extends StatelessWidget {
  const HttpError({
    super.key,
    this.isSliver = true,
    this.errMsg,
    this.onReload,
    this.btnText,
    this.safeArea = true,
    this.openApiFallbackUrl,
  });

  final bool isSliver;
  final String? errMsg;
  final VoidCallback? onReload;
  final String? btnText;
  final bool safeArea;

  /// When [errMsg] carries an [OpenApiBlockedException] (or the caller already
  /// knows which official page applies), this offers the WebView fallback.
  final Uri? openApiFallbackUrl;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final blocked = OpenApiBlockedException.isBlockedText(errMsg);
    final fallbackUrl = openApiFallbackUrl ?? OpenApiWebviewFallback.homePage;
    final child = Column(
      mainAxisSize: .min,
      mainAxisAlignment: .center,
      crossAxisAlignment: .center,
      children: [
        const SizedBox(height: 40),
        SvgPicture.asset(Assets.error, height: 200),
        const SizedBox(height: 30),
        if (blocked)
          Padding(
            padding: const .symmetric(horizontal: 16, vertical: 5),
            child: OpenApiWebviewFallbackCard(
              message: errMsg,
              targetUri: fallbackUrl,
              compact: true,
            ),
          )
        else
          Padding(
            padding: const .symmetric(horizontal: 16, vertical: 5),
            child: SelectionText(
              errMsg ?? '没有数据',
              textAlign: .center,
              style: theme.textTheme.titleSmall,
            ),
          ),
        if (onReload != null)
          FilledButton.tonal(
            onPressed: onReload,
            style: FilledButton.styleFrom(
              tapTargetSize: .padded,
              backgroundColor: theme.colorScheme.primary.withAlpha(20),
            ),
            child: Text(
              btnText ?? '点击重试',
              style: TextStyle(color: theme.colorScheme.primary),
            ),
          ),
        if (safeArea)
          SizedBox(height: 40 + MediaQuery.viewPaddingOf(context).bottom),
      ],
    );

    return isSliver
        ? SliverToBoxAdapter(child: child)
        : SizedBox(width: double.infinity, child: child);
  }
}
