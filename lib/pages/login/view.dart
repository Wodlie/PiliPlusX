import 'package:PiliPlus/http/open_api_policy.dart' show openApiDocUrl;
import 'package:PiliPlus/pages/login/controller.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

/// 官方 OAuth2 登录页（`open` 分支）。
///
/// 私有登录接口（短信/密码/扫码登录、极验验证）已删除；登录一律走
/// `passport.bilibili.com` 官方授权页，由用户在网页内完成。
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  @override
  void initState() {
    super.initState();
    Get.put(LoginController());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('官方 OAuth2 登录')),
      body: GetBuilder<LoginController>(
        builder: (controller) => ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      controller.isLogin
                          ? '当前账号已登录（mid: ${controller.mid}）'
                          : '当前未登录（匿名浏览官方网页）',
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Open API 分支仅支持开放平台登记的官方 OAuth2 授权：'
                      '填写你在 open.bilibili.com 创建的应用 client_id，'
                      '在官方授权页完成登录与授权。',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: controller.clientIdController,
                      decoration: const InputDecoration(
                        labelText: 'client_id（开放平台应用）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: controller.redirectController,
                      decoration: const InputDecoration(
                        labelText: 'redirect_uri（可选，须与登记值一致）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        FilledButton.icon(
                          onPressed: controller.openAuthorizePage,
                          icon: const Icon(Icons.login),
                          label: const Text('打开官方授权页'),
                        ),
                        const SizedBox(width: 12),
                        if (controller.isLogin)
                          OutlinedButton(
                            onPressed: controller.logout,
                            child: const Text('清除本地登录'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Center(
              child: Text(
                '接口与文档：$openApiDocUrl',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
