# `open` 分支：Bilibili Open Platform 安全模式

`open` 分支从 `dev` 派生，目标是**只**允许 `https://open.bilibili.com/doc` 中
正式登记接口离开 App。任何未公开的 Bilibili HTTP 接口、私有 gRPC、
设备/风控遥测都在传输层被拦截；不支持的消费端功能回退到官方
`bilibili.com` 网页（App 内 WebView，路由 `/webview`）。

## 1. 允许清单（唯一出口）

| 类别 | 方法与地址 |
| --- | --- |
| OAuth2 | `POST https://api.bilibili.com/x/account-oauth2/v1/token`、`POST https://api.bilibili.com/x/account-oauth2/v1/refresh_token` |
| OAuth2 授权页 | `https://passport.bilibili.com/register/pc_oauth2.html`（WebView 打开） |
| 账号 | `GET /arcopen/fn/user/account/info`、`GET /arcopen/fn/user/account/scopes` |
| 稿件 | `GET /arcopen/fn/archive/view`、`GET /arcopen/fn/archive/viewlist`、`GET /arcopen/fn/archive/type/list`、`POST /arcopen/fn/archive/init`、`POST /arcopen/fn/archive/upload`、`POST /arcopen/fn/archive/complete`、`POST /arcopen/fn/archive/add-it`、`POST /arcopen/fn/archive/edit`、`POST /arcopen/fn/archive/delete`、`POST /arcopen/fn/archive/cover/upload` |
| 数据 | `GET /arcopen/fn/data/user/stat`、`GET /arcopen/fn/data/arc/stat`、`GET /arcopen/fn/data/arc/inc-stats`、`GET /arcopen/fn/data/art/stat` |
| 评论 | `GET /arcopen/fn/v2/comment/list`、`POST /arcopen/fn/v2/comment/reply`、`POST /arcopen/fn/v2/comment/delete`、`POST /arcopen/fn/v2/comment/top` |
| 直播开放平台 | `https://live-open.biliapi.com/v2/app/start`、`/v2/app/end`、`/v2/app/heartbeat`、`/v2/app/batchHeartbeat` |

`arcopen` 系列全部位于 `https://member.bilibili.com` 之下。

匹配规则（`lib/http/open_api_policy.dart`）是**精确的 HTTPS scheme + host +
path**：不看方法、不做前缀匹配、不允许 `http`、非 443 端口或 URL 内凭据。
Bilibili 域名族的识别覆盖 `bilibili.com`、`biliapi.com`、`biliapi.net`、
`bilivideo.com`、`bilivideo.net`、`bilivideo.cn`、`hdslb.com`、`b23.tv`、
`biliimg.com`、`bilibili.tv`、`szbdyd.com`、`acg.tv`、`bili22.cn`、
`bili23.cn`、`bili33.cn`、`bili2233.cn`（含全部子域），以及 Bilibili 的
Akamai UPOS 镜像 `upos-*.akamaized.net`（仅 `upos-` 前缀；无关的
`akamaized.net` 主机不受影响），还有 `Pref` 中用户自定义的 API host
（`enableCustomApiHost` 开启时的全部自定义 Host + 搜索 Host，以及**无条件**
包含的 `apiHKUrl` 港澳台代理）。Host 归一化会去掉全部尾点，`api.bilibili.com.`
与 `localhost.` 不会因 FQDN 尾点绕过匹配。本地/私有地址（`localhost`、
`127.0.0.1`、RFC1918、`169.254/16`、RFC 6598 CGNAT `100.64.0.0/10`、`.local`、
规范化/展开的 IPv6 ULA/loopback/unspecified/IPv4-mapped）一律拒绝；IPv6
zone identifier（`[fe80::1%25eth0]` / `[fe80::1%eth0]`）在解析前被剥离，
因此带 zone 的 link-local 地址同样按私有地址拦截。

## 2. 被拦截的传输层

