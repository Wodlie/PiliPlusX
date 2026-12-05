import 'package:PiliPlus/services/content_guard/operator/ai/ai_reply_batch_plan.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:flutter_test/flutter_test.dart';

AiPlanThread _thread(
  String key, {
  required String text,
  int? like,
  int? replies,
}) => AiPlanThread(
  rootKey: key,
  rootText: text,
  rootLike: like,
  rootReplyCount: replies,
);

List<String> _texts(AiBatchPlan plan) => <String>[
  for (final AiBatchRow row in plan.rows) row.text,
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
      expect(_texts(plan), <String>[
        'busy and ignored',
        'plain one',
        'plain two',
      ]);
      expect(plan.rows, hasLength(3));
      expect(plan.keyOfRow.values, containsAll(<String>['100', '200', '300']));
      expect(_texts(plan).toSet(), hasLength(3));
    });

    test('missing_like_does_not_trigger_priority', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'like not reported', replies: 40),
        _thread('200', text: 'quiet and busy', like: 3, replies: 40),
      ]);

      // A missing like count is unknown engagement, not zero engagement.
      expect(_texts(plan), <String>['quiet and busy', 'like not reported']);
    });

    test('missing_reply_count_does_not_trigger_priority', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'count not reported', like: 1),
        _thread('200', text: 'quiet and busy', like: 1, replies: 40),
      ]);

      expect(_texts(plan), <String>['quiet and busy', 'count not reported']);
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
      expect(_texts(plan), <String>[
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

      expect(_texts(plan), <String>['ten replies', 'nine replies']);
    });
  });

  group('AiBatchPlan.plan — one root comment, one row', () {
    test('batch_uses_only_local_ordinals_and_never_pads', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'a'),
        _thread('200', text: 'b'),
        _thread('300', text: 'c'),
      ]);

      expect(plan.rows, hasLength(3));
      expect(
        plan.rows.map((AiBatchRow row) => row.rowId).toList(),
        <String>['r0', 'r1', 'r2'],
      );
      // Fewer than `AiBatchRequest.targetBatchSize`, and not one placeholder row.
      expect(AiBatchRequest.targetBatchSize, 8);
      expect(
        plan.rows.where((AiBatchRow row) => row.text.trim().isEmpty),
        isEmpty,
      );
      // The structural hint stays 'root': no child rows exist any more.
      expect(
        plan.rows.map((AiBatchRow row) => row.threadHint).toSet(),
        <String>{'root'},
      );
    });

    test('twenty_threads_yield_exactly_twelve_rows', () {
      final List<AiPlanThread> threads = <AiPlanThread>[
        for (var i = 0; i < 20; i++)
          _thread(
            '$i',
            text: 'root $i',
            like: (i == 3 || i == 13) ? 0 : 50,
            replies: 12,
          ),
      ];

      final AiBatchPlan plan = AiBatchPlan.plan(threads);

      expect(plan.rows, hasLength(AiBatchRequest.maxRowsPerBatch));
      // Controversial threads first (input order kept), then the rest in input
      // order; the cap cuts the tail rather than throwing.
      expect(_texts(plan), <String>[
        'root 3',
        'root 13',
        'root 0',
        'root 1',
        'root 2',
        'root 4',
        'root 5',
        'root 6',
        'root 7',
        'root 8',
        'root 9',
        'root 10',
      ]);
      expect(plan.keyOfRow, hasLength(12));
      // Every key is a root key: the map is the caller's plan for the NEXT batch.
      expect(plan.keyOfRow.values, everyElement(matches(RegExp(r'^[0-9]+$'))));
    });

    test('a_thread_emits_exactly_one_row', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'root text', like: 0, replies: 12),
      ]);

      expect(plan.rows, hasLength(1));
      expect(plan.rows.single.text, 'root text');
      expect(plan.rows.single.parentText, isNull);
      expect(plan.rows.single.threadHint, 'root');
      expect(plan.keyOfRow, <String, String>{'r0': '100'});
    });

    test('empty_input_is_empty_plan', () {
      final AiBatchPlan plan = AiBatchPlan.plan(const <AiPlanThread>[]);

      expect(plan.rows, isEmpty);
      expect(plan.keyOfRow, isEmpty);
    });

    test('duplicate_root_kept_once', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'kept', like: 0, replies: 12),
        _thread('200', text: 'other'),
        _thread('100', text: 'dropped reload'),
      ]);

      expect(plan.rows, hasLength(2));
      expect(_texts(plan), <String>['kept', 'other']);
      expect(
        plan.keyOfRow.values.where((String key) => key == '100'),
        hasLength(1),
      );
    });
  });

  group('AiBatchPlan — per-revision send budget', () {
    test('rows_budget_is_one_batch_per_twelve_rows', () {
      expect(AiBatchPlan.rowsBudgetFor(0), 0);
      expect(AiBatchPlan.rowsBudgetFor(1), 12);
      expect(AiBatchPlan.rowsBudgetFor(12), 12);
      expect(AiBatchPlan.rowsBudgetFor(13), 24);
      expect(AiBatchPlan.rowsBudgetFor(20), 24);
      expect(AiBatchPlan.rowsBudgetFor(24), 24);
      expect(AiBatchPlan.rowsBudgetFor(25), 36);
    });

    test('twenty_roots_queue_as_twelve_then_eight', () {
      // The driver's loop, driven with the real decision function: candidates in,
      // batches out, nothing re-sent, and the revision's budget is what stops it.
      final List<AiPlanThread> threads = <AiPlanThread>[
        for (var i = 0; i < 20; i++) _thread('k$i', text: 'body $i'),
      ];
      final Set<String> sent = <String>{};
      final List<int> sizes = <int>[];
      var rowsSent = 0;
      while (true) {
        final AiBatchStep step = AiBatchPlan.nextStep(
          <AiPlanThread>[
            for (final AiPlanThread thread in threads)
              if (!sent.contains(thread.rootKey)) thread,
          ],
          rowsInList: threads.length,
          sentRows: rowsSent,
        );
        if (!step.hasNext) break;
        sent.addAll(step.plan.keyOfRow.values);
        rowsSent += step.plan.rows.length;
        sizes.add(step.plan.rows.length);
      }

      expect(sizes, <int>[12, 8]);
      expect(sent, hasLength(20));
      // The batch ordinals restart per batch, so the key map never collides.
      expect(rowsSent, 20);
    });

    test('three_hundred_roots_queue_as_twentyfive_full_batches', () {
      // A long list is where a budget guard stated in the wrong unit hides: with
      // 300 rows the ceiling is 300 ROWS (25 full batches), and a guard that
      // compared a BATCH COUNT against it would allow 300 batches without ever
      // firing. Driven here through the same decision function and the same
      // same-unit ceiling the controller applies at its loop head.
      const int rowCount = 300;
      final List<AiPlanThread> threads = <AiPlanThread>[
        for (var i = 0; i < rowCount; i++) _thread('k$i', text: 'body $i'),
      ];
      final Set<String> sent = <String>{};
      final List<int> sizes = <int>[];
      var rowsSent = 0;
      final int budget = AiBatchPlan.rowsBudgetFor(rowCount);
      expect(budget, 300, reason: 'ceil(300 / 12) * 12');

      while (true) {
        if (rowsSent >= budget) break;
        final AiBatchStep step = AiBatchPlan.nextStep(
          <AiPlanThread>[
            for (final AiPlanThread thread in threads)
              if (!sent.contains(thread.rootKey)) thread,
          ],
          rowsInList: rowCount,
          sentRows: rowsSent,
        );
        if (!step.hasNext) break;
        sent.addAll(step.plan.keyOfRow.values);
        rowsSent += step.plan.rows.length;
        sizes.add(step.plan.rows.length);
        // A runaway loop must fail here, not in the runner's timeout.
        expect(sizes, hasLength(lessThanOrEqualTo(25)));
      }

      expect(sizes, hasLength(25));
      expect(rowsSent, 300);
      expect(rowsSent, lessThanOrEqualTo(budget));
      expect(sent, hasLength(300));
      expect(
        sizes.every((int size) => size == AiBatchRequest.maxRowsPerBatch),
        isTrue,
      );
    });

    test('a_cap_below_the_batch_maximum_is_honoured', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        for (var i = 0; i < 20; i++) _thread('$i', text: 'root $i'),
      ], rowLimit: 8);

      expect(plan.rows, hasLength(8));
      expect(plan.keyOfRow.keys.toList(), <String>[
        'r0',
        'r1',
        'r2',
        'r3',
        'r4',
        'r5',
        'r6',
        'r7',
      ]);
    });

    test('a_cap_above_the_batch_maximum_is_clamped', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        for (var i = 0; i < 40; i++) _thread('$i', text: 'root $i'),
      ], rowLimit: 99);

      // The request itself refuses more than maxRowsPerBatch, so the planner must
      // never build one.
      expect(plan.rows, hasLength(AiBatchRequest.maxRowsPerBatch));
    });

    test('a_zero_cap_plans_nothing', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('1', text: 'root'),
      ], rowLimit: 0);

      expect(plan.rows, isEmpty);
      expect(plan.keyOfRow, isEmpty);
    });
  });

  group('AiBatchPlan.nextStep — queue budget', () {
    List<AiPlanThread> ten() => <AiPlanThread>[
      for (var i = 0; i < 10; i++) _thread('k$i', text: 'body $i'),
    ];

    test('first_step_takes_a_full_batch', () {
      final AiBatchStep step = AiBatchPlan.nextStep(
        ten(),
        rowsInList: 20,
        sentRows: 0,
      );

      expect(step.hasNext, isTrue);
      expect(step.plan.rows, hasLength(10));
    });

    test('second_step_takes_only_what_the_budget_leaves', () {
      // 24 of budget, 20 already sent -> a four-row tail, not a third batch.
      final AiBatchStep step = AiBatchPlan.nextStep(
        <AiPlanThread>[for (var i = 0; i < 10; i++) _thread('n$i', text: 'b')],
        rowsInList: 20,
        sentRows: 20,
      );

      expect(step.hasNext, isTrue);
      expect(step.plan.rows, hasLength(4));
    });

    test('a_spent_budget_plans_nothing', () {
      final AiBatchStep step = AiBatchPlan.nextStep(
        ten(),
        rowsInList: 20,
        sentRows: 24,
      );

      expect(step.hasNext, isFalse);
      expect(step.plan.rows, isEmpty);
      expect(step.plan.keyOfRow, isEmpty);
    });

    test('no_candidates_plans_nothing', () {
      final AiBatchStep step = AiBatchPlan.nextStep(
        const <AiPlanThread>[],
        rowsInList: 20,
        sentRows: 0,
      );

      expect(step.hasNext, isFalse);
    });

    test('a_redraw_of_the_same_revision_cannot_raise_the_budget', () {
      // Same list size and same spend: the second call sees exactly the same
      // numbers a redraw would, and plans nothing.
      final AiBatchStep step = AiBatchPlan.nextStep(
        ten(),
        rowsInList: 20,
        sentRows: AiBatchPlan.rowsBudgetFor(20),
      );

      expect(step.hasNext, isFalse);
    });

    test('an_append_raises_the_budget_it_needs', () {
      // 12 rows sent from a 12-row list; the list then grows to 24, whose budget
      // is 24 - so 12 rows are left, not zero.
      final AiBatchStep step = AiBatchPlan.nextStep(
        <AiPlanThread>[for (var i = 0; i < 12; i++) _thread('p$i', text: 'b')],
        rowsInList: 24,
        sentRows: 12,
      );

      expect(step.hasNext, isTrue);
      expect(step.plan.rows, hasLength(12));
    });
  });

  group('AiBatchPlan.plan — local key map', () {
    test('key_map_covers_every_ordinal', () {
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread('100', text: 'root a', like: 0, replies: 12),
        _thread('200', text: 'root b'),
      ]);

      expect(
        plan.keyOfRow.keys.toSet(),
        plan.rows.map((AiBatchRow row) => row.rowId).toSet(),
      );
      expect(plan.keyOfRow, <String, String>{'r0': '100', 'r1': '200'});
    });

    test('local_keys_never_reach_the_request', () {
      const List<String> keys = <String>[
        '1234567890',
        '1234567891',
        '1234567892',
      ];
      final AiBatchPlan plan = AiBatchPlan.plan(<AiPlanThread>[
        _thread(keys[0], text: 'root body one', like: 0, replies: 12),
        _thread(keys[1], text: 'root body two'),
        _thread(keys[2], text: 'root body three'),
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
