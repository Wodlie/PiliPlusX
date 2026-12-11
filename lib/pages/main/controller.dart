import 'package:PiliPlus/services/account_service.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// `open` 分支的首页控制器。
///
/// 私有消费者接口（首页推荐、动态流、消息角标…）已随 reverse-engineered
/// HTTP/gRPC 层删除；这里只保留官方 OAuth2 登录态的展示信号。
class MainController extends GetxController with AccountMixin {
  /// 官方开放平台文档（浏览器直接访问的公开网页）。
  static const String openApiDocsUrl = 'https://open.bilibili.com/doc';

  /// 当前主账号 mid（未登录为 0）。
  int get mid => Accounts.main.isLogin ? Accounts.main.mid : 0;

  bool get isLogin => Accounts.main.isLogin;

  final TextEditingController searchController = TextEditingController();

  @override
  void onClose() {
    searchController.dispose();
    super.onClose();
  }

  @override
  void onChangeAccount(bool isLogin) {
    update();
  }
}
