import 'dart:async';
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

Widget _wrap(Widget child) => MaterialApp(
  home: Scaffold(body: Center(child: child)),
);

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

  tearDownAll(() {
    // A widget test's Hive writes run in its fake-async zone; the close future
    // inherits that zone and can never resume here, which is the permanent
    // hang this file used to end on. Start the close, let it finish in the
    // background, and delete the temporary box directory only after it has.
    unawaited(
      GStorage.close()
          .then((_) async {
            if (tempDir.existsSync()) {
              await tempDir.delete(recursive: true);
            }
          })
          .catchError((Object _) {}),
    );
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

    testWidgets(
      'deemphasized row still shows its text and stays long-pressable',
      (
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
      },
    );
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

  group('ContentGuardReplyBanner – reason labels for every coded cause', () {
    /// The one message line the banner draws for [reasonCodes], read off the
    /// rendered [Text] rather than a finder so a wrong label cannot pass by
    /// sharing a prefix with the expected one.
    Future<String> bannerText(
      WidgetTester tester,
      Set<String> reasonCodes, {
      PresenterState state = PresenterState.collapsed,
      String? explanation,
    }) async {
      await tester.pumpWidget(
        _wrap(
          ContentGuardReplyBanner(
            presentation: _presentation(
              state: state,
              reasonCodes: reasonCodes,
              explanation: explanation,
            ),
            onReveal: () {},
          ),
        ),
      );
      final Text message = tester.widget<Text>(
        find
            .descendant(
              of: find.byType(ContentGuardReplyBanner),
              matching: find.byType(Text),
            )
            .first,
      );
      return message.data ?? '';
    }

    testWidgets('static_category_keeps_its_own_label', (tester) async {
      expect(
        await bannerText(tester, const <String>{'static_reply.goods'}),
        '此评论已被折叠（带货评论）',
      );
    });

    testWidgets('ai_verdict_and_user_rule_each_get_their_own_label', (
      tester,
    ) async {
      expect(
        await bannerText(tester, const <String>{'ai_reply.block'}),
        '此评论已被折叠（AI 判定）',
      );
      expect(
        await bannerText(tester, const <String>{'user_rule'}),
        '此评论已被折叠（命中自定义规则）',
      );
    });

    testWidgets('user_rule_outranks_the_ai_verdict_whatever_the_order', (
      tester,
    ) async {
      // The same facts written in both insertion orders: a set is not ordered,
      // so the answer must not depend on which entry happened to come first.
      expect(
        await bannerText(tester, const <String>{'ai_reply.block', 'user_rule'}),
        '此评论已被折叠（命中自定义规则）',
      );
      expect(
        await bannerText(tester, const <String>{'user_rule', 'ai_reply.block'}),
        '此评论已被折叠（命中自定义规则）',
      );
    });

    testWidgets('static_filter_outranks_user_rule_and_ai_verdict', (
      tester,
    ) async {
      expect(
        await bannerText(tester, const <String>{
          'ai_reply.block',
          'static_reply.keyword',
        }),
        '此评论已被折叠（关键词过滤）',
      );
      expect(
        await bannerText(tester, const <String>{
          'ai_reply.block',
          'static_reply.keyword',
          'user_rule',
        }),
        '此评论已被折叠（关键词过滤）',
      );
      // One layer down: with no static cause the user rule is the reason.
      expect(
        await bannerText(tester, const <String>{'rule.hide:x', 'user_rule'}),
        '此评论已被折叠（命中自定义规则）',
      );
    });

    testWidgets('unknown_code_falls_back_to_the_generic_word', (tester) async {
      // A decision code is a machine code, not a reason for this banner.
      expect(
        await bannerText(tester, const <String>{'decision.allowed'}),
        '此评论已被折叠',
      );
      expect(
        await bannerText(
          tester,
          const <String>{'decision.allowed', 'ai_reply.blocked'},
          state: PresenterState.hidden,
        ),
        '此评论已被屏蔽',
      );
    });

    testWidgets('empty_reason_set_falls_back_to_the_generic_word', (
      tester,
    ) async {
      expect(await bannerText(tester, const <String>{}), '此评论已被折叠');
      expect(
        await bannerText(
          tester,
          const <String>{},
          state: PresenterState.hidden,
        ),
        '此评论已被屏蔽',
      );
    });

    testWidgets('banner_never_draws_the_explanation_or_the_comment_text', (
      tester,
    ) async {
      // The explanation field is where a rule's pattern or a model's wording
      // could leak from; every label is a constant, so none of it is drawn.
      const String explanation = '命中规则「转发抽奖」 / 评测原文：这个博主又在恰饭';
      final String withRule = await bannerText(
        tester,
        const <String>{'user_rule'},
        explanation: explanation,
      );
      expect(withRule, '此评论已被折叠（命中自定义规则）');
      expect(withRule, isNot(contains('转发抽奖')));
      expect(withRule, isNot(contains('恰饭')));

      final String withAi = await bannerText(
        tester,
        const <String>{'ai_reply.block'},
        explanation: explanation,
      );
      expect(withAi, '此评论已被折叠（AI 判定）');
      expect(withAi, isNot(contains('转发抽奖')));
      expect(withAi, isNot(contains('恰饭')));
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
