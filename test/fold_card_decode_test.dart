import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart' as gen;
import 'package:PiliPlus/grpc/bilibili/pagination.pb.dart';
import 'package:PiliPlus/pages/common/reply_fold_mixin.dart' show foldCardOf;
import 'package:flutter_test/flutter_test.dart';

/// 官方折叠卡（MixedCard.type == FOLD(2)）的判定规则。
///
/// 生成物已经声明 FOLD(2) 与 fold(5)（oneof question(4) / fold(5)），折卡不再
/// 依赖 unknownFields 重解析；这里把判定规则 foldCardOf 的接受与拒绝边界钉住。
void main() {
  gen.MixedCard foldCard(String offset, {String? bottomText}) => gen.MixedCard(
    type: gen.MixedCard_Type.FOLD,
    fold: gen.FoldCard(
      bottomText: bottomText ?? '已为您过滤部分不友善评论',
      foldPagination: FeedPagination(offset: offset),
    ),
  );

  group('生成类的折叠卡形状', () {
    test('FOLD(2) 与 fold(5) 都是生成类的一等字段', () {
      final card = foldCard('fold-offset-1');
      expect(gen.MixedCard_Type.valueOf(2), gen.MixedCard_Type.FOLD);
      expect(card.hasType(), isTrue);
      expect(card.type, gen.MixedCard_Type.FOLD);
      expect(card.whichItem(), gen.MixedCard_Item.fold);
      expect(card.hasFold(), isTrue);
      expect(
        gen.MixedCard.fromBuffer(
          card.writeToBuffer(),
        ).fold.foldPagination.offset,
        'fold-offset-1',
      );
    });
  });

  group('foldCardOf', () {
    test('从 FOLD 卡取回折叠卡与游标', () {
      final fold = foldCardOf(foldCard('fold-offset-2'));
      expect(fold, isNotNull);
      expect(fold!.bottomText, '已为您过滤部分不友善评论');
      expect(fold.hasFoldPagination(), isTrue);
      expect(fold.foldPagination.offset, 'fold-offset-2');
    });

    test('非 FOLD / 缺 fold / 空游标一律返回 null', () {
      expect(
        foldCardOf(gen.MixedCard(type: gen.MixedCard_Type.QUESTION)),
        isNull,
      );
      expect(
        foldCardOf(gen.MixedCard(type: gen.MixedCard_Type.UNKNOWN)),
        isNull,
      );
      expect(foldCardOf(gen.MixedCard(type: gen.MixedCard_Type.FOLD)), isNull);
      // 只隔离 type：非 FOLD 但带有合法 fold 与非空 offset。
      expect(
        foldCardOf(
          gen.MixedCard(
            type: gen.MixedCard_Type.QUESTION,
            fold: gen.FoldCard(
              foldPagination: FeedPagination(offset: 'not-a-fold'),
            ),
          ),
        ),
        isNull,
      );
      // 默认 FoldCard（无 pagination）与「有 pagination 但无 offset」都要被拒。
      expect(
        foldCardOf(
          gen.MixedCard(type: gen.MixedCard_Type.FOLD, fold: gen.FoldCard()),
        ),
        isNull,
      );
      expect(
        foldCardOf(
          gen.MixedCard(
            type: gen.MixedCard_Type.FOLD,
            fold: gen.FoldCard(foldPagination: FeedPagination()),
          ),
        ),
        isNull,
      );
      expect(foldCardOf(foldCard('')), isNull);
      expect(foldCardOf(gen.MixedCard()), isNull);
    });

    test('空游标卡不会挡住后面的有效卡', () {
      final cards = <gen.MixedCard>[
        gen.MixedCard(type: gen.MixedCard_Type.QUESTION),
        gen.MixedCard(type: gen.MixedCard_Type.FOLD),
        foldCard(''),
        foldCard('usable'),
      ];
      gen.FoldCard? usable;
      for (final card in cards) {
        usable = foldCardOf(card);
        if (usable != null) break;
      }
      expect(usable?.foldPagination.offset, 'usable');
    });
  });

  group('楼中楼路径（DetailListReply.mixedCards）', () {
    test('typed mixedCards 里同样能取到折叠卡', () {
      final reply = gen.DetailListReply(
        mixedCards: [
          gen.MixedCard(type: gen.MixedCard_Type.QUESTION),
          foldCard('nested-offset'),
        ],
      );
      expect(
        foldCardOf(reply.mixedCards.last)?.foldPagination.offset,
        'nested-offset',
      );
    });

    test('空消息与空列表都不产生折叠卡', () {
      expect(foldCardOf(gen.MixedCard()), isNull);
      expect(
        gen.DetailListReply().mixedCards
            .map(foldCardOf)
            .whereType<gen.FoldCard>(),
        isEmpty,
      );
    });
  });
}