| 位置 | 行为 |
| --- | --- |
| `lib/http/init.dart` | `OpenApiEnforcementInterceptor` 是 `Request.dio` 与 `Request.http11Dio` 的**第一个**拦截器；`onRequest` 对**每个**请求强制 `followRedirects = false`（adapter 层不跟随 3xx），命中非白名单 Bilibili 地址时在 adapter I/O 之前以 `DioExceptionType.cancel` + `OpenApiBlockedException` 拒绝。 |
| `lib/http/init.dart` 拦截器链 | `open` 分支**不安装** `CustomHostInterceptor` 与 `HkApiRetryInterceptor`：URL 重写在白名单校验之后执行，会把已放行的 OAuth2/Open-API 请求改写到未校验的 HTTP/私有 Host；`_cloneHttp11Dio()` 也会移除它们。 |
| `lib/http/init.dart` `Request.buvidActive` | 直接返回的安全 no-op：不再构造 Gaia/ExClimbCongLing（`/x/internal/gaia-gateway/ExClimbCongLing`）AES/RSA 风控上报。 |
| `lib/grpc/grpc_req.dart` | `GrpcReq.request(...)` 立即返回 `Error('[open-api-blocked] Open API 安全模式：已禁用未公开的 Bilibili 私有 gRPC 接口')`，不读 `Pref`、不建 metadata、不发请求。 |
| `lib/tcp/live.dart` | 直播聊天套接字仅接受官方 Live Open Platform 的 `wss://live-open.biliapi.com`（443）会话地址，其它 `wss://` 弹幕服务器直接跳过。 |
| `lib/http/api.dart` | 全部旧 Web/App 接口常量保留作历史参考，但任何调用都会在拦截器层被拒绝；它们不会进入白名单。 |
| `lib/http/auth_probe_log_interceptor.dart` | 生命周期校验请求与**被白名单拦截**的请求（`OpenApiEnforcementInterceptor.blockedExtraKey` / `isBlocked(err)`）整条静音，`LogInterceptor` 一行都不输出。 |
| `lib/http/sensitive_log.dart` | 其余日志仍经 `SensitiveLog.maskLine` 兜底：`access_key`、`access_token`、`refresh_token`、`SensitiveLog.keys` 新增的 `client_secret` / `app_secret` / `appsec` / `authorization`、`cookie` 等字段值一律替换为 `***`。 |

非 Bilibili 的公网 HTTPS（GitHub 更新检查、SponsorBlock、用户自带
`Dio` 的第三方 AI 端点）不受影响——本分支限制的是 **Bilibili API**。
第三方 AI 端点（`OpenAiCompatibleSummaryProvider` / `ContentGuardAiProvider`）
的私有 `Dio` 额外固定 `followRedirects: false`，并在 `onRequest` 中拒绝任何
Bilibili 域名（`OpenApiPolicy.isBilibiliHost`，含自定义 Host）：用户配置的
AI 端点既不能指向 Bilibili，也不能通过 3xx 跳到 Bilibili；本地/私有 HTTP
端点（如本地 Ollama）仍然可用。

## 3. 官方 Open Platform 客户端

`lib/http/open_bilibili_client.dart` 提供：

- OAuth2 授权 URL 构造（`OpenApiPolicy.buildOAuthAuthorizeUrl`，带
  `client_id`/`response_type`/可选 `state`/`redirect_uri`）与
  `exchangeCode` / `refreshToken`（`OAuth2Token`）。
- Live Open Platform HMAC-SHA256 签名（`LiveOpenSigner`）：
  - `x-bili-content-md5` = body 的小写十六进制 MD5；
  - `x-bili-accesskeyid`、`x-bili-content-md5`、
    `x-bili-signature-method: HMAC-SHA256`、`x-bili-signature-nonce`、
    `x-bili-signature-version: 1.0`、`x-bili-timestamp`；
  - 按 header 名升序 `name:value` 以 `\n` 连接后，用 `appSecret`
    做 HMAC-SHA256，小写十六进制写入 `Authorization`。
  - 同一输入 + 同一 nonce/timestamp 时签名确定性可复现（便于测试与审计）；
  - 请求体只 `jsonEncode` **一次**，`x-bili-content-md5` 与 HMAC 签名覆盖的
    就是实际发送的那个 JSON 字符串，`Content-Type` 固定 `application/json`。
