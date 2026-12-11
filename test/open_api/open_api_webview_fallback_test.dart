import 'package:PiliPlus/common/widgets/loading_widget/http_error.dart';
import 'package:PiliPlus/common/widgets/selection_text.dart';
import 'package:PiliPlus/http/open_api_policy.dart';
import 'package:PiliPlus/pages/webview/view.dart';
import 'package:PiliPlus/utils/open_api_webview_fallback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const safeVideo = 'BV1xx411c7mD';

  group('safe URL construction', () {
    test('video uses www.bilibili.com/video', () {
      final uri = OpenApiWebviewFallback.video(safeVideo);
      expect(uri.scheme, 'https');
      expect(uri.host, 'www.bilibili.com');
      expect(uri.path, '/video/$safeVideo');
    });

    test('space, live room, dynamics use documented official hosts', () {
      final space = OpenApiWebviewFallback.space(12345);
      expect(space.host, 'space.bilibili.com');
      expect(space.path, '/12345');

      final live = OpenApiWebviewFallback.liveRoom(98765);
      expect(live.host, 'live.bilibili.com');
      expect(live.path, '/98765');

      final dyn = OpenApiWebviewFallback.dynamics(12345);
      expect(dyn.host, 'space.bilibili.com');
      expect(dyn.path, '/12345/dynamic');
    });

    test('search encodes the keyword as a query parameter', () {
      final uri = OpenApiWebviewFallback.search('flutter & dart');
      expect(uri.host, 'search.bilibili.com');
      expect(uri.path, '/all');
      expect(uri.queryParameters['keyword'], 'flutter & dart');
    });

    test('article and bangumi map ids into official pages', () {
      expect(
        OpenApiWebviewFallback.article(42).path,
        '/read/cv42',
      );
      expect(
        OpenApiWebviewFallback.bangumi(7).path,
        '/bangumi/play/ep7',
      );
    });
  });

  group('unsafe input rejection', () {
    test('invalid bvid characters are rejected', () {
      for (final bad in [
        'BV1xx411c7mD/../secret',
        'BV1@evil.com',
        'BV1xx411c7mD?x=1',
        'https://evil.com',
        '   ',
      ]) {
        expect(
          () => OpenApiWebviewFallback.video(bad),
          throwsArgumentError,
          reason: bad,
        );
      }
    });

    test('non-positive numeric ids are rejected', () {
      for (final bad in [0, -1]) {
        expect(
          () => OpenApiWebviewFallback.space(bad),
          throwsArgumentError,
        );
        expect(
          () => OpenApiWebviewFallback.liveRoom(bad),
          throwsArgumentError,
        );
      }
    });

    test('official() rejects non-official hosts and non-HTTPS schemes', () {
      for (final bad in [
        'http://www.bilibili.com/video/BV1xx411c7mD',
        'https://evil.example.com/video/BV1xx411c7mD',
        'https://bilibili.com.evil.example.com/',
        'javascript:alert(1)',
        'https://www.bilibili.com@evil.example.com/',
      ]) {
        expect(
          () => OpenApiWebviewFallback.official(bad),
          throwsArgumentError,
          reason: bad,
        );
      }
    });

    test('official() accepts a documented official page', () {
      final uri = OpenApiWebviewFallback.official(
        'https://www.bilibili.com/video/BV1xx411c7mD',
      );
      expect(uri.host, 'www.bilibili.com');
      expect(OpenApiWebviewFallback.isOfficialWebUri(uri), isTrue);
    });

    test('isOfficialWebUri rejects non-443 ports and user-info', () {
      expect(
        OpenApiWebviewFallback.isOfficialWebUri(
          Uri.parse('https://www.bilibili.com:8443/x'),
        ),
        isFalse,
      );
      expect(
        OpenApiWebviewFallback.isOfficialWebUri(
          Uri.parse('https://user:pw@www.bilibili.com/x'),
        ),
        isFalse,
      );
    });
  });

  group('WebviewPage.isAllowedWebUri', () {
    test('allows explicit official web, OAuth2, and Open Platform hosts', () {
      for (final raw in [
        'https://www.bilibili.com/video/BV1xx411c7mD',
        'https://bilibili.com/',
        'https://m.bilibili.com/video/BV1xx411c7mD',
        'https://passport.bilibili.com/register/pc_oauth2.html',
        'https://m.passport.bilibili.com/register/pc_oauth2.html',
        'https://open.bilibili.com/doc/4/0c532c6a-e6fb-0aff-8021-905ae2409095',
        'https://openhome.bilibili.com/',
        'https://member.bilibili.com/',
        'https://account.bilibili.com/',
        'https://t.bilibili.com/',
        'https://message.bilibili.com/',
        'https://mall.bilibili.com/',
        'https://WWW.BILIBILI.COM/video/BV1xx411c7mD',
        'https://OPEN.BILIBILI.COM/doc',
      ]) {
        expect(
          WebviewPage.isAllowedWebUri(Uri.parse(raw)),
          isTrue,
          reason: raw,
        );
      }
    });

    test('rejects private API subdomains, malformed hosts, ports, userinfo, and http', () {
      for (final raw in [
        'https://api.bilibili.com/x/web-interface/view',
        'https://app.bilibili.com/x/v2/feed/index',
        'https://api.live.bilibili.com/room/v1/Room/get_info',
        'https://.bilibili.com/',
        'https://evil.bilibili.com/',
        'https://bilibili.com.evil.example.com/',
        'http://www.bilibili.com/',
        'http://open.bilibili.com/doc',
        'https://open.bilibili.com:8443/doc',
        'https://user:pw@open.bilibili.com/doc',
        'javascript:alert(1)',
      ]) {
        expect(
          WebviewPage.isAllowedWebUri(Uri.parse(raw)),
          isFalse,
          reason: raw,
        );
      }
    });
  });

  group('OpenApiWebviewFallbackCard', () {
    Widget host(Widget child) => MaterialApp(home: Scaffold(body: child));

    testWidgets('renders the explanation, security label and fallback button', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          OpenApiWebviewFallbackCard(
            message: '该接口未在 open.bilibili.com 中登记',
            targetUri: OpenApiWebviewFallback.video(safeVideo),
          ),
        ),
      );

      expect(find.text('Open API 安全模式'), findsOneWidget);
      expect(find.text('该接口未在 open.bilibili.com 中登记'), findsOneWidget);
      expect(find.text('在官方网页中打开'), findsOneWidget);
      expect(find.byIcon(Icons.shield_outlined), findsOneWidget);
    });

    testWidgets('hides the button when no target URL is given', (tester) async {
      await tester.pumpWidget(
        host(
          const OpenApiWebviewFallbackCard(
            message: '不支持的功能',
          ),
        ),
      );
      expect(find.text('Open API 安全模式'), findsOneWidget);
      expect(find.byType(FilledButton), findsNothing);
    });

    testWidgets('compact mode renders a card with the default message', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          const OpenApiWebviewFallbackCard(
            compact: true,
            targetUri: null,
          ),
        ),
      );
      expect(
        find.text('此功能依赖未公开的 Bilibili 接口，已在本分支禁用。'),
        findsOneWidget,
      );
    });

    testWidgets('tap navigates to the /webview route with the official URL', (
      tester,
    ) async {
      final navigatedUrls = <String>[];
      final target = OpenApiWebviewFallback.video(safeVideo);
      await tester.pumpWidget(
        GetMaterialApp(
          home: Scaffold(
            body: OpenApiWebviewFallbackCard(
              message: 'blocked',
              targetUri: target,
              buttonText: '打开官方页面',
            ),
          ),
          getPages: [
            GetPage(
              name: '/webview',
              page: () => const _StubWebview(),
              binding: _RecordingBinding(navigatedUrls),
            ),
          ],
        ),
      );

      await tester.tap(find.text('打开官方页面'));
      await tester.pumpAndSettle();

      expect(find.byType(_StubWebview), findsOneWidget);
      expect(navigatedUrls.single, target.toString());
    });

    testWidgets('HttpError renders the fallback card with a default target', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HttpError(
              isSliver: false,
              errMsg: OpenApiBlockedException(
                Uri.parse('https://api.bilibili.com/x/web-interface/popular'),
              ).userMessage,
            ),
          ),
        ),
      );

      expect(find.byType(OpenApiWebviewFallbackCard), findsOneWidget);
      expect(find.text('在官方网页中打开'), findsOneWidget);
      expect(
        OpenApiWebviewFallback.homePage.toString(),
        'https://www.bilibili.com/',
      );
      // The blocked message must appear once, inside the fallback card — not
      // duplicated in a separate SelectionText.
      expect(
        find.text(
          OpenApiBlockedException(
            Uri.parse('https://api.bilibili.com/x/web-interface/popular'),
          ).userMessage,
        ),
        findsOneWidget,
      );
      expect(find.byType(SelectionText), findsOneWidget);
    });

    testWidgets('HttpError recognises an open-api-blocked message', (
      tester,
    ) async {
      final blocked = OpenApiBlockedException(
        Uri.parse('https://api.bilibili.com/x/v2/reply/wbi/main'),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HttpError(isSliver: false, errMsg: blocked.userMessage),
          ),
        ),
      );
      expect(find.byType(OpenApiWebviewFallbackCard), findsOneWidget);
      expect(find.text(blocked.userMessage), findsOneWidget);
    });
  });
}

class _StubWebview extends StatelessWidget {
  const _StubWebview();

  @override
  Widget build(BuildContext context) => const Scaffold(body: Text('webview'));
}

class _RecordingBinding extends Bindings {
  _RecordingBinding(this.urls);

  final List<String> urls;

  @override
  void dependencies() {
    final url = Get.parameters['url'];
    if (url != null) urls.add(url);
  }
}
