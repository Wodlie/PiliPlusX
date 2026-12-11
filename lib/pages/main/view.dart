import 'package:PiliPlus/pages/main/controller.dart';
import 'package:PiliPlus/utils/open_api_webview_fallback.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 「OpenAPI + 官方网页外壳」首页。
///
/// 不再有私有接口的推荐流/动态流：只提供 bilibili.com 官方网页入口
/// （经 `/webview` 打开，域名由 [OpenApiWebviewFallback] 校验）与
/// 官方 OAuth2 登录入口（`/login`）。
class MainApp extends StatefulWidget {
  const MainApp({super.key});

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  @override
  void initState() {
    super.initState();
    Get.put(MainController());
  }

  static void _openWeb(String url) {
    Get.toNamed('/webview', parameters: {'url': url});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('PiliPlusX · OpenAPI 外壳'),
        actions: [
          IconButton(
            tooltip: '登录 / OAuth2',
            icon: const Icon(Icons.account_circle_outlined),
            onPressed: () => Get.toNamed('/login'),
          ),
        ],
      ),
      body: GetBuilder<MainController>(
        builder: (controller) => ListView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          children: [
            Text(
              controller.isLogin
                  ? '已登录（mid: ${controller.mid}）'
                  : '未登录（匿名官方网页浏览）',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            const _SectionTitle(title: '官方网页入口'),
            _WebTile(
              icon: Icons.home_outlined,
              title: '哔哩哔哩首页',
              subtitle: OpenApiWebviewFallback.homePage.toString(),
              onTap: () => _openWeb(OpenApiWebviewFallback.homePage.toString()),
            ),
            _WebTile(
              icon: Icons.search,
              title: '搜索',
              subtitle: '在官方搜索页中检索视频 / 用户 / 专栏',
              onTap: () => _openSearch(context, controller),
            ),
            _WebTile(
              icon: Icons.dynamic_feed_outlined,
              title: '动态',
              subtitle: controller.isLogin
                  ? '我的动态（官方空间页）'
                  : '登录后可直达个人动态',
              onTap: () => controller.isLogin
                  ? _openWeb(
                      OpenApiWebviewFallback.dynamics(controller.mid)
                          .toString(),
                    )
                  : Get.toNamed('/login'),
            ),
            _WebTile(
              icon: Icons.person_outline,
              title: '用户空间',
              subtitle: '按 UID 打开 space.bilibili.com',
              onTap: () => _openSpace(context),
            ),
            _WebTile(
              icon: Icons.live_tv_outlined,
              title: '直播',
              subtitle: 'live.bilibili.com 官方直播页',
              onTap: () => _openWeb(
                Uri.https(OpenApiWebviewFallback.liveHost, '/').toString(),
              ),
            ),
            const SizedBox(height: 12),
            const _SectionTitle(title: 'OpenAPI / OAuth2'),
            _WebTile(
              icon: Icons.login_outlined,
              title: '官方 OAuth2 登录',
              subtitle: 'passport.bilibili.com 授权页（开放平台）',
              onTap: () => Get.toNamed('/login'),
            ),
            _WebTile(
              icon: Icons.description_outlined,
              title: '开放平台文档',
              subtitle: MainController.openApiDocsUrl,
              onTap: () => _openWeb(MainController.openApiDocsUrl),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }

  Future<void> _openSearch(
    BuildContext context,
    MainController controller,
  ) async {
    final keyword = await _askText(
      context,
      title: '站内搜索',
      placeholder: '输入关键词',
      textController: controller.searchController,
    );
    if (keyword != null && keyword.trim().isNotEmpty) {
      _openWeb(OpenApiWebviewFallback.search(keyword.trim()).toString());
    }
  }

  Future<void> _openSpace(BuildContext context) async {
    final input = await _askText(context, title: '用户 UID', placeholder: '例如 2');
    if (input == null) return;
    final mid = int.tryParse(input.trim());
    if (mid == null || mid <= 0) {
      SmartDialog.showToast('UID 无效');
      return;
    }
    _openWeb(OpenApiWebviewFallback.space(mid).toString());
  }

  Future<String?> _askText(
    BuildContext context, {
    required String title,
    required String placeholder,
    TextEditingController? textController,
  }) {
    final editing = textController ?? TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: editing,
          autofocus: true,
          decoration: InputDecoration(hintText: placeholder),
          onSubmitted: (value) => Navigator.of(context).pop(value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(editing.text),
            child: const Text('打开'),
          ),
        ],
      ),
    ).whenComplete(() {
      if (textController == null) editing.dispose();
    });
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Text(
        title,
        style: theme.textTheme.titleMedium?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _WebTile extends StatelessWidget {
  const _WebTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(
        subtitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.bodySmall,
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}
