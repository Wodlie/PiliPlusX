import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/open_api_webview_fallback.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

extension SelectableRegionStateExt on SelectableRegionState {
  static final _schemeRegex = RegExp(r'[\w\-]+://\S');

  void addLaunchMenuIfNeeded(
    List<ContextMenuButtonItem> buttonItems, {
    required int index,
  }) {
    if (isUncollapsed) {
      final isScheme = selectedText?.startsWith(_schemeRegex) == true;
      buttonItems.insertOrAdd(
        index,
        ContextMenuButtonItem(
          label: isScheme ? '在官方网页打开' : '站内搜索',
          onPressed: () => onMenuPressed(
            isScheme
                ? openOfficialWeb
                : (text) => Get.toNamed(
                    '/webview',
                    parameters: {
                      'url': OpenApiWebviewFallback.search(text).toString(),
                    },
                  ),
          ),
        ),
      );
    }
  }

  /// `open` branch: the deleted `PageUtils.handleWebview` only ever routed to
  /// the in-app browser; keep that behaviour, but strictly for official HTTPS
  /// Bilibili web hosts (`OpenApiWebviewFallback.isOfficialWebUri`).
  static void openOfficialWeb(String text) {
    final uri = Uri.tryParse(text);
    if (uri == null || !OpenApiWebviewFallback.isOfficialWebUri(uri)) {
      SmartDialog.showToast('Open API 安全模式：仅允许打开官方 Bilibili 网页');
      return;
    }
    Get.toNamed('/webview', parameters: {'url': uri.toString()});
  }

  /// apply `lib/scripts/selectable_region.patch`
  String? get selectedText => selectable?.getSelectedContent()?.plainText;

  /// apply `lib/scripts/selectable_region.patch`
  bool get isUncollapsed => selectionDelegate.value.status == .uncollapsed;

  void onMenuPressed(
    ValueChanged<String> callback, {
    ValueGetter<String?>? content,
  }) {
    final text = content?.call() ?? selectedText;
    hideAndClear();
    if (text != null && text.isNotEmpty) {
      callback(text);
    }
  }

  void hideAndClear() {
    hideToolbar();
    clearSelection();
  }
}
