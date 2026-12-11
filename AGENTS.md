# PROJECT KNOWLEDGE BASE

**Branch:** `open` (Bilibili Open Platform + official WebView shell)

## OVERVIEW

PiliPlusX (`open` branch) is a Flutter-based client targeting Android/iOS/Windows/macOS/Linux that strictly uses **Bilibili Open Platform APIs** (`https://open.bilibili.com/doc`) and falls back to official `bilibili.com` pages via the in-app `/webview` shell. UI is in Simplified Chinese; code imports `package:PiliPlus/...`.

See `docs/OPEN_API_BRANCH.md` for the OpenAPI allowlist, OAuth2 configuration, and WebView fallback design.

## MATERIAL_UI ARCHITECTURE (IMPORTANT)

The app does **not** use `package:flutter/material.dart` / `package:flutter/cupertino.dart`. All UI imports the **standalone packages**:

- `package:material_ui/material_ui.dart` — Material widgets/theme
- `package:cupertino_ui/cupertino_ui.dart` — Cupertino widgets (mostly `text_field/` mirrors)

`main.dart` registers localization delegates from **material_ui** + **cupertino_ui** (+ SDK `flutter_localizations` only for `GlobalWidgetsLocalizations`). Importing SDK `flutter/material.dart` / `flutter/cupertino.dart` causes runtime `MaterialLocalizations` null failures. Treat `flutter/material.dart` and `flutter/cupertino.dart` as banned imports.

## STRUCTURE

```
lib/
├── pages/            # OpenAPI + WebView shell pages (main/, login/, webview/)
├── http/             # Dio layer, OpenApiPolicy allowlist, OpenApiEnforcementInterceptor, OpenBilibiliClient
├── router/           # Central GetPage registry (app_pages.dart)
├── common/           # Shared widgets + patched Flutter SDK framework mirrors
├── models/           # Core models + Hive adapters + .g.dart output
├── models_new/       # Domain JSON models
├── services/         # GetX background services (account_service, content_guard, logger)
├── utils/            # Storage (Hive), accounts, platform, extensions, WebView fallback helpers
└── scripts/          # build.ps1 and patch.ps1 (patches Flutter SDK + material_ui in CI)
```

## CONVENTIONS

- **OpenAPI & WebView Policy**: Only call documented Bilibili Open Platform endpoints allowed by `lib/http/open_api_policy.dart`. All undocumented or web-only flows must fall back to official `bilibili.com` pages via `/webview`. Never add private/undocumented endpoints, reverse-engineered signing, private gRPC/protobuf, or spoofed client headers.
- **Imports**: `package:PiliPlus/...` only (`always_use_package_imports` lint). UI code imports `package:material_ui/material_ui.dart` (+ `cupertino_ui`); **never** `package:flutter/material.dart` / `package:flutter/cupertino.dart`.
- **State**: GetX via forked `get` (`bggRGjQaUbCoE/getx`, ref `dev`). `GetBuilder` + `Obx`. No `Bindings`.
- **Storage**: Hive (`hive_ce`) via `GStorage` and `Pref`. Never touch Hive boxes directly from pages.
- **HTTP**: `Request()` singleton (`lib/http/init.dart`) enforces `OpenApiEnforcementInterceptor` first and disables redirects. Third-party AI clients must call `OpenApiPolicy.hardenThirdPartyDio(dio)`.
- **Models**: Data carriers only (`fromJson`/`toJson`). No business logic, HTTP, or view code.
- **Formatting**: `dart format`; `trailing_commas: preserve`.
- **Commits**: messages in **English**, conventional style (`fix:`, `feat:`, `chore:`).

## ANTI-PATTERNS

- **NEVER** import `flutter/material.dart` / `flutter/cupertino.dart`.
- **NEVER** edit `*.g.dart` or `lib/utils/android/bindings.g.dart` by hand — generated code.
- **NEVER** use `Bindings`.
- **NEVER** refactor/restyle/rename patched `lib/common/widgets/flutter/` files — they mirror SDK source.
- **NEVER** bypass `OpenApiEnforcementInterceptor` or `OpenApiPolicy.hardenThirdPartyDio` for external HTTP calls.
- **NEVER** add release metadata logic in app code — read version/build info only via `lib/build_config.dart` (`BuildConfig`).
- **NEVER** use `print()` — `avoid_print` enforced by linter.
- **NEVER** commit or log secrets, tokens, or API keys.

## COMMANDS

```bash
# Dev (requires Flutter 3.47.9 per .fvmrc / pubspec.yaml)
flutter run
# Analyze
flutter analyze --no-pub
# Test all
flutter test --no-pub --reporter compact --timeout 45s
# Format
dart format .
```