- 所有 `_dio` 调用都带 `extra: {AccountManager.skipAccountExtra: true}`：
  `AccountManager.onRequest` 在解析账号之前就识别该标记并直接放行，因此
  OAuth2 / `arcopen` / Live Open Platform 请求不会被注入 `Constants.baseHeaders`
  （`env` / `app-key` / `x-bili-aurora-zone`）、`referer`、私有 `x-bili-*`
  请求头或会话 Cookie；`onResponse` / `onError` 同样跳过 cookie jar 写入。
  （旧实现只是传入 `NoAccount()`，但它会先被 `AnonymousAccount` 归一化并
  写回，导致这次隔离实际失效。）OAuth2 的 `exchangeCode` / `refreshToken`
  显式使用 `application/x-www-form-urlencoded`。
- 类型化 `arcopen` 方法：账号信息/授权范围、稿件详情/列表、
  账号与稿件统计；以及直播开放平台的 start/end/heartbeat/batchHeartbeat。

## 4. WebView 回退

`lib/utils/open_api_webview_fallback.dart`：

- `OpenApiWebviewFallback` 仅构造 `https://www.bilibili.com`、
  `space.bilibili.com`、`live.bilibili.com`、`search.bilibili.com` 上的
  官方页面，并校验 scheme/host/port/无 user-info；bvid、mid、roomId 等
  标识只接受 `[0-9A-Za-z_-]` 或正整数，杜绝 URL 注入。
- `OpenApiWebviewFallbackCard` 用 `package:material_ui/material_ui.dart`
  渲染说明与「在官方网页中打开」按钮；点击时再次校验后用
  `Get.toNamed('/webview', parameters: {'url': ...})` 打开 App 内 WebView。
- `HttpError`（`lib/common/widgets/loading_widget/http_error.dart`）
  在 `errMsg` 含 `[open-api-blocked]` 标记时自动展示该卡片；调用方可传
  `openApiFallbackUrl` 指定具体官方页面。

## 5. DMCA 合规源码瘦身（OpenAPI + 官方 WebView 壳）

为避免 DMCA / 反规避合规风险，本分支已直接删除无法通过官方 OpenAPI 或官方网页 WebView 实现的逆向模块与消费端页面，收口为最小化 **OpenAPI + 官方 `/webview` 浏览器壳** 架构：

- **已删除的高风险逆向与私有协议源码**：
  - 全部私有 gRPC 封装与 protobuf 定义：`lib/grpc/`（含 `grpc_req.dart`、`lib/grpc/bilibili/**` 等）与 `lib/tcp/`。
  - 逆向签名、风控对抗、地区代理与自定义 Host 重写：`lib/utils/app_sign.dart`、`lib/utils/wbi_sign.dart`、`lib/utils/login_utils.dart`、`lib/http/hk_api_retry_interceptor.dart`、`lib/http/custom_host_interceptor.dart`、`lib/utils/accounts/app_device_profile.dart` 中的私密 `appKey`/`appSec` 与 `gaia_report.dart`。
  - 未文档化的私有 HTTP API 与流提取/下载/大会员/SponsorBlock 封装：`lib/http/api.dart`、`api_hosts.dart`、`download.dart`、`vip.dart`、`sponsor_block*.dart`、`video.dart`、`playurl`、`live.dart`、`dynamics.dart`、`reply*.dart`、`search.dart`、`login.dart` 等全部私有消费者接口。
  - 依赖私有接口的消费端页面树与旧测试：仅保留 `lib/pages/main/`、`lib/pages/webview/`、`lib/pages/login/`，首页直接提供官方 `bilibili.com` 网页入口与官方 OAuth2 登录入口。

## 6. 验证

```bash
flutter analyze --no-pub
flutter test --no-pub test/open_api --reporter compact --timeout 45s
flutter test --no-pub test/content_guard --reporter compact --timeout 45s
```

`test/open_api/` 覆盖：白名单 URL 全部放行、非 HTTPS/私有/IPv6 Zone-ID/未登记地址拒绝、已删除的高风险逆向源码不存在校验与代表性旧私有接口拒绝、拦截器在零 adapter 调用下拒绝、HMAC 签名确定性与必需 header、`AccountManager` 隔离与静默日志脱敏、第三方 AI 客户端防 SSRF/重定向、WebView URL 构造与不安全输入拒绝、回退卡片渲染。
