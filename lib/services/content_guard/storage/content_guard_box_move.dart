/// One-shot, resumable move of the ContentGuard namespace out of `localCache`.
///
/// ## Why the order is copy-then-delete
///
/// [KeyValueStore] has no compare-and-swap and no transaction, so the only cheap
/// ordering that can never lose a record is to make the target self-sufficient
/// **before** touching the source. A crash during the copy stage leaves the
/// source untouched, and the marker is still absent or `copying`, so the next
/// launch redoes the copy. Deleting first, or interleaving the two stages, would
/// mean a crash lands with keys removed from the source and not yet written to
/// the target — unrecoverable, because nothing else holds them.
///
/// The marker is the stage journal: `copied` is only written after every source
/// key has been written or found in the target, and the prune stage that follows
/// it deletes **one key at a time** under the "target still equals source" guard.
///
/// ## Why a conflict adopts the target instead of aborting
///
/// Same key, different value means the key is already present in the target box,
/// and that can only be this app's own write **after** the move started: the
/// source stops receiving ContentGuard writes the moment the call sites point at
/// the dedicated box, and `main()` opens it read-only as this move's source. So
/// the target's value is the newer one, and the key is already **complete** on
/// the target side — there is nothing to import and nothing to arbitrate.
///
/// The source's older copy is not destroyed either: the prune stage removes a
/// source key only while both sides still agree, so a conflicting key stays in
/// the source as dead data, which is exactly what "the target wins" means here.
///
/// Aborting instead would strand the feature forever: the target keeps its newer
/// value, every launch re-detects the same conflict, and the guard stays disabled
/// with no path back. Adopting converges on the first pass and stays convergent.
///
/// The one outcome that still means "incomplete namespace" is an exception in a
/// stage, and that alone is what this class reports as null.
///
/// ## Why the prune re-reads the target
///
/// A resumed pass runs long after the copy: the live app may have updated a target
/// value in between. Deleting the source key is therefore gated on
/// `target[key] == source[key]` at that moment; a key whose target value moved
/// stays in the source as dead data, because deleting it would throw away the only
/// copy this pass never verified.
///
/// Pure Dart on purpose: the only imports are the key constants and the store
/// contract, both Flutter-, get- and Hive-free, so the move can be exercised by a
/// plain `dart` check over in-memory stores.
library;

import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';

/// Namespace move from a shared cache box to the dedicated ContentGuard box.
abstract final class ContentGuardBoxMove {
  /// Prefix every source key of this namespace starts with.
  static const String sourcePrefix =
      '${ContentGuardStorageKeys.root}${ContentGuardStorageKeys.separator}';

  /// Whether [store] already holds the complete namespace.
  ///
  /// An open box is not a ready namespace: a move interrupted mid-copy leaves a
  /// target holding only part of the ledger, and counting rows against a partial
  /// ledger silently under-reports violations instead of failing. Only a finished
  /// move may enable the guard.
  static bool isReady(KeyValueStore store) =>
      store.get(ContentGuardStorageKeys.boxMoveMarker) ==
      ContentGuardStorageKeys.boxMoveDone;

  /// Moves the namespace from [source] into [target] and returns the store every
  /// ContentGuard write must use afterwards.
  ///
  /// Returns null in exactly two cases:
  ///
  /// * [target] is null — the dedicated box did not open, so **not one byte is
  ///   written to [source]** and the caller degrades instead of writing on;
  /// * a stage throws — the target may be incomplete, so the caller must not serve
  ///   it. The source keeps every key the pass had not yet pruned.
  ///
  /// Idempotent: a second call on a done box is a read of one key.
  static Future<KeyValueStore?> ensureMoved({
    required KeyValueStore source,
    required KeyValueStore? target,
  }) async {
    if (target == null) return null;
    try {
      final marker = target.get(ContentGuardStorageKeys.boxMoveMarker);
      if (marker == ContentGuardStorageKeys.boxMoveDone) return target;
      // A pass interrupted after the copy resumes at the prune stage: re-importing
      // would overwrite target values the app has updated since the switch.
      if (marker != ContentGuardStorageKeys.boxMoveCopied) {
        await _copy(source: source, target: target);
        await target.put(
          ContentGuardStorageKeys.boxMoveMarker,
          ContentGuardStorageKeys.boxMoveCopied,
        );
      }
      return await _prune(source: source, target: target);
    } catch (_) {
      return null;
    }
  }

  /// Copies every source key the target does not hold yet. Never deletes.
  ///
  /// A key that is already present needs no write and no arbitration: equal means
  /// done, and a different value is this app's own post-switch write, which is the
  /// newer one (see the file header). Only a thrown write stops the pass, and that
  /// is what keeps a partially copied target from being served.
  static Future<void> _copy({
    required KeyValueStore source,
    required KeyValueStore target,
  }) async {
    for (final key in _sourceKeys(source)) {
      if (target.containsKey(key)) continue;
      await target.put(key, source.get(key));
    }
  }

  /// Prunes the source, one key at a time, only where the target still agrees.
  static Future<KeyValueStore?> _prune({
    required KeyValueStore source,
    required KeyValueStore target,
  }) async {
    for (final key in _sourceKeys(source)) {
      if (!_sameValue(target.get(key), source.get(key))) {
        // Target moved on after the copy, or the key never made it across: the
        // source copy is the only record of the value, so it stays.
        continue;
      }
      await source.delete(key);
    }
    await target.put(
      ContentGuardStorageKeys.boxMoveMarker,
      ContentGuardStorageKeys.boxMoveDone,
    );
    return target;
  }

  /// Every key of this namespace currently in [source].
  ///
  /// Matches the namespace prefix rather than the `domains` list on purpose: this
  /// is a move of **all** ContentGuard data, including any domain added later.
  ///
  /// Everything under [ContentGuardStorageKeys.metaPrefix] is excluded, not just
  /// the marker: that subtree is the box's control state, and a control key
  /// imported as a record would be the one value this move must never carry.
  static Iterable<String> _sourceKeys(KeyValueStore source) => source.keys()
      .where(
        (key) =>
            key.startsWith(sourcePrefix) &&
            !key.startsWith(ContentGuardStorageKeys.metaPrefix),
      )
      .toList(growable: false);

  /// Value equality for the dynamic values a box holds.
  ///
  /// ContentGuard repositories encode to JSON strings, but the box contract is
  /// `Object?` and a list or map may sit there from an older layer; comparing by
  /// `identical` alone would report a mismatch for every collection read twice.
  static bool _sameValue(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_sameValue(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key)) return false;
        if (!_sameValue(a[key], b[key])) return false;
      }
      return true;
    }
    return a == b;
  }
}
