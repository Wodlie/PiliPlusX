/// Atomic stance sentences of one account: deduplicated, editable, decaying.
///
/// ## Why this is not a second feedback ledger
///
/// `FeedbackRecorder` stores one row per *target* and is the record of what the
/// user said about someone else's content. This repository stores one row per
/// *sentence*, deduplicated by its text, and is the reader's own description of
/// what they care about. Neither the key nor the payload carries a target id:
/// "抽奖评论" is a stance, not a reaction to one comment, and it has to outlive
/// the comments that taught it.
///
/// ## Why the text is the identity
///
/// Re-expressing the same stance on a hundred targets must not produce a
/// hundred near-identical rows — that is noise for the person reading the
/// profile and duplicated tokens for a model reading the summary. Deduplication
/// is therefore by `normalize(text)` plus polarity: same text and same
/// direction bump `hits`, same text and the opposite direction is a change of
/// mind that overwrites.
/// Ids are minted here rather than supplied by a caller, so no call site can
/// alias two different sentences onto one id.
///
/// ## Why no separate Hive box
///
/// A dedicated `contentGuardProfile` box was considered and rejected: the
/// three properties this layer needs — absent from a WebDAV export, one row
/// deletable, all rows clearable — already hold for the `profiles` domain of
/// the shared `contentGuard` box (the export whitelist carries only `setting`
/// and `video`). A second box would add an open, a migration marker and a
/// `GStorage` field for zero capability.
///
/// ## Scope
///
/// `AccountScope.durableId` is the only scope: a stance is user state that has
/// to survive a re-login, an access-key rotation or a device change of the same
/// account. Every key goes through `ContentGuardStorageKeys.entry`, so another
/// account, another domain and the box's own control keys are invisible here.
///
/// Pure Dart: no Flutter, no Hive, and no clock unless one is injected.
library;

import 'dart:convert';

import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/services/content_guard/storage/storage_id_codec.dart';

/// A (key, atom) pair, used only while sorting.
final class _ScopedEntry {
  const _ScopedEntry(this.key, this.atom);

  final String key;
  final ProfileAtom atom;
}

/// Per-account storage of [ProfileAtom]s.
final class ProfileRepository {
  ProfileRepository({
    required KeyValueStore store,
    required AccountScope account,
    int Function()? nowMs,
    this.maxAtoms = defaultMaxAtoms,
    this.halfLifeDays = ProfileAtom.defaultHalfLifeDays,
  }) : _store = store,
       _account = account,
       _nowMs = nowMs ?? _systemNowMs {
    if (maxAtoms <= 0) {
      throw ArgumentError.value(maxAtoms, 'maxAtoms', 'must be positive');
    }
    if (halfLifeDays <= 0) {
      throw ArgumentError.value(
        halfLifeDays,
        'halfLifeDays',
        'must be positive',
      );
    }
  }

  /// Default capacity of one account scope.
  static const int defaultMaxAtoms = 200;

  /// Separator between two sentences of [stanceSummary].
  static const String summarySeparator = '；';

  /// Prefix attached to an [ProfilePolarity.against] sentence.
  ///
  /// A short atom such as "剧透" states no direction by itself; concatenating it
  /// bare into a model prompt would let the reader's dislike read as a
  /// preference. The prefix carries that direction explicitly.
  static const String againstPrefix = '不想要：';

  /// Prefix attached to an [ProfilePolarity.inFavor] sentence.
  static const String inFavorPrefix = '偏好：';

  /// Prefix for one atom's polarity.
  static String prefixOf(ProfilePolarity polarity) => switch (polarity) {
    ProfilePolarity.against => againstPrefix,
    ProfilePolarity.inFavor => inFavorPrefix,
  };

  /// Storage domain this repository owns.
  static const String domain = ContentGuardStorageKeys.profiles;

  final KeyValueStore _store;
  final AccountScope _account;
  final int Function() _nowMs;

  /// Upper bound of stored atoms for this account scope.
  final int maxAtoms;

