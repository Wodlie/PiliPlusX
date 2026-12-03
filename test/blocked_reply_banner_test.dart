import 'dart:io';

import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show Content, Member, ReplyInfo;
import 'package:PiliPlus/grpc/reply.dart';
import 'package:PiliPlus/pages/video/reply/widgets/reply_item_grpc.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // checkBlockReason reaches the reply filters through ReplyGrpc's statics,
  // whose later strategies read Pref; Pref's boxes only exist after
  // GStorage.init, so the storage layer has to be real here (same setup as
  // block_reason_test.dart).
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_banner_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
  });

  setUp(() {
    // Process-wide switches: reset them so no case inherits the previous one's
    // ban-word regex, latched verdicts or filter toggles.
    ReplyGrpc.enableFilter = false;
    ReplyGrpc.replyRegExp = RegExp('', caseSensitive: false);
    ReplyGrpc.antiGoodsReply = false;
    ReplyGrpc.minLevelForReply = 0;
    ReplyGrpc.showBlockedReplyBanner = true;
    ReplyGrpc.clearBlockedReasons();
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('BlockedReplyBanner rendering', () {
    // The reveal is a long press only: a tap while scrolling must not open a
    // withheld row, so there is no '查看评论' link to find any more.
    testWidgets('shows blocked text and long-press hint', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BlockedReplyBanner(
              onReveal: _noop,
              replyItem: ReplyInfo(),
            ),
          ),
        ),
      );

      expect(find.textContaining('此评论已被屏蔽'), findsOneWidget);
      expect(find.text('查看评论'), findsNothing);
      expect(find.text('长按查看'), findsOneWidget);
      expect(find.byIcon(Icons.block_outlined), findsOneWidget);
    });

    testWidgets('calls onReveal when the banner is long-pressed', (
      tester,
    ) async {
      bool revealed = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BlockedReplyBanner(
              onReveal: () => revealed = true,
              replyItem: ReplyInfo(),
            ),
          ),
        ),
      );

      expect(revealed, isFalse);

      // A tap is not a reveal.
      await tester.tap(find.byType(BlockedReplyBanner));
      await tester.pump();
      expect(revealed, isFalse);

      await tester.longPress(find.byType(BlockedReplyBanner));
      expect(revealed, isTrue);
    });
  });

  // The sub-reply preview in ReplyItemGrpc.replyItemRow keeps only
  //   replies.where((r) => !ReplyGrpc.isClientBlocked(r))
  // and isClientBlocked reads the map the list pass latches from
  // checkBlockReason — so the verdict and the latch are the two halves of the
  // signal the banner depends on, and both are asserted here.
  group('BlockedReplyBanner – the signal the row filter reads', () {
    test('checkBlockReason reports the keyword hit for a banned-word reply', () {
      ReplyGrpc.enableFilter = true;
      ReplyGrpc.replyRegExp = RegExp('广告', caseSensitive: false);

      final hit = ReplyGrpc.checkBlockReason(_makeReply(message: '这是广告内容'));

      expect(hit, isNotNull);
      expect(hit, contains('关键词过滤'));
    });

    test('checkBlockReason is null for a reply without the banned word', () {
      ReplyGrpc.enableFilter = true;
      ReplyGrpc.replyRegExp = RegExp('广告', caseSensitive: false);

      expect(
        ReplyGrpc.checkBlockReason(_makeReply(message: '正常评论')),
        isNull,
      );
    });

    test('a reply is client-blocked only after the verdict is latched', () {
      final reply = _makeReply(id: 7, message: '这是广告内容');

      // The verdict alone hides nothing; the row filter reads the latch.
      expect(ReplyGrpc.isClientBlocked(reply), isFalse);

      ReplyGrpc.blockReply(reply);

      expect(ReplyGrpc.isClientBlocked(reply), isTrue);
      expect(ReplyGrpc.getBriefBlockReason(reply), isNotEmpty);
    });
  });
}

void _noop() {}

ReplyInfo _makeReply({int id = 1, String message = ''}) => ReplyInfo(
  id: Int64(id),
  content: Content()..message = message,
  member: Member()..level = Int64(6),
);
