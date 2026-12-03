import 'dart:async';
import 'dart:convert';

import 'package:PiliPlus/services/content_guard/operator/ai/ai_jsonl_decoder.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';
import 'package:flutter_test/flutter_test.dart';

/// One protocol line as the model is asked to produce it.
String rowLine({
  required String rowId,
  String verdict = 'suspect',
  String confidence = 'medium',
  String? category = 'insult',
  String? reason = '语气刻薄',
}) => jsonEncode(<String, Object?>{
  'rowId': rowId,
  'verdict': verdict,
  'confidence': confidence,
  'category': category,
  'reason': reason,
});

/// Feeds [lines] as one chunk, newline terminated like a real response.
Stream<String> oneChunk(List<String> lines) =>
    Stream<String>.value(lines.map((String line) => '$line\n').join());

/// Feeds [payload] as two chunks split at [at]: a transport boundary in the
/// middle of a line, which the decoder must tolerate.
Stream<String> splitAt(String payload, int at) => Stream<String>.fromIterable(
  <String>[payload.substring(0, at), payload.substring(at)],
);

/// Feeds [payload] split at every index in [cuts], in order.
Stream<String> splitMany(String payload, List<int> cuts) {
  final List<String> chunks = <String>[];
  var start = 0;
  for (final int cut in cuts) {
    chunks.add(payload.substring(start, cut));
    start = cut;
  }
  chunks.add(payload.substring(start));
  return Stream<String>.fromIterable(chunks);
}

const Set<String> expectedIds = <String>{'r0', 'r1', 'r2'};

Future<List<AiRowVerdict>> collect(Stream<AiRowVerdict> stream) =>
    stream.toList();