  /// Half-life used by every weight comparison here.
  final int halfLifeDays;

  /// Durable account identity every atom here belongs to.
  String get accountScopeId => _account.durableId;

  /// Fallback clock, used only when a caller injects none.
  ///
  /// Every weight, id and eviction here reads [_nowMs]; this exists so the
  /// constructor's `int Function()? nowMs` has something to settle on, exactly
  /// as in `FeedbackRecorder`. Production wiring is expected to pass a clock.
  static int _systemNowMs() => DateTime.now().millisecondsSinceEpoch;

  /// The single canonical spelling of [text].
  ///
  /// Delegates to [ProfileAtom.canonicalText] instead of re-implementing it:
  /// deduplication compares exactly these strings, so a second definition of
  /// "canonical" would deduplicate differently from what gets stored.
  static String normalize(String text) => ProfileAtom.canonicalText(text);

  /// Records one expression of [text] in [polarity].
  ///
  /// * same text, same polarity — nothing new is inserted: `hits` grows by one,
  ///   `lastSeenMs` moves to now and `enabled` returns to true (re-expressing a
  ///   stance is the user reviving it, not editing it);
  /// * same text, opposite polarity — the user changed their mind, so polarity
  ///   and `sourceKind` are overwritten and `hits` restarts at 1: counting
  ///   repetitions of a sentence the user has since abandoned would overstate
  ///   the side they now hold;
  /// * otherwise a new atom is inserted.
  ///
  /// On the repeat branch a stronger [sourceKind] wins: the sentence's recorded
  /// cause is the strongest one behind it, never merely the most recent. On the
  /// flip branch the stored kind is overwritten outright, because a change of
  /// mind replaces the evidence rather than adding to it.
  ///
  /// [isManual] marks a sentence the reader typed in the profile page. It is
  /// sticky across repeats and polarity flips, and it raises the atom's ranking
  /// floor to at least `report` weight (see [ProfileAtom.effectiveWeight]).
  ///
  /// Returns the atom as written.
  ///
  /// Capacity is enforced right after the write and evicts purely by
  /// `effectiveWeight`, so adding a weak sentence (a lone [FeedbackKind.like])
  /// to an already full profile can drop that very sentence again. That is the
  /// specified rule and not a bug: the profile is a bounded view of the
  /// strongest stance, and a caller that needs to know whether its sentence
  /// survived reads [atoms] afterwards instead of trusting this return value's
  /// presence.
  Future<ProfileAtom> add({
    required String text,
    required ProfilePolarity polarity,
    required FeedbackKind sourceKind,
    bool isManual = false,
  }) async {
    final String canonical = normalize(text);
    if (canonical.isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be blank');
    }
    final int nowMs = _nowMs();
    final ProfileAtom? existing = _firstByText(canonical);
    final ProfileAtom atom;
    if (existing == null) {
      atom = ProfileAtom(
        id: _mintId(nowMs),
        text: canonical,
        polarity: polarity,
        sourceKind: sourceKind,
        createdAtMs: nowMs,
        lastSeenMs: nowMs,
        isManual: isManual,
      );
    } else if (existing.polarity == polarity) {
      atom = ProfileAtom(
        id: existing.id,
        text: existing.text,
        polarity: existing.polarity,
        sourceKind: _strongerOf(existing.sourceKind, sourceKind),
        createdAtMs: existing.createdAtMs,
        lastSeenMs: nowMs,
        hits: existing.hits + 1,
        enabled: true,
        // Manual is sticky: once the reader wrote this sentence by hand, later
        // feedback about the same text is evidence for it, not a reason to
        // demote it back to an indirect signal.
        isManual: existing.isManual || isManual,
      );
    } else {
      atom = ProfileAtom(
        id: existing.id,
        text: existing.text,
        polarity: polarity,
        sourceKind: sourceKind,
        createdAtMs: existing.createdAtMs,
        lastSeenMs: nowMs,
        isManual: existing.isManual || isManual,
      );
    }
    await _write(atom);
    return atom;
  }

