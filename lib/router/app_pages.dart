import 'package:PiliPlus/pages/login/view.dart';
import 'package:PiliPlus/pages/main/view.dart';
import 'package:PiliPlus/pages/webview/view.dart';
import 'package:get/get.dart';

/// `open` 分支的最小路由表。
///
/// 所有消费者功能页（视频/动态/评论/直播/消息/收藏/设置…）随私有 API 层
/// 一并删除；外壳只保留首页、官方网页浏览器与 OAuth2 登录三个入口。
class Routes {
  static final List<GetPage<dynamic>> getPages = [
    GetPage(name: '/', page: () => const MainApp()),
    GetPage(name: '/webview', page: () => const WebviewPage()),
    GetPage(name: '/login', page: () => const LoginPage()),
  ];
}
