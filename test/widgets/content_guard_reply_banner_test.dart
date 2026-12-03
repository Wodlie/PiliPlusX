import 'dart:io';

import 'package:PiliPlus/common/widgets/text_more/rich_text_more.dart'
    show RichTextMore;
import 'package:PiliPlus/common/widgets/text_more/text_more.dart' show TextMore;
import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show Content, Member, ReplyInfo;
import 'package:PiliPlus/pages/video/reply/widgets/reply_item_grpc.dart'
    show BlockedReplyBanner, ContentGuardReplyBanner, ReplyItemGrpc;
import 'package:PiliPlus/services/content_guard/model/content_presentation.dart'
    show PresenterState;
import 'package:PiliPlus/services/content_guard/presenter/reply_presentation.dart'
    show ReplyPresentation;
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

ReplyPresentation _presentation({
  PresenterState state = PresenterState.collapsed,
  bool recoverable = true,
  Set<String> reasonCodes = const <String>{},
  String? explanation,
}) => ReplyPresentation(
  contentId: '1',
  contentVersion: '1',
  state: state,
  isPlaceholder: state.isPlaceholder,
  recoverable: recoverable,
  reasonCodes: reasonCodes,
  maskedMediaIds: const <String>{},
  generation: 1,
  explanation: explanation,
);

Widget _wrap(Widget child) =>
    MaterialApp(home: Scaffold(body: Center(child: child)));

ReplyPresentation _deemphasizedRow({required bool deemphasized}) =>
    ReplyPresentation(
      contentId: '701',
      contentVersion: '1',
      state: PresenterState.allowed,
      isPlaceholder: false,
      recoverable: false,
      reasonCodes: const <String>{},
      maskedMediaIds: const <String>{},
      generation: 1,
      isAiDeemphasized: deemphasized,
    );

ReplyInfo _reply(String message) => ReplyInfo(
  id: Int64(701),
  content: Content()..message = message,
  member: Member()..name = 'tester',
);

/// Style of the row's body text widget. [TextMore] carries the very style the
/// body is laid out with, so this reads the drawn value rather than a copy.
TextStyle _bodyStyle(WidgetTester tester) {
  final TextStyle? style = tester.widget<TextMore>(find.byType(TextMore)).style;
  expect(style, isNotNull, reason: 'the body carries no style at all');
  return style!;
}

/// The body colour, or null when the row sets none.
Color? _bodyColor(WidgetTester tester) => _bodyStyle(tester).color;