  /// Replaces the sentence of [id] with [text].
  ///
  /// Editing is **not** adding: a sentence re-worded through the edit surface
  /// must not inflate `hits`, so `hits`, `createdAtMs`, `lastSeenMs`, polarity
  /// and `enabled` are all carried over unchanged.
  ///
  /// When the new text collides with **another** atom the edit is refused and
  /// nothing is written: one edit that silently rewrote or deleted a second row
  /// is a change of two rows the caller never asked for and a UI cannot show.
  /// The same end state is reachable in two explicit steps — remove the
  /// duplicate, then edit the survivor — and each of those steps reports its
  /// own result.
  ///
  /// Returns false for an unknown [id], a blank [text] or a text collision.
  Future<bool> updateText(String id, String text) async {
    final ProfileAtom? target = _firstById(id);
    if (target == null) {
      return false;
    }
    final String canonical = normalize(text);
    if (canonical.isEmpty) {
      return false;
    }
    final ProfileAtom? collision = _firstByText(canonical);
    if (collision != null && collision.id != target.id) {
      return false;
    }
    await _write(
      ProfileAtom(
        id: target.id,
        text: canonical,
        polarity: target.polarity,
        sourceKind: target.sourceKind,
        createdAtMs: target.createdAtMs,
        lastSeenMs: target.lastSeenMs,
        hits: target.hits,
        enabled: target.enabled,
        isManual: target.isManual,
      ),
    );
    return true;
  }

  /// Enables or disables [id]. Returns false when no such atom is stored.
  ///
  /// A disabled atom keeps its history: disabling is "not now", not "forget".
  Future<bool> setEnabled(String id, bool enabled) async {
    final ProfileAtom? existing = _firstById(id);
    if (existing == null) {
      return false;
    }
    if (existing.enabled == enabled) {
      return true;
    }
    await _write(
      ProfileAtom(
        id: existing.id,
        text: existing.text,
        polarity: existing.polarity,
        sourceKind: existing.sourceKind,
        createdAtMs: existing.createdAtMs,
        lastSeenMs: existing.lastSeenMs,
        hits: existing.hits,
        enabled: enabled,
        isManual: existing.isManual,
      ),
    );
    return true;
  }

  /// Deletes [id] alone. Returns false when no such atom is stored.
  ///
  /// The existence check is what keeps "removed nothing" honest: deleting an
  /// absent key anyway would report success for an id that belongs to another
  /// account, which is exactly the cross-scope report this layer must not give.
  Future<bool> remove(String id) async {
    final String? key = _keyOfId(id);
    if (key == null || !_store.containsKey(key)) {
      return false;
    }
    await _store.delete(key);
    return true;
  }

  /// Removes every atom of this account scope. Other scopes and domains are
  /// invisible to this repository, so nothing else is touched.
  Future<void> clear() async {
    for (final key in _scopeKeys()) {
      await _store.delete(key);
    }
  }

  /// Stored atoms of this account scope, strongest first.
  ///
  /// Ordered by [ProfileAtom.effectiveWeight] descending, ties broken by
  /// [ProfileAtom.lastSeenMs] descending — the reader's live stance first, and
  /// among equally strong sentences the most recently re-stated one.
  /// Undecodable values are skipped rather than thrown: one corrupt row must
  /// not make the whole profile unreadable.
  ///
  /// The clock is read once, so every weight in this list is comparable.
  List<ProfileAtom> atoms({bool enabledOnly = true}) {
    final int nowMs = _nowMs();
    final entries = _scan(nowMs, enabledOnly: enabledOnly);
    return <ProfileAtom>[for (final entry in entries) entry.atom];
  }

