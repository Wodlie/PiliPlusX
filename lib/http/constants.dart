/// Official Bilibili web / Open Platform hosts for the pruned `open` branch.
///
/// These are public, documented Bilibili domains only. There are **no**
/// hardcoded private `appkey`/`appsec` values and no private-client header
/// spoofing anywhere in this file — app-API traffic was removed together with
/// the reverse-engineered `lib/grpc/` and private HTTP layers.
abstract final class HttpString {
  static const String baseUrl = 'https://www.bilibili.com';
  static const String apiBaseUrl = 'https://api.bilibili.com';
  static const String liveUrl = 'https://live.bilibili.com';
  static const String passBaseUrl = 'https://passport.bilibili.com';
  static const String messageBaseUrl = 'https://message.bilibili.com';
  static const String dynamicShareBaseUrl = 'https://t.bilibili.com';
  static const String opusBaseUrl = 'https://www.bilibili.com/opus';
  static const String spaceBaseUrl = 'https://space.bilibili.com';
  static const String accountBaseUrl = 'https://account.bilibili.com';
  static const String mallBaseUrl = 'https://mall.bilibili.com';
}
