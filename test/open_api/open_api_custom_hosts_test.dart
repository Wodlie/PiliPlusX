import 'dart:io';

import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';

/// Regression coverage for the settings-driven bypasses:
/// * `Pref.apiHKUrl` is a transport-level proxy independent from
///   `enableCustomApiHost`, so it must always be part of the policy;
/// * `Pref.customSearchBaseUrl` must be enumerated like the other custom hosts;
/// * every configured custom host is enforced as Bilibili (undocumented paths
///   are blocked even when they look like the official endpoint).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_open_hosts_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  setUp(() async {
    await GStorage.setting.put(SettingBoxKey.enableCustomApiHost, false);
    await GStorage.setting.put(SettingBoxKey.apiHKUrl, '');
    await GStorage.setting.put(SettingBoxKey.customSearchBaseUrl, '');
    await GStorage.setting.put(SettingBoxKey.customBaseUrl, '');
  });

  test('apiHKUrl is configured without enableCustomApiHost', () async {
    await GStorage.setting.put(
      SettingBoxKey.apiHKUrl,
      'https://hk.example.com',
    );

    expect(
      OpenApiPolicy.configuredCustomHosts(),
      contains('https://hk.example.com'),
    );
    expect(
      OpenApiPolicy.validateRequest(
        Uri.parse('https://hk.example.com/x/web-interface/view'),
      ),
      isNotNull,
      reason: '港澳台代理 Host 必须按 Bilibili Host 执行白名单',
    );
    expect(
      OpenApiPolicy.validateRequest(
        Uri.parse('https://hk.example.com/arcopen/fn/user/account/info'),
      ),
      isNotNull,
      reason: '自定义 Host 不能冒充官方 Open Platform origin',
    );
  });

  test('customSearchBaseUrl is part of configured custom hosts', () async {
    await GStorage.setting.put(SettingBoxKey.enableCustomApiHost, true);
    await GStorage.setting.put(
      SettingBoxKey.customSearchBaseUrl,
      'https://search.example.com',
    );

    final hosts = OpenApiPolicy.configuredCustomHosts();
    expect(hosts, contains('https://search.example.com'));
    expect(
      OpenApiPolicy.isBilibiliHost(
        'search.example.com',
        customHosts: hosts,
      ),
      isTrue,
    );
    expect(
      OpenApiPolicy.validateRequest(
        Uri.parse('https://search.example.com/x/web-interface/view'),
      ),
      isNotNull,
    );
  });
}