  /// A bounded, human- and model-readable summary of the reader's stance.
  ///
  /// Concatenates the strongest enabled sentences with [summarySeparator] and
  /// stops **before** the sentence that would exceed [maxRunes]: half a
  /// sentence reads as a different stance, which is worse than a shorter
  /// summary. Length is counted in runes, separators and each sentence's
  /// polarity prefix included.
  ///
  /// Every sentence is prefixed with its direction (see [prefixOf]): a short
  /// atom like "剧透" must not lose the sign that makes it a dislike rather than
  /// a preference when it reaches a model prompt.
  ///
  /// This describes stance only. It makes no judgement about whether an atom
  /// could become a block rule — that is a later slice's business, and a
  /// summary that hinted at one would put rule-shaped text into a model
  /// prompt.
  ///
  /// Returns null for an empty (or enabled-empty) profile.
  String? stanceSummary({int maxRunes = 200}) {
    if (maxRunes <= 0) {
      return null;
    }
    final List<ProfileAtom> ordered = atoms();
    final buffer = StringBuffer();
    var written = 0;
    for (final atom in ordered) {
      final String prefix = prefixOf(atom.polarity);
      final int textLength = prefix.runes.length + atom.text.runes.length;
      final int separatorCost = buffer.isEmpty
          ? 0
          : summarySeparator.runes.length;
      if (written + separatorCost + textLength > maxRunes) {
        break;
      }
      if (separatorCost > 0) {
        buffer.write(summarySeparator);
      }
      buffer.write(prefix);
      buffer.write(atom.text);
      written += separatorCost + textLength;
    }
    return buffer.isEmpty ? null : buffer.toString();
  }

  /// Storage key of one atom id inside this account's profile domain.
  ///
  /// The segment is built by [StorageIdCodec.encode], not by hand: that codec
  /// escapes the separator, so an id containing '.' cannot expand the key path.
  String? _keyOfId(String id) {
    final String trimmed = id.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    return ContentGuardStorageKeys.entry(
      domain,
      accountScopeId,
      StorageIdCodec.encode(trimmed),
    );
  }

  /// Keys of this account scope in the profile domain.
  ///
  /// [ContentGuardStorageKeys.idOf] is the only key parser used here: another
  /// scope, another domain and the box's own control keys all resolve to null.
  Iterable<String> _scopeKeys() {
    final keys = <String>[];
    for (final key in _store.keys()) {
      final id = ContentGuardStorageKeys.idOf(domain, accountScopeId, key);
      if (id != null) {
        keys.add(key);
      }
    }
    return keys;
  }

  /// Every usable atom of this account scope, already ordered.
  ///
  /// A value sitting under this scope's key whose own id disagrees with the key
  /// is skipped: the key decides where an atom lives, and a mismatched pair is
  /// corrupt data, never an atom to hand to a caller.
  List<_ScopedEntry> _scan(int nowMs, {required bool enabledOnly}) {
    final entries = <_ScopedEntry>[];
    for (final key in _scopeKeys()) {
      final atom = _readKey(key);
      if (atom == null) {
        continue;
      }
      if (enabledOnly && !atom.enabled) {
        continue;
      }
      entries.add(_ScopedEntry(key, atom));
    }
    entries.sort((a, b) {
      final byWeight = _weightOf(b.atom, nowMs).compareTo(
        _weightOf(a.atom, nowMs),
      );
      if (byWeight != 0) {
        return byWeight;
      }
      final bySeen = b.atom.lastSeenMs.compareTo(a.atom.lastSeenMs);
      return bySeen != 0 ? bySeen : a.key.compareTo(b.key);
    });
    return entries;
  }

  /// Reads the atom stored under [key], or null when there is none usable.
  ///
  /// The segment is decoded back to the raw id before the comparison: the key
  /// holds the escaped spelling, while the payload holds the id as it was
  /// minted, so comparing them directly would hide every row whose id ever
  /// needed escaping.
  ProfileAtom? _readKey(String key) {
    final String? segment = ContentGuardStorageKeys.idOf(
      domain,
      accountScopeId,
      key,
    );
    if (segment == null) {
      return null;
    }
    final String id = StorageIdCodec.decode(segment);
    final atom = ProfileAtom.fromJson(_store.get(key));
    if (atom == null || atom.id != id) {
      return null;
    }
    return atom;
  }

