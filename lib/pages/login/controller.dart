import 'dart:math';

import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// `open` 分支的登录控制器：只走官方开放平台 OAuth2。
///
/// 旧的短信/密码/扫码 + appkey 签名登录链路依赖未公开接口与硬编码私有
/// appkey/appsec，已整体删除。这里只做三件事：
///  1. 用 [OpenApiPolicy.buildOAuthAuthorizeUrl] 生成官方授权页并交给
///     `/webview` 打开；
///  2. 展示当前账号登录态；
///  3. 清除本地保存的账号 cookie（登出）。
class LoginController extends GetxController {
  final TextEditingController clientIdController = TextEditingController();
  final TextEditingController redirectController = TextEditingController();

  final Random _random = Random.secure();

  bool get isLogin => Accounts.main.isLogin;
  int get mid => Accounts.main.mid;

  /// 官方文档要求的 CSRF 防护参数：本次会话随机生成。
  String _newState() => List.generate(16, (_) {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return chars[_random.nextInt(chars.length)];
  }).join();

  /// 生成并打开官方 OAuth2 授权页（passport.bilibili.com）。
  void openAuthorizePage() {
    final clientId = clientIdController.text.trim();
    if (clientId.isEmpty) {
      SmartDialog.showToast('请填写开放平台登记的 client_id');
      return;
    }
    final Uri uri;
    try {
      uri = OpenApiPolicy.buildOAuthAuthorizeUrl(
        clientId: clientId,
        state: _newState(),
        redirectUri: redirectController.text.trim(),
      );
    } on ArgumentError catch (e) {
      SmartDialog.showToast('无效参数：${e.message}');
      return;
    }
    Get.toNamed('/webview', parameters: {'url': uri.toString()});
  }

  /// 清除本地账号（含 cookie jar）。
  Future<void> logout() async {
    await Accounts.clear();
    update();
    SmartDialog.showToast('已清除本地登录 cookie');
  }

  @override
  void onClose() {
    clientIdController.dispose();
    redirectController.dispose();
    super.onClose();
  }
}
