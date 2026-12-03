/// Recording, de-duplication, de-escalation and revocation of user feedback.
///
/// This is the **record layer only**: it persists what the user themselves said
/// about a target, and nothing about what that should mean. No rule is derived,
/// no profile is built, no surface calls it yet.
///
/// ## One target, one event
///
/// A target (a comment or an author) has exactly one current reaction. A set of
/// append-only rows would need a "which of these is current?" reduction at every
/// read site, and every such reduction is a place where two strong negatives and
/// one like can be counted as three signals — the weight inflation this layer
/// exists to prevent. One row per target makes "the user's stance on X" a single
/// lookup and makes every later read site agree with the others.
///
/// ## Strength never goes down on its own
///
/// A weaker signal of the same polarity does not overwrite a stronger one: a
/// user who reported a comment and later down-votes the same comment has not
/// withdrawn the complaint, they have merely repeated it. Overwriting would let
/// a routine "dislike" tap silently erase a deliberate report. Changing
/// direction, by contrast, is a change of mind and does overwrite — a like after
/// a dislike is not a weaker version of the dislike.
///
/// ## Scope is asserted, not assumed
///
/// Every record and every revoke is written into the namespace of the
/// [AccountScope] this recorder was built with, and an event naming a different
/// scope is refused. A copy/paste of an event built under another account must
/// fail loudly rather than land in this account's ledger.
///
/// `InMemoryKeyValueStore` (see the storage tests) is the store double: same
/// contract, no Hive, no Flutter binding.
library;

import 'dart:convert';

import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/services/content_guard/storage/storage_id_codec.dart';

/// What [FeedbackRecorder.record] did with one event.
enum FeedbackOutcome {
  /// The target had no usable record; this event became it.
  inserted,

  /// Same polarity, stronger: the record was replaced by the stronger kind.
  upgraded,

  /// Same polarity, weaker: the record was left exactly as it was.
  downgraded,

  /// Opposite polarity: the user changed their mind, the record was replaced.
  replaced,

  /// Same kind as the record, so neither strength nor direction moved. Nothing
  /// was stored.
  unchanged,
}

/// A single (key, event) pair, used only while sorting.
final class _ScopedEntry {
  const _ScopedEntry(this.key, this.event);

  final String key;
  final FeedbackEvent event;
}

/// Per-account feedback store over a [KeyValueStore].
final class FeedbackRecorder {
  FeedbackRecorder({
    required this._store,
    required this._account,
    int Function()? nowMs,
    this.maxEventsPerScope = defaultMaxEventsPerScope,
  }) : nowMs = nowMs ?? _systemNowMs {
    if (maxEventsPerScope <= 0) {
      throw ArgumentError.value(
        maxEventsPerScope,
        'maxEventsPerScope',
        'must be positive',
      );
    }
  }

  /// Default capacity of [events] for one account scope.
  static const int defaultMaxEventsPerScope = 500;

  final KeyValueStore _store;
  final AccountScope _account;

  /// The clock callers timestamp events with.
  ///
  /// The recorder itself never dials it: an event's [FeedbackEvent.occurredAtMs]
  /// belongs to whoever observed the reaction, and that is what a replay or a
  /// test can pin. It is held here so every call site sharing one recorder reads
  /// the same clock instead of each mounting a `DateTime.now()` of its own.
  final int Function() nowMs;

  /// Upper bound of stored events for this account scope.
  final int maxEventsPerScope;

  /// Durable account identity every record here belongs to.
  String get accountScopeId => _account.durableId;

  static int _systemNowMs() => DateTime.now().millisecondsSinceEpoch;

  /// Records [event], returning what changed.
  ///
  /// Throws [ArgumentError] **synchronously** when [event] was built for
  /// another account scope: a foreign event has to fail at the call site, not
  /// somewhere inside a later `await`.
  Future<FeedbackOutcome> record(FeedbackEvent event) {
    if (event.accountScopeId != accountScopeId) {
      throw ArgumentError.value(
        event.accountScopeId,
        'event.accountScopeId',
        'does not belong to this recorder scope',
      );
    }
    final key = keyOf(event.target, event.targetId);
    return _record(key, event);
  }

  Future<FeedbackOutcome> _record(String key, FeedbackEvent event) async {
    final existing = _readEvent(key);
    // An absent record and an undecodable one are the same here: nothing usable
    // is stored for this target, so this event becomes the record. That also
    // lets a corrupt value heal instead of staying corrupt forever.
    if (existing == null) {
      await _write(key, event);
      return FeedbackOutcome.inserted;
    }
    final outcome = _outcomeFor(existing, event);
    if (_writesFor(outcome)) {
      await _write(key, event);
    }
    return outcome;
  }

  /// Deletes the record for [target] only when its kind is [kind].
  ///
  /// Returns false — and deletes nothing — when the record is absent, unusable,
  /// or of another kind: revoking a like must never erase a report.
  Future<bool> revoke({
    required FeedbackTarget target,
    required String targetId,
    required FeedbackKind kind,
  }) async {
    final key = keyOf(target, targetId);
    final existing = _readEvent(key);
    if (existing == null || existing.kind != kind) {
      return false;
    }
    await _store.delete(key);
    return true;
  }

  /// Every usable record of this account scope, oldest first.
  ///
  /// Undecodable values are skipped rather than thrown: one bad row must not
  /// make the whole ledger unreadable.
  List<FeedbackEvent> events() {
    final entries = _scan()
      ..sort((a, b) {
        final byTime = a.event.occurredAtMs.compareTo(b.event.occurredAtMs);
        return byTime != 0 ? byTime : a.key.compareTo(b.key);
      });
    return <FeedbackEvent>[for (final entry in entries) entry.event];
  }

