# PROJECT KNOWLEDGE BASE

**Updated:** 2026-11 · **Commit:** `bb5aa2f3` · **Branch:** `dev`

## OVERVIEW

PiliPlusX — Flutter-based third-party BiliBili client for Android/iOS/Windows/macOS/Linux/HarmonyOS. ~1.3k Dart files, 117 feature pages, 75 routes. UI in Simplified Chinese; code imports `package:PiliPlus/...`.

Fork of [bggRGjQaUbCoE/PiliPlus](https://github.com/bggRGjQaUbCoE/PiliPlus), synced via merge commits (`Merge remote-tracking branch 'upstream/main' into dev`). Fork-specific features: built-in web browser + JS bridge (`webview_entry/`, `common_funcs/`, `qr_scanner/`, `webview/`), custom API host (`http/api_hosts.dart`, `custom_host_interceptor.dart`), multi-account identity/risk (`utils/accounts/`), comment @-filtering (`pages/setting/pages/at_filter.dart`), image blocking via pHash (`utils/image_block_service.dart`, `setting/pages/image_block.dart`), AI summary, HarmonyOS font, report v2 dialog. Feature roadmap: `docs/TODO.md`.

## NESTED INSTRUCTION FILES

Per-directory `AGENTS.md` files exist in ~16 trees (`.github/workflows/`, `lib/pages/` + `common/`/`video/`/`setting/`, `lib/http/`, `lib/grpc/`, `lib/plugin/pl_player/`, `lib/utils/` + `accounts/`, `lib/services/`, `lib/tcp/`, `lib/common/widgets/`, `lib/models*/`, `lib/scripts/`) and load contextually when working there — follow them for directory-specific rules.

## MATERIAL_UI ARCHITECTURE (IMPORTANT)

The app does **not** use `package:flutter/material.dart` / `package:flutter/cupertino.dart`. Since the upstream Material-3 decoupling, all UI imports the **standalone packages**:

- `package:material_ui/material_ui.dart` — Material widgets/theme (~500 files)
- `package:cupertino_ui/cupertino_ui.dart` — Cupertino widgets (few files, mostly `text_field/` mirrors)

`main.dart` registers localization delegates from **material_ui** + **cupertino_ui** (+ SDK `flutter_localizations` only for `GlobalWidgetsLocalizations`). **Consequence:** any page that imports the SDK `flutter/material.dart` crashes at runtime — its widgets resolve the SDK's `MaterialLocalizations`, which is never registered → null delegates → blank page in Release. Treat `flutter/material.dart` / `flutter/cupertino.dart` as banned imports.

## STRUCTURE

```
lib/
├── pages/            # 117 feature pages (controller.dart + view.dart, no Bindings)
│   ├── common/       # Base controllers, reply/publish/search infra
│   ├── video/        # Deepest page family (46 files, 15 subdirs)
│   ├── setting/      # Flat file design, no controller.dart
│   ├── webview_entry/ etc.  # Fork pages (browser, qr scanner, common funcs)
│   └── ...
├── models_new/       # 44 domain-scoped JSON model subdirs
├── common/           # Shared widgets + patched Flutter SDK framework
│   └── widgets/flutter/  # SDK-source mirrors (material_ui era), NEVER restyle
├── models/           # Legacy models + Hive adapters + .g.dart output
├── utils/            # Storage (Hive), accounts, platform, extensions
│   └── accounts/     # Multi-account, BUVID/identity risk, cookie mgmt
├── grpc/             # Handwritten wrappers + generated protobuf
├── http/             # Dio-based API layer, dual-stack HTTP/2+1.1, custom API host
├── plugin/pl_player/ # Custom media_kit-based player subsystem
├── router/           # Single app_pages.dart (75 GetPage routes)
├── services/         # GetX background services (account, download, audio)
├── scripts/          # build.ps1 mutates pubspec; patch.ps1 patches Flutter SDK + material_ui
│   └── material/     # Patches targeting the material_ui package in pub cache
└── tcp/              # Raw WebSocket transport for live chat
```

## WHERE TO LOOK

| Task | Location | Notes |
|------|----------|-------|
| Add/modify a page | `lib/pages/<feature>/` | `controller.dart` + `view.dart`; no binding files |
| Add routes | `lib/router/app_pages.dart` | Central `GetPage` registry |
| UI widgets/theme | `lib/common/` + `material_ui` | Import `material_ui`/`cupertino_ui`, never `flutter/material` |
| Change API behavior | `lib/http/` + `init.dart` | `Request()` singleton owns Dio/interceptors; fork headers in `request_utils.dart` |
| Change storage | `lib/utils/storage_pref.dart` + `storage_key.dart` | `Pref` typed accessor over Hive (`hive_ce`) |
| Change player | `lib/plugin/pl_player/` | Custom forked `media_kit`; has its own `AGENTS.md` |
| Change accounts | `lib/utils/accounts/` | Multi-account, BUVID identity, gaia risk, cookie jar |
| Change build/release | `lib/scripts/` + `.github/workflows/` | `build.ps1` mutates pubspec; `patch.ps1` patches SDK + material_ui |
| Add a model | `lib/models_new/<domain>/` | JSON model, `fromJson`/`toJson` only |
| Add gRPC call | `lib/grpc/<domain>.dart` | Static method on wrapper; use `grpc_req.dart` |
| Shared page behavior | `lib/pages/common/` | Base controllers, reply/publish/search |

## CONVENTIONS

- **Imports**: `package:PiliPlus/...` only (`always_use_package_imports` lint). UI code imports `package:material_ui/material_ui.dart` (+ `cupertino_ui`); **never** `package:flutter/material.dart` / `package:flutter/cupertino.dart`.
- **State**: GetX via forked `get` (`bggRGjQaUbCoE/getx`, ref `dev`). `GetBuilder` + `Obx`. No `Bindings` — ever.
- **Storage**: Hive (`hive_ce`) via `GStorage`. `Pref` typed accessor. Never touch Hive boxes from pages.
- **HTTP**: Dio singleton `Request()` — dual-stack HTTP/2 + HTTP/1.1, Brotli+gzip decoding.
- **Controllers**: `XxxController` in `controller.dart`. Extend `CommonListController<R,T>` or `CommonDataController<R,T>` (`lib/pages/common/`).
- **Views**: `XxxPage` (Widget). Use `GetBuilder<XxxController>` or `Obx`.
- **Services**: `GetxService` via `Get.lazyPut` in `main()`. Audio bootstrap via `setupServiceLocator()` (plain globals).
- **Models**: Data carriers only: `fromJson`/`toJson`. No business logic, HTTP, or view code.
- **Formatting**: `dart format`; `trailing_commas: preserve` — manual control.
- **Linting**: `flutter_lints` base + custom rules; excludes `lib/grpc/bilibili/**` and `bindings.g.dart`.
- **Commits**: messages in **English**, conventional style (`fix:`, `feat:`, `chore:`).

## ANTI-PATTERNS

- **NEVER** import `flutter/material.dart` / `flutter/cupertino.dart` — runtime `MaterialLocalizations` null crash on pages using SDK widgets.
- **NEVER** edit `*.g.dart`, `*.pb.dart`, `*.pbenum.dart`, `*.pbjson.dart` — generated code.
- **NEVER** edit `lib/utils/android/bindings.g.dart` by hand — JNIGen output.
- **NEVER** use `Bindings`. Controllers wired in `main()` `Get.lazyPut`, page `initState` `Get.put()`, or controller `onInit` `Get.putOrFind()`.
- **NEVER** refactor/restyle/rename patched `lib/common/widgets/flutter/` files — they mirror SDK source (imports may use `material_ui`, but content is upstream Flutter code).
- **NEVER** bypass `Pref`/`GStorage` to touch Hive boxes from pages.
- **NEVER** route player state changes around `pl_player/controller.dart`.
- **NEVER** duplicate compression/headers/framing outside `grpc_req.dart`.
- **NEVER** hardcode gRPC URL strings — use `url.dart` constants.
- **NEVER** add release metadata logic in app code — read version/build info only via `lib/build_config.dart` (`BuildConfig`). Its `pili.*` values come from `pili_release.json` (`--dart-define-from-file`), which `build.ps1` **generates in CI**; the file is not committed.
- **NEVER** put version mutation in CI YAML — `build.ps1` is single source of truth.
- **NEVER** use `print()` — `avoid_print` enforced by linter.

## DEPENDENCIES

- Most packages from **git forks**, not pub.dev. Primary forks: `bggRGjQaUbCoE/*`, `My-Responsitories/*`.
- `get` forked from `bggRGjQaUbCoE/getx` (ref `dev`) — not stock `get`.
- `flex_seed_scheme` ^5.0.0 from pub.dev (upstream moved it back off the git fork) — theme seeding.
- `flutter_html` from `bggRGjQaUbCoE/flutter_html` (ref `dev`) — git dep, not pub.dev.
- `material_ui` ^1.0.0, `cupertino_ui` ^1.0.0, `material_new_shapes` ^1.0.0 — decoupled Material/Cupertino packages.
- `file_picker` ^12.0.0 (new API: `path.toFilePath()`, `pickFiles`).
- `dependency_overrides` is critical: 7 `media_kit*` packages overridden with **`My-Responsitories/media-kit`** fork (ref `native`, since upstream 2.1.4 — was `bggRGjQaUbCoE/media-kit` @ `version_1.2.5`); `flutter_inappwebview_android/_windows` and `cached_network_image_ce` also overridden.
- **Always check `dependency_overrides` before assuming package behavior.**

## COMMANDS

```bash
# Dev (requires Flutter 3.47.9 per .fvmrc / pubspec environment:)
flutter run
# Build runner (after model edits)
dart run build_runner build --delete-conflicting-outputs
# Test all / one file
flutter test
flutter test test/buvid_lifecycle_test.dart
# Format
dart format .
# Analyze
flutter analyze
```

## NOTES

- Flutter **3.47.9** pinned in both `.fvmrc` and `pubspec.yaml` — keep in sync. Dart SDK `>=3.13.0`.
- Fonts: custom font page (`lib/utils/font_utils.dart`, `pages/setting/pages/font_setting.dart`, route `/fontSetting`) + fork's `Pref.useSystemFont` → `HarmonyOS_Sans` fallback. `Pref.appFontWeight` returns a `FontWeight` (stored as `SettingBoxKey.appFontWeightV2`; v1 int key is migrated on read). `Pref.appFont` was removed — use `FontUtils.appFont`/`fontFamily`.
- Linux desktop webview is an **in-tree plugin** (upstream 2.1.4 follow-up): `linux/runner/plugins/linux_webview_plugin.cc` + `lib/plugin/linux_webview.dart` (`LinuxWebviewPlugin`/`LinuxWebviewController`). The `desktop_webview_window` dependency is gone — don't reintroduce it. `WebviewPage` drives the embedded controller and still uses `lib/utils/linux_cookie_manager.dart` to inject Bili cookies.
- Package pubspec name is `PiliPlus` (not `PiliPlusX`) — imports use `package:PiliPlus/...`. Fork branding lives in CI/launcher names (`PiliPlusX`, `com.Wodlie.PiliPlusX`). CI details: see `.github/workflows/AGENTS.md`.
- SDK patching is two-part (CI only, `lib/scripts/patch.ps1`): 28 `.patch` files patch the Flutter SDK in `$FLUTTER_ROOT`, and `lib/scripts/material/*.patch` (10 files) patch the **material_ui package in the pub cache** (after `flutter pub get`, under `%LOCALAPPDATA%/Pub/Cache` / `~/.pub-cache`). Keep fork's HarmonyOS font paths intact — upstream removed them.
- `ScaledWidgetsFlutterBinding` replaces `WidgetsFlutterBinding` for UI scaling.
- **`.ai/` holds every AI-agent artifact** (gitignored except `.ai/README.md` and the tracked `.ai/research/`): `.ai/reverse-output/` = IDA reverse-engineering reports against the official Bilibili APK, `.ai/probe/` = reverse-engineering workspace (APK samples, dex, jadx/apktool output, probe scripts), `.ai/sisyphus/` = AI dev plans/notepads/evidence, `.ai/code-review-2026-10-13/`, `.ai/tmp-investigation-reply2/`, `.ai/tmp/` = AI reviews and investigations. Old top-level paths map by prefix (`X/` → `.ai/X/`, `.x/` → `.ai/x/`); reports under `.ai/reverse-output/**` are frozen and still cite pre-move paths — see `.ai/README.md`.
- Sync upstream via merge (`git merge upstream/main`) then reconcile: keep fork workflows/README/version, preserve fork-only files, apply material_ui import style to any still-SDK file.
- After merging, regenerate `pubspec.lock` with the pinned SDK (`flutter pub get`) — never hand-merge it. Git deps resolve to the commits already in the pub cache (`%LOCALAPPDATA%\Pub\Cache\git\cache\<pkg>-<sha1(url)>`); if upstream's lock pins a newer commit that fork code now needs, fetch it into that cache dir before `pub get`. When local resolution isn't practical (SDK bump + new git forks), seed the lock from upstream and let CI's `flutter pub get` (in `patch.ps1`) refresh it — the committed lock may then lag one resolution, which is harmless because pub re-resolves the missing/fork-only entries at build time.
- Verify a sync with the **patched** SDK: `lib/scripts/patch.ps1 windows` (needs `GITHUB_WORKSPACE`/`FLUTTER_ROOT`, which it now asserts up front and aborts without; it only sets process-scoped `GIT_AUTHOR_*`/`GIT_COMMITTER_*` env vars, never `git config --global`, so your global git identity is left untouched) then `flutter analyze` — fork code legitimately calls patch-added SDK APIs. Compare against a pre-merge worktree baseline instead of expecting a clean report.
- Recurring conflict — device identity vs upstream API params: `lib/http/video.dart` `rcmdVideoListApp` and every endpoint whose params come from a profile (`lib/utils/accounts/app_device_profile.dart`). Params **and** identity headers must come from **one** profile, so never paste upstream's literal params next to a different profile (that mixes fingerprints). Add/point at a profile instead.
- **Profiles are account-level.** `AppDeviceProfiles.android` (domestic 9.13.0 / `mobi_app=android`) is the baseline; `androidIntl` (`android_i`) is used only by the WhatsApp verification flow. On login success `LoginPage.setAccount` binds the device actually used (`LoginAccount.deviceProfile`) **and** the platform (`LoginAccount.mobiApp`) to that account; afterwards everything reads `Account.appRequestProfile` — params (`live.dart`, `video.dart`, `member_profile/view.dart`), identity headers (`request_identity_adapter.dart`), gRPC metadata (`grpc_headers.dart`) and `buvidActive` (`http/init.dart`). `account_mgr` re-signs every app request with the key matching the request's `mobi_app`, and `AppSign.appSign` derives it from `params['mobi_app']` when no explicit appkey is passed. Don't reintroduce a global profile constant for account-scoped requests, and don't hardcode `mobi_app`/`build`/`statistics` literals next to them.
- **Root replies never override the account platform to HD.** Cookie, app access-token validity and tourist status are resolved by `AccountService` at startup / account-switch / relogin / import lifecycle events, through the ordinary `Request`, retry and HK pipeline. Token validation must isolate cookies (otherwise a valid cookie hides an expired token). Comment pages only read the published health: a formal account with a valid token uses gRPC with the account's own profile; missing, invalid, tourist, checking or unknown states use REST `/x/v2/reply/main`. Never start validation from comment fetch/refresh/load-more, never bind validation to one account and send with another, and never mix the gRPC cursor with the REST offset — a transport change restarts from page one. Auth probes must not log tokens, cookies or key-bearing URLs, and must not delete stored accounts or credentials on failure.
- **Comment self-check is a seek, not a scan (2026-10).** `lib/utils/reply_utils.dart` locates a reply with one anchored query — gRPC `MainListReq.seek_rpid` (field 7, `lib/grpc/reply.dart` `mainList(seekRpid:)`) or REST `/x/v2/reply/main?seek_rpid=` (`ReplyRest.mainListRaw(seekRpid:)`) — and judges from two views (account + anonymous). Never reintroduce paging over `/x/v2/reply/reply` to find a reply: the two identities paginate differently, so "not scanned" is indistinguishable from "hidden" and normal comments get flagged. The server **silently falls back to the first page** for an unknown rpid, so always verify `replies.first.id == expected root` (also check `upTop`) before concluding anything; a miss must stay `unknown`, never `deleted`/`shadowBan`. Appeal results are a separate axis and must not be written into the comment state.
- Reply-menu orphan part (resolved 2026-10): `lib/common/widgets/context_menu/reply_menu_helper.dart` used to be a `part of` `reply_item_grpc.dart` while that library no longer declared the `part` (the fork replaced the emote copy menu), which produced ~40 compiler errors. The orphan was deleted and the two affected widget tests were moved to `material_ui`; the analyzer now reports 0 errors. Do not restore the file unless the emote copy menu comes back.
- Pages have **no direct test coverage**; `test/` contains 48 `.dart` files with approximately 441 `test`/`testWidgets` cases covering fork-only services (identity/BUVID, pHash image blocking, reply behavior, video summary). No integration test suite.