  /// The atom with [id] in this scope, or null.
  ProfileAtom? _firstById(String id) {
    final String? key = _keyOfId(id);
    return key == null ? null : _readKey(key);
  }

  /// The first atom whose text is [canonical], disabled ones included.
  ///
  /// Disabled atoms take part in deduplication on purpose: re-expressing a
  /// stance the user switched off must revive that row, not create a twin.
  ProfileAtom? _firstByText(String canonical) {
    for (final key in _scopeKeys()) {
      final atom = _readKey(key);
      if (atom != null && atom.text == canonical) {
        return atom;
      }
    }
    return null;
  }

  Future<void> _write(ProfileAtom atom) async {
    await _store.put(
      ContentGuardStorageKeys.entry(
        domain,
        accountScopeId,
        StorageIdCodec.encode(atom.id),
      ),
      jsonEncode(atom.toJson()),
    );
    await _enforceCapacity();
  }

  /// Drops the weakest atoms until the scope holds at most [maxAtoms].
  ///
  /// Bounded by the number of keys in the scope, not by the number of decodable
  /// ones: an entry that cannot be decoded still occupies the box, so counting
  /// only readable atoms would let corrupt rows accumulate without limit. Those
  /// go first — nothing can ever read them back — and the rest follow
  /// `effectiveWeight` ascending with ties broken by `lastSeenMs` ascending:
  /// a stance the user abandoned is the one worth losing first.
  Future<void> _enforceCapacity() async {
    final int nowMs = _nowMs();
    final keys = _scopeKeys().toList(growable: false);
    final excess = keys.length - maxAtoms;
    if (excess <= 0) {
      return;
    }
    final usable = <_ScopedEntry>[];
    final unusable = <String>[];
    for (final key in keys) {
      final atom = _readKey(key);
      if (atom == null) {
        unusable.add(key);
      } else {
        usable.add(_ScopedEntry(key, atom));
      }
    }
    usable.sort((a, b) {
      final byWeight = _weightOf(a.atom, nowMs).compareTo(
        _weightOf(b.atom, nowMs),
      );
      if (byWeight != 0) {
        return byWeight;
      }
      final bySeen = a.atom.lastSeenMs.compareTo(b.atom.lastSeenMs);
      return bySeen != 0 ? bySeen : a.key.compareTo(b.key);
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

  /// Weight of [atom] at [nowMs], always with this repository's half-life.
  double _weightOf(ProfileAtom atom, int nowMs) =>
      atom.effectiveWeight(nowMs, halfLifeDays: halfLifeDays);

  /// Mints an id from the injected clock and an ordinal.
  ///
  /// `a<nowMs>-<ordinal>`: ids are generated here and never supplied by a
  /// caller, so no call site can alias two sentences onto one key. The ordinal
  /// only matters when [nowMs] already owns atoms — otherwise a clock that
  /// never moved would mint the same id twice.
  String _mintId(int nowMs) => 'a$nowMs-${_ordinalAt(nowMs)}';

  int _ordinalAt(int nowMs) {
    final String head = 'a$nowMs-';
    var highest = 0;
    for (final key in _scopeKeys()) {
      final String? id = ContentGuardStorageKeys.idOf(
        domain,
        accountScopeId,
        key,
      );
      if (id == null) {
        continue;
      }
      final String decoded = StorageIdCodec.decode(id);
      if (!decoded.startsWith(head)) {
        continue;
      }
      final int? ordinal = int.tryParse(decoded.substring(head.length));
      if (ordinal != null && ordinal > highest) {
        highest = ordinal;
      }
    }
    return highest + 1;
  }

  static FeedbackKind _strongerOf(FeedbackKind a, FeedbackKind b) =>
      a.weight >= b.weight ? a : b;
}
