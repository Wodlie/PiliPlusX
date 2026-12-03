import 'package:PiliPlus/services/content_guard/operator/ai/ai_reply_batch_plan.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:flutter_test/flutter_test.dart';

AiPlanThread _thread(
  String key, {
  required String text,
  int? like,
  int? replies,
  List<AiPlanChild> children = const <AiPlanChild>[],
}) => AiPlanThread(
  rootKey: key,
  rootText: text,
  rootLike: like,
  rootReplyCount: replies,
  children: children,
);

AiPlanChild _child(
  String key, {
  required String text,
  int? like,
  String? parentText,
}) => AiPlanChild(
  key: key,
  text: text,
  like: like,
  parentText: parentText,
);

List<String> _rootTexts(AiBatchPlan plan) => <String>[
  for (final AiBatchRow row in plan.rows)
    if (row.threadHint == 'root') row.text,
];

List<String> _hints(AiBatchPlan plan) => <String>[
  for (final AiBatchRow row in plan.rows) row.threadHint ?? '<none>',
];

void main() {
  group('AiBatchPlan.plan — controversy ordering', () {
    test('controversial_thread_changes_queue_only', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'plain one', like: 40, replies: 12),
        _thread('200', text: 'plain two', like: 30, replies: 11),
        _thread('300', text: 'busy and ignored', like: 0, replies: 12),
      ]);

      // Priority reorders the queue; it neither drops nor rewrites a thread.
      expect(_rootTexts(plan), <String>[
        'busy and ignored',
        'plain one',
        'plain two',
      ]);
      expect(plan.rows, hasLength(3));
      expect(plan.keyOfRow.values, containsAll(<String>['100', '200', '300']));
      expect(_rootTexts(plan).toSet(), hasLength(3));
    });

    test('missing_like_does_not_trigger_priority', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'like not reported', replies: 40),
        _thread('200', text: 'quiet and busy', like: 3, replies: 40),
      ]);

      // A missing like count is unknown engagement, not zero engagement.
      expect(_rootTexts(plan), <String>['quiet and busy', 'like not reported']);
    });

    test('missing_reply_count_does_not_trigger_priority', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'count not reported', like: 1),
        _thread('200', text: 'quiet and busy', like: 1, replies: 40),
      ]);

      expect(
        _rootTexts(plan),
        <String>['quiet and busy', 'count not reported'],
      );
    });

    test('like_boundary_uses_integer_division', () {
      // replies 10, divisor 4 -> 10 ~/ 4 == 2, so the cutoff like is 2, not 3.
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'like three', like: 3, replies: 10),
        _thread('200', text: 'like zero', like: 0, replies: 10),
        _thread('300', text: 'like two', like: 2, replies: 10),
        _thread('400', text: 'negative like', like: -1, replies: 10),
      ]);

      // Priority group keeps its own input order; so does the normal group.
      expect(_rootTexts(plan), <String>[
        'like zero',
        'like two',
        'like three',
        'negative like',
      ]);
    });

    test('below_minimum_replies_is_never_controversial', () {
      final AiBatchPlan plan = AiBatchPlan.plan(
        <AiPlanThread>[
          _thread('100', text: 'nine replies', like: 0, replies: 9),
          _thread('200', text: 'ten replies', like: 0, replies: 10),
        ],
        thresholds: const AiPlanThresholds(controversialMinReplies: 10),
      );

      expect(_rootTexts(plan), <String>['ten replies', 'nine replies']);
    });
  });

  group('AiBatchPlan.plan — rows and ordinals', () {
    test('batch_uses_only_local_ordinals_and_never_pads', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread(
          '100',
          text: 'a',
          children: <AiPlanChild>[_child('101', text: 'a child')],
        ),
        _thread(
          '200',
          text: 'b',
          children: <AiPlanChild>[_child('201', text: 'b child')],
        ),
        _thread(
          '300',
          text: 'c',
          children: <AiPlanChild>[_child('301', text: 'c child')],
        ),
      ]);

      expect(plan.rows, hasLength(6));
      expect(
        plan.rows.map((AiBatchRow row) => row.rowId).toList(),
        <String>['r0', 'r1', 'r2', 'r3', 'r4', 'r5'],
      );
      // Fewer than AiBatchRequest.targetBatchSize, and not one placeholder row.
      expect(AiBatchRequest.targetBatchSize, 8);
      expect(
        plan.rows.where((AiBatchRow row) => row.text.trim().isEmpty),
        isEmpty,
      );
    });

    test('row_cap_and_stable_order', () {
      final List<AiPlanThread> threads = <AiPlanThread>[
        for (var i = 0; i < 20; i++)
          _thread(
            '$i',
            text: 'root $i',
            like: (i == 3 || i == 13) ? 0 : 50,
            replies: 12,
            children: <AiPlanChild>[_child('$i-c', text: 'child $i')],
          ),
      ];

      final AiBatchPlan plan = AiBatchPlan.plan(threads);

      expect(plan.rows, hasLength(AiBatchRequest.maxRowsPerBatch));
      // Controversial threads first (input order kept), then the rest in input
      // order; the cap cuts the tail rather than throwing.
      expect(_rootTexts(plan), <String>[
        'root 3',
        'root 13',
        'root 0',
        'root 1',
        'root 2',
        'root 4',
      ]);
      expect(_hints(plan), <String>[
        'root',
        'child-of-r0',
        'root',
        'child-of-r2',
        'root',
        'child-of-r4',
        'root',
        'child-of-r6',
        'root',
        'child-of-r8',
        'root',
        'child-of-r10',
      ]);
      expect(plan.keyOfRow, hasLength(12));
    });

    test('six_threads_yield_exactly_twelve_rows', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        for (var i = 0; i < 6; i++)
          _thread(
            '$i',
            text: 'root $i',
            children: <AiPlanChild>[_child('$i-c', text: 'child $i')],
          ),
      ]);

      expect(plan.rows, hasLength(12));
      expect(plan.keyOfRow, hasLength(12));
    });

    test('a_thread_emits_one_root_row_plus_its_best_children', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread(
          '100',
          text: 'root text',
          children: <AiPlanChild>[
            _child('c1', text: 'low', like: 1),
            _child('c2', text: 'top', like: 9, parentText: 'root text'),
            _child('c3', text: 'mid', like: 4),
            _child('c4', text: 'unknown', like: null),
          ],
        ),
      ]);

      expect(plan.rows, hasLength(4)); // 1 root + childRowsPerThread (3)
      expect(_hints(plan), <String>[
        'root',
        'child-of-r0',
        'child-of-r0',
        'child-of-r0',
      ]);
      expect(
        plan.rows.map((AiBatchRow row) => row.text).toList(),
        <String>['root text', 'top', 'mid', 'low'],
      );
      expect(plan.rows[1].parentText, 'root text');
      expect(plan.rows[2].parentText, isNull);
    });

    test('child_hint_points_at_its_own_root_ordinal', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread(
          '100',
          text: 'first',
          children: <AiPlanChild>[_child('101', text: 'first child')],
        ),
        _thread(
          '200',
          text: 'second',
          children: <AiPlanChild>[_child('201', text: 'second child')],
        ),
      ]);

      expect(_hints(plan), <String>[
        'root',
        'child-of-r0',
        'root',
        'child-of-r2',
      ]);
    });

    test('child_selection_keeps_input_order_on_equal_likes', () {
      final AiBatchPlan plan = AiBatchPlan.plan(
        <AiPlanThread>[
          _thread(
            '100',
            text: 'root text',
            children: <AiPlanChild>[
              _child('c1', text: 'tie first', like: 5),
              _child('c2', text: 'null first', like: null),
              _child('c3', text: 'tie second', like: 5),
              _child('c4', text: 'null second', like: null),
              _child('c5', text: 'leader', like: 7),
            ],
          ),
        ],
        thresholds: const AiPlanThresholds(childRowsPerThread: 4),
      );

      // like desc, null last, ties in input order.
      expect(
        plan.rows.map((AiBatchRow row) => row.text).toList(),
        <String>[
          'root text',
          'leader',
          'tie first',
          'tie second',
          'null first',
        ],
      );
      expect(plan.rows, hasLength(5)); // limit 4 children applied
    });

    test('empty_input_is_empty_plan', () {
      final AiBatchPlan plan = AiBatchPlan.plan(const <AiPlanThread>[]);

      expect(plan.rows, isEmpty);
      expect(plan.keyOfRow, isEmpty);
    });

    test('duplicate_root_kept_once', () {
      final AiPlanThread first = _thread(
        '100',
        text: 'kept',
        like: 0,
        replies: 12,
        children: <AiPlanChild>[_child('101', text: 'kept child')],
      );
      final AiPlanThread second = _thread('200', text: 'other');
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        first,
        second,
        _thread(
          '100',
          text: 'dropped reload',
          children: <AiPlanChild>[_child('102', text: 'dropped child')],
        ),
      ]);

      expect(plan.rows, hasLength(3));
      expect(_rootTexts(plan), <String>['kept', 'other']);
      expect(
        plan.keyOfRow.values.where((String key) => key == '100'),
        hasLength(1),
      );
      expect(plan.keyOfRow.values, isNot(contains('102')));
    });
  });

  group('AiBatchPlan.plan — local key map', () {
    test('key_map_covers_every_ordinal', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread(
          '100',
          text: 'root a',
          like: 0,
          replies: 12,
          children: <AiPlanChild>[_child('101', text: 'child a')],
        ),
        _thread('200', text: 'root b'),
      ]);

      expect(
        plan.keyOfRow.keys.toSet(),
        plan.rows.map((AiBatchRow row) => row.rowId).toSet(),
      );
      expect(plan.keyOfRow, <String, String>{
        'r0': '100',
        'r1': '101',
        'r2': '200',
      });
    });

    test('local_keys_never_reach_the_request', () {
      const List<String> keys = <String>[
        '1234567890',
        '1234567891',
        '1234567892',
        '1234567893',
      ];
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread(
          keys[0],
          text: 'root body one',
          like: 0,
          replies: 12,
          children: <AiPlanChild>[
            _child(keys[1], text: 'child body one', like: 5),
          ],
        ),
        _thread(
          keys[2],
          text: 'root body two',
          children: <AiPlanChild>[
            _child(
              keys[3],
              text: 'child body two',
              parentText: 'root body two',
            ),
          ],
        ),
      ]);

      // The plan does know the local keys...
      expect(plan.keyOfRow.values.toSet(), unorderedEquals(keys));

      // ...but no row field carries one out.
      for (final AiBatchRow row in plan.rows) {
        final List<String?> fields = <String?>[
          row.rowId,
          row.text,
          row.parentText,
          row.threadHint,
        ];
        for (final String key in keys) {
          for (final String? field in fields) {
            expect(
              field?.contains(key) ?? false,
              isFalse,
              reason: 'row ${row.rowId} leaks $key through "$field"',
            );
          }
        }
      }

      final AiBatchRequest request = AiBatchRequest(rows: plan.rows);
      for (final AiBatchRow row in request.rows) {
        for (final String key in keys) {
          expect(row.toString().contains(key), isFalse);
        }
      }
    });
  });
}
