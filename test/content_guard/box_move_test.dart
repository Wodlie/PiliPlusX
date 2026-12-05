import 'dart:io';

import 'package:PiliPlus/services/content_guard/storage/content_guard_box_move.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Map-backed [KeyValueStore] with two extras: writes apply synchronously, and
/// [failAfter] injects a failure into the Nth mutation so a stage can be cut
/// mid-flight, which is the only way to prove the source survives a crash.
final class _FakeStore implements KeyValueStore {
  _FakeStore({this.failAfter, this.failPuts = false, this.failDeletes = false});

  final Map<String, Object?> values = <String, Object?>{};

  /// Mutations allowed before this store starts throwing, or null for none.
  final int? failAfter;

  final bool failPuts;
  final bool failDeletes;

  int _mutations = 0;

  void _tick() {
    final limit = failAfter;
    if (limit != null && _mutations >= limit) {
      throw StateError('injected failure');
    }
    _mutations++;
  }

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    if (failPuts) throw StateError('put failed');
    _tick();
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (failDeletes) throw StateError('delete failed');
    _tick();
    values.remove(key);
  }

  @override
  Iterable<String> keys() => values.keys.toList(growable: false);

  @override
  bool containsKey(String key) => values.containsKey(key);

  /// Every migratable namespace key still present, sorted.
  ///
  /// `contentGuard._meta.*` is the box's own control state (the move marker,
  /// the AI key), never a record the move imports: the key layer defines `_meta`
  /// as *not* a domain and requires every scan over the `contentGuard.` prefix to
  /// exclude it, so a scan of what still needs moving must not report it either.
  List<String> get guardKeys =>
      values.keys
          .where(
            (k) =>
                k.startsWith('contentGuard.') &&
                !k.startsWith('contentGuard._meta.'),
          )
          .toList()
        ..sort();
}

const String _scope = 'scopescopescopescope';

String _key(String id) => ContentGuardStorageKeys.entry(
  ContentGuardStorageKeys.decisions,
  _scope,
  id,
);

const String _marker = ContentGuardStorageKeys.boxMoveMarker;

