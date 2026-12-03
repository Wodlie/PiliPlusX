import 'dart:io';

import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart';
import 'package:PiliPlus/grpc/reply.dart';
import 'package:PiliPlus/services/content_guard/model/block_reason_hit.dart';
import 'package:PiliPlus/services/content_guard/source/static_reply_source.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_static_hits_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
  });

  setUp(() async {
    ReplyGrpc.enableFilter = false;
    ReplyGrpc.replyRegExp = RegExp('', caseSensitive: false);
    ReplyGrpc.antiGoodsReply = false;
    ReplyGrpc.minLevelForReply = 0;
    await GStorage.setting.put(SettingBoxKey.enableAtFilter, false);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterPureAt, false);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterBodyLength, false);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterAtCount, false);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterLikeExempt, false);
  });

  tearDown(() async {
    await GStorage.setting.put(SettingBoxKey.enableAtFilter, false);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterPureAt, false);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterBodyLength, false);
    await GStorage.setting.put(SettingBoxKey.atFilterBodyLengthThreshold, 10);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterAtCount, false);
    await GStorage.setting.put(SettingBoxKey.atFilterAtCountThreshold, 5);
    await GStorage.setting.put(SettingBoxKey.enableAtFilterLikeExempt, false);
    await GStorage.setting.put(SettingBoxKey.atFilterLikeExemptThreshold, 50);
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('collectBlockReasonHits – order and legacy text', () {
    test('yields every fired rule in evaluation order', () {
      ReplyGrpc.enableFilter = true;
      ReplyGrpc.replyRegExp = RegExp('广告', caseSensitive: false);
      ReplyGrpc.antiGoodsReply = true;
      ReplyGrpc.minLevelForReply = 4;

      final reply = _makeReply(
        message: '这是广告 https://gaoneng.bilibili.com/tetris/1',
        level: 2,
      );

      final hits = ReplyGrpc.collectBlockReasonHits(reply).toList();
      expect(
        hits.map((hit) => hit.kind),
        equals([
          BlockReasonKind.keyword,
          BlockReasonKind.goods,
          BlockReasonKind.level,
        ]),
      );
      expect(
        hits.map((hit) => hit.legacyText),
        equals([
          '关键词过滤：命中 ${ReplyGrpc.replyRegExp}',
          '带货评论',
          '用户等级不足：Lv2 < Lv4',
        ]),
      );
    });

    test('keyword + goods yields two hits instead of one', () {
      ReplyGrpc.enableFilter = true;
      ReplyGrpc.replyRegExp = RegExp('广告', caseSensitive: false);
      ReplyGrpc.antiGoodsReply = true;

      final reply = _makeReply(
        message: '这是广告 https://gaoneng.bilibili.com/tetris/1',
      );

      final hits = ReplyGrpc.collectBlockReasonHits(reply).toList();
      expect(hits, hasLength(2));
      expect(
        hits.map((hit) => hit.kind),
        equals([BlockReasonKind.keyword, BlockReasonKind.goods]),
      );
    });
  });

  group('collectBlockReasonHits – laziness', () {
    test('firstOrNull stops the generator after one element', () {
      var yielded = 0;
      final Iterable<int> counting = (() sync* {
        for (var i = 0; i < 3; i++) {
          yielded++;
          yield i;
        }
      })();

      expect(counting.firstOrNull, equals(0));
      expect(yielded, equals(1));
      expect(counting.toList(), equals([0, 1, 2]));
      expect(yielded, equals(4));
    });

    test('the shell answers with the first hit and never the goods one', () {
      ReplyGrpc.enableFilter = true;
      ReplyGrpc.replyRegExp = RegExp('广告', caseSensitive: false);
      ReplyGrpc.antiGoodsReply = true;

      final reply = _makeReply(
        message: '这是广告 https://gaoneng.bilibili.com/tetris/1',
      );

      expect(
        ReplyGrpc.checkBlockReason(reply),
        equals('关键词过滤：命中 ${ReplyGrpc.replyRegExp}'),
      );
      expect(
        ReplyGrpc.collectBlockReasonHits(reply).map((hit) => hit.kind),
        equals([BlockReasonKind.keyword, BlockReasonKind.goods]),
      );
    });

    test('no hit is the stock null verdict', () {
      expect(ReplyGrpc.collectBlockReasonHits(_makeReply()), isEmpty);
      expect(ReplyGrpc.checkBlockReason(_makeReply()), isNull);
    });
  });

  group('checkBlockReason – compatibility shell', () {
    test('reply.dart re-exports the same hit declarations', () {
      // Compile-time proof: the generator is declared against the grpc-side
      // resolution of the type while this file names the model-layer one. The
      // assignment only type-checks when both resolve to one declaration.
      final reply = _makeReply(message: '广告');
      ReplyGrpc.enableFilter = true;
      ReplyGrpc.replyRegExp = RegExp('广告', caseSensitive: false);

      final BlockReasonHit hit = ReplyGrpc.collectBlockReasonHits(reply).first;
      expect(hit.kind, equals(BlockReasonKind.keyword));
    });

    test('is a single delegation with no verdict logic left', () {
      final source = File('lib/grpc/reply.dart').readAsStringSync();
      final shell = _blockOf(source, 'static String? checkBlockReason');

      expect(
        shell,
        contains('collectBlockReasonHits(reply).firstOrNull?.legacyText'),
      );
      expect(shell, isNot(contains('toList')));
      expect(shell, isNot(contains('if (')));
      expect(shell, isNot(contains('带货评论')));
      expect(shell, isNot(contains('黑名单用户')));
    });
  });

  group('StaticReplySnapshot.fromHits', () {
    test('maps seven kinds onto five reasons', () {
      final snapshot = StaticReplySnapshot.fromHits(
        commentId: '1',
        authorUid: null,
        contentVersion: 'v1',
        requestScopeId: '100',
        hits: [
          for (final kind in BlockReasonKind.values)
            BlockReasonHit(kind, 'legacy-${kind.name}'),
        ],
      );

      expect(snapshot.verdict, equals(StaticReplyVerdict.blocked));
      expect(
        snapshot.reasons,
        equals({
          StaticReplyReason.keyword,
          StaticReplyReason.goods,
          StaticReplyReason.level,
          StaticReplyReason.mentionQuality,
          StaticReplyReason.blacklist,
        }),
      );
    });

    test('a keyword + goods comment carries both reasons', () {
      ReplyGrpc.enableFilter = true;
      ReplyGrpc.replyRegExp = RegExp('广告', caseSensitive: false);
      ReplyGrpc.antiGoodsReply = true;

      final reply = _makeReply(
        message: '这是广告 https://gaoneng.bilibili.com/tetris/1',
      );

      final snapshot = StaticReplySnapshot.fromHits(
        commentId: '1',
        authorUid: null,
        contentVersion: 'v1',
        requestScopeId: '100',
        hits: ReplyGrpc.collectBlockReasonHits(reply),
      );

      expect(snapshot.verdict, equals(StaticReplyVerdict.blocked));
      expect(
        snapshot.reasons,
        equals({StaticReplyReason.keyword, StaticReplyReason.goods}),
      );
    });

    test('collapses the three @ sub-rules into mentionQuality', () {
      final snapshot = StaticReplySnapshot.fromHits(
        commentId: '1',
        authorUid: null,
        contentVersion: 'v1',
        requestScopeId: '100',
        hits: const [
          BlockReasonHit(BlockReasonKind.mentionPureAt, 'a'),
          BlockReasonHit(BlockReasonKind.mentionTooManyAt, 'b'),
          BlockReasonHit(BlockReasonKind.mentionBodyTooShort, 'c'),
        ],
      );

      expect(snapshot.reasons, equals({StaticReplyReason.mentionQuality}));
    });

    test('no hit is clear with an empty reason set', () {
      final snapshot = StaticReplySnapshot.fromHits(
        commentId: '1',
        authorUid: null,
        contentVersion: 'v1',
        requestScopeId: '100',
        hits: const [],
      );

      expect(snapshot.verdict, equals(StaticReplyVerdict.clear));
      expect(snapshot.reasons, isEmpty);
    });

    test('reasons are unmodifiable and shared by every operator read', () {
      final snapshot = StaticReplySnapshot.fromHits(
        commentId: '1',
        authorUid: null,
        contentVersion: 'v1',
        requestScopeId: '100',
        hits: const [BlockReasonHit(BlockReasonKind.goods, '带货评论')],
      );

      expect(
        () => snapshot.reasons.add(StaticReplyReason.keyword),
        throwsUnsupportedError,
      );
    });

    test('verdict must agree with the reason set', () {
      expect(
        () => StaticReplySnapshot(
          commentId: '1',
          authorUid: null,
          contentVersion: 'v1',
          requestScopeId: '100',
          verdict: StaticReplyVerdict.blocked,
          reasons: const <StaticReplyReason>{},
        ),
        throwsArgumentError,
      );
      expect(
        () => StaticReplySnapshot(
          commentId: '1',
          authorUid: null,
          contentVersion: 'v1',
          requestScopeId: '100',
          verdict: StaticReplyVerdict.clear,
          reasons: const {StaticReplyReason.goods},
        ),
        throwsArgumentError,
      );
    });
  });

  group('static reply source – purity', () {
    test('imports only the content-guard layer and no reverse parsing', () {
      final source = File(
        'lib/services/content_guard/source/static_reply_source.dart',
      ).readAsStringSync();
      final imports = RegExp(
        r"^import '([^']+)';",
        multiLine: true,
      ).allMatches(source).map((match) => match.group(1)!).toList();

      expect(imports, isNotEmpty);
      for (final uri in imports) {
        expect(
          uri,
          startsWith('package:PiliPlus/services/content_guard/'),
          reason: uri,
        );
      }
      expect(source, isNot(contains('grpc/')));
      expect(source, isNot(contains('dart:ui')));
      expect(source, isNot(contains('package:flutter')));
      expect(source, isNot(contains('package:get')));
      expect(source, isNot(contains('package:material_ui')));

      expect(source, isNot(contains('fromLegacyReason')));
      expect(source, isNot(contains('safeReasonLabel')));
      expect(source, isNot(contains('safeLabel：')));
    });
  });
}

ReplyInfo _makeReply({String message = '', int level = 6}) {
  final content = Content()..message = message;
  return ReplyInfo(
    id: Int64(1),
    content: content,
    member: Member()..level = Int64(level),
    like: Int64(0),
    root: Int64(0),
    parent: Int64(0),
  );
}

String _blockOf(String source, String signature) {
  final start = source.indexOf(signature);
  if (start < 0) throw StateError('signature not found: $signature');
  final end = source.indexOf(';', start);
  if (end < 0) throw StateError('block end not found: $signature');
  return source.substring(start, end + 1);
}