void main() {
  const AiJsonlDecoder decoder = AiJsonlDecoder();

  group('AiJsonlDecoder – chunk boundaries are irrelevant', () {
    test('one JSON object split across two chunks', () async {
      final String payload = rowLine(rowId: 'r0') + '\n';
      // Cut inside the object, not at the newline.
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(splitAt(payload, 12), expectedRowIds: expectedIds),
      );
      expect(rows, hasLength(1));
      expect(rows.single.rowId, 'r0');
      expect(rows.single.verdict, AiVerdict.suspect);
      expect(rows.single.category, AiVerdictCategory.insult);
    });

    test('one JSON object split across five arbitrary chunks', () async {
      final String payload = rowLine(rowId: 'r1') + '\n';
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          splitMany(payload, <int>[3, 9, 17, payload.length - 2]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r1']);
    });

    test('one chunk carrying three complete lines', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            rowLine(rowId: 'r0'),
            rowLine(rowId: 'r1'),
            rowLine(rowId: 'r2'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0', 'r1', 'r2']);
    });

    test('two lines split in the middle of the second one', () async {
      final String payload =
          rowLine(rowId: 'r0') + '\n' + rowLine(rowId: 'r1') + '\n';
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          splitAt(payload, payload.indexOf('\n') + 11),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0', 'r1']);
    });
  });

  group('AiJsonlDecoder – partial tails and noise', () {
    test('trailing half line without a newline is parsed once at end', () async {
      final String payload = rowLine(rowId: 'r0') + '\n' + rowLine(rowId: 'r1');
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(Stream<String>.value(payload), expectedRowIds: expectedIds),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0', 'r1']);
    });

    test('trailing unparsable tail is dropped, never thrown', () async {
      final String payload =
          rowLine(rowId: 'r0') + '\n' + '{"rowId":"r1","verdi';
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(Stream<String>.value(payload), expectedRowIds: expectedIds),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0']);
    });

    test('markdown fence lines are skipped', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            '```json',
            rowLine(rowId: 'r0'),
            '```',
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0']);
    });

    test('empty and whitespace-only lines are skipped', () async {
      final String payload =
          '\n   \n\t\n' + rowLine(rowId: 'r0') + '\n\n';
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(Stream<String>.value(payload), expectedRowIds: expectedIds),
      );
      expect(rows, hasLength(1));
    });

    test('bad JSON between good lines does not stop the stream', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            rowLine(rowId: 'r0'),
            'this is not json',
            '{"rowId": "r1", }',
            rowLine(rowId: 'r2'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0', 'r2']);
    });

    test('an array or a bare scalar line is not a row', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>['[1,2,3]', '"text"', rowLine(rowId: 'r0')]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0']);
    });

    test('missing required field drops that row only', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            '{"rowId":"r0","verdict":"block"}',
            rowLine(rowId: 'r1'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r1']);
    });

    test('wrong field type drops that row only', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            '{"rowId":"r0","verdict":true,"confidence":"high"}',
            rowLine(rowId: 'r1'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r1']);
    });

    test('unknown verdict or confidence word drops the row', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            rowLine(rowId: 'r0', verdict: 'maybe'),
            rowLine(rowId: 'r1', confidence: 'certain'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows, isEmpty);
    });
  });

  group('AiJsonlDecoder – id binding', () {
    test('unknown rowId is dropped', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[rowLine(rowId: 'r9'), rowLine(rowId: 'r0')]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0']);
    });

    test('a platform-looking id (rpid) never binds to a row', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            '{"rowId":"1234567890","verdict":"block","confidence":"high"}',
            rowLine(rowId: 'r0'),
          ]),
          // Even when the caller mistakenly expects the raw numeric id.
          expectedRowIds: const <String>{'r0', '1234567890'},
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r0']);
    });

    test('rowId outside the batch is dropped even when well formed', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[rowLine(rowId: 'r7'), rowLine(rowId: 'r1')]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r1']);
    });

    test('duplicate rowId: the first verdict wins', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            rowLine(rowId: 'r0', verdict: 'block', confidence: 'high'),
            rowLine(rowId: 'r0', verdict: 'allow', confidence: 'low'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows, hasLength(1));
      expect(rows.single.verdict, AiVerdict.block);
      expect(rows.single.confidence, AiConfidence.high);
    });
  });

  group('AiJsonlDecoder – field normalisation', () {
    test('unknown category becomes null, verdict and confidence survive', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            rowLine(rowId: 'r0', category: 'conspiracy', verdict: 'block'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.single.category, isNull);
      expect(rows.single.verdict, AiVerdict.block);
      expect(rows.single.confidence, AiConfidence.medium);
    });

    test('category is normalised case- and space-insensitively', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[rowLine(rowId: 'r0', category: '  Off_Topic ')]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.single.category, AiVerdictCategory.offTopic);
    });

    test('reason is whitespace-collapsed and bounded', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            rowLine(rowId: 'r0', reason: 'a\n\n  b  ' + ('x' * 200)),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      final String? reason = rows.single.reason;
      expect(reason, isNotNull);
      expect(reason!.length, lessThanOrEqualTo(AiVerdictText.reasonMaxLength));
      expect(reason.contains('\n'), isFalse);
    });

    test('blank reason becomes null', () async {
      final List<AiRowVerdict> rows = await collect(
        decoder.decode(
          oneChunk(<String>[
            '{"rowId":"r0","verdict":"allow","confidence":"high","reason":"   "}',
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.single.reason, isNull);
    });
  });

  group('AiJsonlDecoder – cancellation and runaway lines', () {
    test('cancelling the subscription stops emissions', () async {
      final StreamController<String> source = StreamController<String>();
      final List<AiRowVerdict> rows = <AiRowVerdict>[];
      final StreamSubscription<AiRowVerdict> subscription = decoder
          .decode(source.stream, expectedRowIds: expectedIds)
          .listen(rows.add);

      source.add(rowLine(rowId: 'r0') + '\n');
      await pumpEventQueue();
      expect(rows, hasLength(1));

      await subscription.cancel();
      source.add(rowLine(rowId: 'r1') + '\n');
      await pumpEventQueue();
      expect(rows, hasLength(1));
      await source.close();
    });

    test('an oversized line is abandoned without corrupting later rows', () async {
      // Comfortably above a normal verdict line, far below the runaway one.
      const AiJsonlDecoder tiny = AiJsonlDecoder(maxLineChars: 120);
      final List<AiRowVerdict> rows = await collect(
        tiny.decode(
          oneChunk(<String>[
            rowLine(rowId: 'r0', reason: 'y' * 200),
            rowLine(rowId: 'r2'),
          ]),
          expectedRowIds: expectedIds,
        ),
      );
      expect(rows.map((AiRowVerdict r) => r.rowId), <String>['r2']);
    });
  });
}