/// Plain text of the row's body, read off the rendered [RichTextMore].
String _bodyText(WidgetTester tester) =>
    tester.widget<RichTextMore>(find.byType(RichTextMore)).text.toPlainText();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ReplyItemGrpc reads Pref-backed statics (reply length, word-regex, the
  // blocked-banner switch, decorations), so the storage layer has to be real
  // here — same setup as blocked_reply_banner_test.dart.
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_guard_row_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('ReplyItemGrpc – AI de-emphasis is a colour, nothing else', () {
    testWidgets('deemphasized body is drawn at 0.6, a normal body is not', (
      tester,
    ) async {
      const String message = 'a plain comment body';

      // The normal row: no colour is set, so the body keeps the default one.
      await tester.pumpWidget(
        _wrap(
          ReplyItemGrpc(
            replyItem: _reply(message),
            replyLevel: 0,
            contentGuardPresentation: _deemphasizedRow(deemphasized: false),
          ),
        ),
      );
      await tester.pump();

      final TextStyle normal = _bodyStyle(tester);
      expect(_bodyColor(tester), isNull);

      // The de-emphasised row: the same row, one step quieter.
      await tester.pumpWidget(
        _wrap(
          ReplyItemGrpc(
            replyItem: _reply(message),
            replyLevel: 0,
            contentGuardPresentation: _deemphasizedRow(deemphasized: true),
          ),
        ),
      );
      await tester.pump();

      final TextStyle quiet = _bodyStyle(tester);
      final Color? quietColor = _bodyColor(tester);
      expect(quietColor, isNotNull);
      expect(quietColor!.a, closeTo(0.6, 0.001));
      // Only the colour moved: the row keeps the same metrics, so the slot it
      // occupies does not change height.
      expect(quiet.height, normal.height);
      expect(quiet.fontSize, normal.fontSize);
      expect(quiet.height, 1.75);
      expect(quiet.fontSize, 14.0);
    });

    testWidgets('deemphasized row still shows its text and stays long-pressable', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          ReplyItemGrpc(
            replyItem: _reply('a plain comment body'),
            replyLevel: 0,
            contentGuardPresentation: _deemphasizedRow(deemphasized: true),
          ),
        ),
      );
      await tester.pump();

      // The text is still rendered in full: de-emphasis is not a placeholder.
      expect(_bodyText(tester), contains('a plain comment body'));
      expect(find.byType(ContentGuardReplyBanner), findsNothing);
      expect(find.text('长按查看'), findsNothing);

      // The row's gesture surface is unchanged: it is still wrapped in the same
      // InkWell, carrying the long-press that opens the action panel — the
      // de-emphasis does not replace, wrap or remove it.
      final Finder inkWell = find
          .ancestor(of: find.byType(TextMore), matching: find.byType(InkWell))
          .first;
      final InkWell surface = tester.widget<InkWell>(inkWell);
      expect(surface.onLongPress, isNotNull);
      expect(surface.onTap, isNotNull);
    });
  });

  group('ContentGuardReplyBanner', () {
    testWidgets('banner_has_no_tap_expand', (tester) async {
      int reveals = 0;
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(),
            onReveal: () => reveals++,
          ),
        ),
      );

      expect(find.text('查看评论'), findsNothing);
      expect(reveals, 0);

      await tester.tap(find.byType(ContentGuardReplyBanner));
      await tester.pump();

      expect(reveals, 0);
    });

    testWidgets('banner_offers_long_press_hint_only_when_actionable', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(),
            onReveal: () {},
          ),
        ),
      );
      expect(find.text('长按查看'), findsOneWidget);

      // Not liftable: the hint would name a gesture that does nothing.
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(recoverable: false),
            onReveal: () {},
          ),
        ),
      );
      expect(find.text('长按查看'), findsNothing);

      // Not a placeholder state either: no body is withheld to reveal.
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(state: PresenterState.allowed),
            onReveal: () {},
          ),
        ),
      );
      expect(find.text('长按查看'), findsNothing);
    });

    testWidgets('long_press_calls_on_reveal', (tester) async {
      int reveals = 0;
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(),
            onReveal: () => reveals++,
          ),
        ),
      );

      await tester.longPress(find.byType(ContentGuardReplyBanner));

      expect(reveals, 1);
    });

    testWidgets('banner_shows_concise_reason_not_machine_code', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(
              reasonCodes: const <String>{'static_reply.goods'},
            ),
            onReveal: () {},
          ),
        ),
      );

      expect(find.textContaining('带货评论'), findsOneWidget);
      expect(find.textContaining('static_reply'), findsNothing);
      expect(find.text('此评论已被折叠（带货评论）'), findsOneWidget);
    });

    testWidgets('banner_hides_reason_when_unmapped', (tester) async {
      const explanation = 'regex: /^带货/ matched';
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(
              state: PresenterState.hidden,
              reasonCodes: const <String>{'static_reply.owner_inactive'},
              explanation: explanation,
            ),
            onReveal: () {},
          ),
        ),
      );
      expect(find.text('此评论已被屏蔽'), findsOneWidget);
      expect(find.textContaining('regex'), findsNothing);
      expect(find.textContaining('owner_inactive'), findsNothing);

      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(explanation: explanation),
            onReveal: () {},
          ),
        ),
      );
      expect(find.text('此评论已被折叠'), findsOneWidget);
      expect(find.textContaining('regex'), findsNothing);
    });
  });

  group('BlockedReplyBanner', () {
    testWidgets('legacy_blocked_banner_still_works', (tester) async {
      int reveals = 0;
      await tester.pumpWidget(
        _wrap(
          BlockedReplyBanner(
            onReveal: () => reveals++,
            replyItem: ReplyInfo(),
          ),
        ),
      );

      // No latched reason for this rpid, so the brief reason is the fallback.
      expect(find.textContaining('被屏蔽'), findsOneWidget);
      expect(find.text('长按查看'), findsOneWidget);
      expect(reveals, 0);

      await tester.longPress(find.byType(BlockedReplyBanner));

      expect(reveals, 1);
    });
  });
}