void main() {
  group('ContentGuardBoxMove', () {
    test('null_target_writes_nothing', () async {
      final source = _FakeStore();
      source.values[_key('d1')] = '{"v":"block"}';
      source.values[_key('d2')] = '{"v":"allow"}';
      source.values['unrelated.key'] = 'x';

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: null,
      );

      expect(result, isNull);
      // Not one byte written to the source: no marker, no delete, no put.
      expect(source.guardKeys, [_key('d1'), _key('d2')]);
      expect(source.values.containsKey(_marker), isFalse);
      expect(source.values['unrelated.key'], 'x');
    });

    test('no_source_keys_is_a_noop', () async {
      final source = _FakeStore();
      final target = _FakeStore();

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      expect(result, same(target));
      expect(source.guardKeys, isEmpty);
      // The pass still journals completion, so a later launch is a one-key read.
      expect(target.values[_marker], ContentGuardStorageKeys.boxMoveDone);
      final again = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );
      expect(again, same(target));
    });

    test('copy_failure_keeps_every_source_key', () async {
      final source = _FakeStore();
      final target = _FakeStore(failAfter: 1);
      source.values[_key('d1')] = '{"v":"block"}';
      source.values[_key('d2')] = '{"v":"allow"}';
      source.values[_key('d3')] = '{"v":"spam"}';

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      expect(result, isNull);
      // The copy died on its second put: the source is untouched, including the
      // key that had already reached the target.
      expect(source.guardKeys, [_key('d1'), _key('d2'), _key('d3')]);
      expect(source.values.containsKey(_marker), isFalse);
      // No 'copied' marker, so the next launch redoes the copy rather than
      // pruning against a half-copied target.
      expect(
        target.values[_marker],
        isNot(ContentGuardStorageKeys.boxMoveCopied),
      );
    });

    test('conflict_adopts_target_and_completes_namespace', () async {
      final source = _FakeStore();
      final target = _FakeStore();
      source.values[_key('d1')] = '{"v":"block"}';
      source.values[_key('d2')] = '{"v":"allow"}';
      // The app already wrote the same key into the target after the move began;
      // the target value is therefore the newer one.
      target.values[_key('d2')] = '{"v":"cleared"}';

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      // The namespace is complete, so the move finishes instead of degrading.
      expect(result, same(target));
      expect(ContentGuardBoxMove.isReady(target), isTrue);
      expect(target.values[_marker], ContentGuardStorageKeys.boxMoveDone);
      // The newer target value survives, and the older source copy is kept as
      // dead data rather than destroyed.
      expect(target.values[_key('d2')], '{"v":"cleared"}');
      expect(source.values[_key('d2')], '{"v":"allow"}');
      // The key with no conflict was copied and then pruned.
      expect(target.values[_key('d1')], '{"v":"block"}');
      expect(source.values.containsKey(_key('d1')), isFalse);
    });

    test('ready_requires_done_marker', () {
      final store = _FakeStore();
      expect(ContentGuardBoxMove.isReady(store), isFalse);
      store.values[_marker] = ContentGuardStorageKeys.boxMoveCopying;
      expect(ContentGuardBoxMove.isReady(store), isFalse);
      store.values[_marker] = ContentGuardStorageKeys.boxMoveCopied;
      expect(ContentGuardBoxMove.isReady(store), isFalse);
      store.values[_marker] = ContentGuardStorageKeys.boxMoveDone;
      expect(ContentGuardBoxMove.isReady(store), isTrue);
    });

    test('partial_copy_exception_degrades_and_keeps_source', () async {
      final source = _FakeStore();
      final target = _FakeStore(failAfter: 1);
      source.values[_key('d1')] = '{"v":"block"}';
      source.values[_key('d2')] = '{"v":"allow"}';
      source.values[_key('d3')] = '{"v":"spam"}';

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      // A half-copied target is never served, and the guard must not enable on it.
      expect(result, isNull);
      expect(ContentGuardBoxMove.isReady(target), isFalse);
      expect(
        target.values[_marker],
        isNot(ContentGuardStorageKeys.boxMoveCopied),
      );
      // Copying never deletes: every source key is still there.
      expect(source.guardKeys, [_key('d1'), _key('d2'), _key('d3')]);
    });

    test('box_name_literal_matches_storage_dart', () {
      // utils must not import services, so storage.dart repeats the box name as a
      // literal; this is the only thing that keeps the two copies equal.
      final storage = File('lib/utils/storage.dart').readAsStringSync();
      // Formatting-tolerant on purpose: the call may span lines, and what matters
      // is the literal handed to openBox, not how it is laid out.
      final opened = RegExp(r"Hive\.openBox\(\s*'([^']+)'")
          .allMatches(storage)
          .map((match) => match.group(1))
          .toSet();
      expect(opened, contains(ContentGuardStorageKeys.boxName));
    });

    test('restart_after_copied_resumes_cleanup_without_overwrite', () async {
      // One source delete is allowed, then the stage dies: the prune is cut after
      // it has already removed one key, which is the state the resume must handle.
      final source = _FakeStore(failAfter: 1);
      final target = _FakeStore();
      source.values[_key('d1')] = '{"v":"block"}';
      source.values[_key('d2')] = '{"v":"allow"}';
      source.values[_key('d3')] = '{"v":"spam"}';
      target.values[_marker] = ContentGuardStorageKeys.boxMoveCopied;
      target.values[_key('d1')] = '{"v":"block"}';
      target.values[_key('d2')] = '{"v":"allow"}';
      target.values[_key('d3')] = '{"v":"spam"}';
      // The live app updated d2 after the copy stage completed.
      target.values[_key('d2')] = '{"v":"cleared","edited":true}';

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      expect(result, isNull);
      // The updated target value was not overwritten by the stale source value.
      expect(target.values[_key('d2')], '{"v":"cleared","edited":true}');
      // A key whose target moved is dead data and stays in the source.
      expect(source.values.containsKey(_key('d2')), isTrue);
      // d1 still agreed on both sides, so the prune removed it before it died.
      expect(source.values.containsKey(_key('d1')), isFalse);
      // d3 agreed too but the prune never reached it, so it is still there.
      expect(source.values.containsKey(_key('d3')), isTrue);
      // The delete stage threw: the marker must still say 'copied' so the next
      // launch resumes the prune instead of re-importing.
      expect(target.values[_marker], ContentGuardStorageKeys.boxMoveCopied);
    });

    test('target_value_updated_after_switch_survives', () async {
      final source = _FakeStore();
      final target = _FakeStore();
      source.values[_key('d1')] = '{"v":"block"}';
      source.values[_key('d2')] = '{"v":"allow"}';

      final first = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );
      expect(first, same(target));
      expect(source.guardKeys, isEmpty);
      expect(target.values[_marker], ContentGuardStorageKeys.boxMoveDone);

      // Post-switch writes land in the target; a second launch must not resurrect
      // the pruned source values or rescan the namespace.
      target.values[_key('d2')] = '{"v":"cleared"}';
      source.values[_key('d2')] = '{"v":"allow"}';
      final again = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );
      expect(again, same(target));
      expect(target.values[_key('d2')], '{"v":"cleared"}');
      // Untouched: a done box is a one-key read, so the stray source key survives
      // as dead data and cannot be re-imported.
      expect(source.values[_key('d2')], '{"v":"allow"}');
    });

    test('done_marker_skips_scan_and_write', () async {
      final source = _FakeStore();
      final target = _FakeStore(failPuts: true);
      target.values[_marker] = ContentGuardStorageKeys.boxMoveDone;
      source.values[_key('d1')] = '{"v":"block"}';

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      expect(result, same(target));
      expect(source.guardKeys, [_key('d1')]);
      expect(target.values.length, 1);
    });

    test('full_reset_leaves_both_boxes_empty', () async {
      final source = _FakeStore();
      final target = _FakeStore();
      source.values[_key('d1')] = '{"v":"block"}';
      await ContentGuardBoxMove.ensureMoved(source: source, target: target);

      // GStorage.clear() empties both boxes wholesale.
      source.values.clear();
      target.values.clear();

      final afterReset = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      expect(afterReset, same(target));
      // Nothing was scanned, so nothing can come back.
      expect(source.values, isEmpty);
      expect(target.guardKeys, isEmpty);
      expect(target.values[_marker], ContentGuardStorageKeys.boxMoveDone);
    });

    test('only_the_namespace_moves', () async {
      final source = _FakeStore();
      final target = _FakeStore();
      source.values[_key('d1')] = '{"v":"block"}';
      source.values['unrelated.key'] = 'keep me';
      // A stray copy of the control key in the source must not be imported as a
      // record, and must not be mistaken for the target's journal.
      source.values[_marker] = ContentGuardStorageKeys.boxMoveDone;
      source.values['contentGuardsibling'] = 'keep me too';

      final result = await ContentGuardBoxMove.ensureMoved(
        source: source,
        target: target,
      );

      expect(result, same(target));
      expect(target.values[_key('d1')], '{"v":"block"}');
      expect(target.values[_marker], ContentGuardStorageKeys.boxMoveDone);
      // Out-of-namespace keys are left in the cache.
      expect(source.values['unrelated.key'], 'keep me');
      expect(source.values['contentGuardsibling'], 'keep me too');
      expect(source.values.containsKey(_key('d1')), isFalse);
    });
  });
}