  /// Removes every feedback key of this account scope.
  ///
  /// Other domains and other scopes are invisible to this recorder, so a key
  /// outside the scope is never touched.
  Future<void> clear() async {
    for (final key in _scopeKeys()) {
      await _store.delete(key);
    }
  }

  /// The storage key of one target inside this account's feedback domain.
  ///
  /// The segment is built by [StorageIdCodec.encodePair], not here: that codec
  /// already escapes the separator inside both halves and keeps them one
  /// segment, so an id like `rpid.1.2` cannot expand the key path — and
  /// [StorageIdCodec.decodePair] can hand the pair back unchanged. Re-
  /// implementing the escape here would be a second spelling of the same key,
  /// free to drift from the first.
  ///
  /// A blank [targetId] is refused rather than encoded: an empty half would
  /// collapse two different targets onto one key.
  String keyOf(FeedbackTarget target, String targetId) {
    final id = targetId.trim();
    if (id.isEmpty) {
      throw ArgumentError.value(targetId, 'targetId', 'must not be blank');
    }
    return ContentGuardStorageKeys.entry(
      ContentGuardStorageKeys.feedback,
      accountScopeId,
      StorageIdCodec.encodePair(target.name, id),
    );
  }

  /// Decodes the record for [key], or null when there is none usable.
  FeedbackEvent? _readEvent(String key) =>
      FeedbackEvent.fromJson(_store.get(key));

  Future<void> _write(String key, FeedbackEvent event) async {
    await _store.put(key, jsonEncode(event.toJson()));
    await _enforceCapacity();
  }

  /// Keys of this account scope in the feedback domain.
  ///
  /// [ContentGuardStorageKeys.idOf] is the only key parser used here: another
  /// scope, another domain and the box's own control keys all resolve to null.
  Iterable<String> _scopeKeys() {
    final keys = <String>[];
    for (final key in _store.keys()) {
      final id = ContentGuardStorageKeys.idOf(
        ContentGuardStorageKeys.feedback,
        accountScopeId,
        key,
      );
      if (id != null) {
        keys.add(key);
      }
    }
    return keys;
  }

  /// Every usable record of this account scope.
  ///
  /// A value sitting under this scope's key but carrying another account's id
  /// is skipped: the key decides where a record lives, and a mismatched pair is
  /// corrupt data, never a record to hand to a caller.
  List<_ScopedEntry> _scan() {
    final entries = <_ScopedEntry>[];
    for (final key in _scopeKeys()) {
      final event = _readEvent(key);
      if (event != null && event.accountScopeId == accountScopeId) {
        entries.add(_ScopedEntry(key, event));
      }
    }
    return entries;
  }

  /// Drops the oldest records until the scope holds at most
  /// [maxEventsPerScope].
  ///
  /// Bounded by the number of keys in the scope, not by the number of decodable
  /// ones: an entry that cannot be decoded still occupies the box, so counting
  /// only readable records would let corrupt rows pile up without limit. Those
  /// go first — they carry no usable event time and nothing can ever read them
  /// back — and the rest follow the user's own event time rather than write
  /// order, because a reaction uploaded late is still an old reaction.
  Future<void> _enforceCapacity() async {
    final keys = _scopeKeys().toList(growable: false);
    final excess = keys.length - maxEventsPerScope;
    if (excess <= 0) {
      return;
    }
    final usable = <_ScopedEntry>[];
    final unusable = <String>[];
    for (final key in keys) {
      final event = _readEvent(key);
      if (event != null && event.accountScopeId == accountScopeId) {
        usable.add(_ScopedEntry(key, event));
      } else {
        unusable.add(key);
      }
    }
    usable.sort((a, b) {
      final byTime = a.event.occurredAtMs.compareTo(b.event.occurredAtMs);
      return byTime != 0 ? byTime : a.key.compareTo(b.key);
    });
    unusable.sort();
    final victims = <String>[
      ...unusable,
      for (final entry in usable) entry.key,
    ];
    for (var index = 0; index < excess && index < victims.length; index++) {
      await _store.delete(victims[index]);
    }
  }

  /// Whether [outcome] rewrote the stored record.
  static bool _writesFor(FeedbackOutcome outcome) =>
      outcome == FeedbackOutcome.inserted ||
      outcome == FeedbackOutcome.upgraded ||
      outcome == FeedbackOutcome.replaced;

  /// What [next] does to [existing].
  ///
  /// The record's identity is the target, never the payload: the comment body,
  /// the video title and the event time describe *what was reacted to*, not
  /// whether the reaction is the same one. So re-recording the same kind never
  /// creates a second record and never rewrites the stored one — a double tap
  /// must not move the timestamp a later stance read sorts by.
  ///
  /// Direction is settled before strength: a like after a dislike is a change of
  /// mind, not a submitted weaker negative. Every kind carries its own weight, so
  /// two different same-polarity kinds can never tie and the strength branch is a
  /// plain comparison.
  static FeedbackOutcome _outcomeFor(
    FeedbackEvent existing,
    FeedbackEvent next,
  ) {
    if (existing.kind == next.kind) {
      return FeedbackOutcome.unchanged;
    }
    if (existing.kind.isNegative != next.kind.isNegative) {
      return FeedbackOutcome.replaced;
    }
    return next.kind.weight > existing.kind.weight
        ? FeedbackOutcome.upgraded
        : FeedbackOutcome.downgraded;
  }
}
