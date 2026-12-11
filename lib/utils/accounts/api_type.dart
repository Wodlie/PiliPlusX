import 'package:PiliPlus/models/common/account_type.dart';

/// Request → account routing for the pruned `open` branch.
///
/// The multi-role private consumer APIs (heartbeat / history / reply /
/// blacklist / report …) were deleted together with `lib/http/api.dart`, so
/// every surviving request runs against the **main** account. Only the
/// official login / OAuth2 endpoints still need to stay anonymous.
abstract final class ApiType {
  /// 登录 / OAuth2 端点必须以匿名身份发出，不能携带已保存的账号 cookie。
  static const Set<String> loginApi = {
    '/x/account-oauth2/v1/token',
    '/x/account-oauth2/v1/refresh_token',
  };

  /// 已删除的私有消费者接口不再做角色分流：空表 ⇒ 一律回落到
  /// [AccountType.main]（见 `AccountManager._accountTypeFor`）。
  static const Map<AccountType, Set<String>> apiTypeSet = {
    AccountType.main: {},
  };
}
