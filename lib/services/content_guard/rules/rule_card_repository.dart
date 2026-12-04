/// The user-authored rule cards of one account, stored as a single document.
///
/// ## Why the whole list is one key
///
/// A card list is one thing the user edits as a whole: adding, disabling and
/// removing are all "here is the new list". Storing one card per key would make
/// every edit a multi-write sequence, and a reader (or a crash) between two of
/// those writes would see a list that is half old and half new — a state the
/// settings form cannot show and the engine would act on. One document is
/// written once and read whole.
///
/// ```
/// contentGuard.rules.<accountScopeId>.cards  ->  RuleCard.encodeList(cards)
/// ```
///
/// ## Why "unreadable" is not "empty"
///
/// [RuleCardLoadStatus.corrupt] stays distinct from [RuleCardLoadStatus.absent]:
/// "this account has no cards yet" and "this account has cards this build
/// cannot read" lead to different screen states, and only the second one is
/// something to tell the user rather than to render as an empty list.
///
/// The same distinction is what makes [upsert], [setEnabled] and [remove] refuse
/// to write while the document is corrupt. The stored payload is the user's only
/// copy of text this build cannot interpret, so a read-modify-write that fell
/// back to an empty list would silently turn "a later build may recover this"
/// into "already overwritten". Those three therefore go through [_readForWrite],
/// which answers null exactly when writing would destroy data.
///
/// [clear] is the one exception, and not a contradiction: it deletes the key
/// instead of writing an empty list back over it, which is precisely what the
/// user asking to forget every card wants, corrupt payload or not.
///
/// ## Scope
///
/// Every key is built from `AccountScope.durableId`, so a card survives a
/// re-login, an access-key rotation and a device change of the same account,
/// while another account's cards are neither readable nor writable here.
///
/// Pure Dart: `dart:convert` comes in only through [RuleCard], and storage is
/// reached through the [KeyValueStore] interface, so this file and its tests
/// need no Hive box, no Flutter binding and no platform channel.
library;

import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';

/// What the stored card document turned out to be.
enum RuleCardLoadStatus {
  /// No document is stored for this account: the user has never saved a card.
  absent,

  /// The document was read and every card in it decoded.
  ok,

  /// A document is stored but this build cannot read it whole. Distinct from
  /// [absent] because the two need different words in front of the user.
  corrupt,
}

/// The stored cards of one account plus how much of them could be read.
final class RuleCardDocument {
  const RuleCardDocument({required this.cards, required this.status});

  /// The cards, or an empty list when [status] is not [RuleCardLoadStatus.ok].
  ///
  /// Never partially decoded: [RuleCard.decodeList] rejects a list whole, so a
  /// corrupt document yields no cards rather than the readable prefix of one.
  final List<RuleCard> cards;

  final RuleCardLoadStatus status;
}

/// Per-account storage of [RuleCard]s.
final class RuleCardRepository {
  RuleCardRepository({required KeyValueStore store, required AccountScope account})
    : _store = store,
      _account = account;

  /// Storage domain this repository owns.
  static const String domain = ContentGuardStorageKeys.rules;

  /// The single key segment this domain uses for the card document.
  ///
  /// Carries no separator — `ContentGuardStorageKeys.entry` throws on one — so it
  /// can never expand the key path, and no card id can collide with it because
  /// card ids live in the payload, never in a key.
  static const String documentId = 'cards';

  final KeyValueStore _store;
  final AccountScope _account;

  /// Durable account identity every card here belongs to.
  String get accountScopeId => _account.durableId;

  /// `contentGuard.rules.<accountScopeId>.cards`
  String get _documentKey =>
      ContentGuardStorageKeys.entry(domain, accountScopeId, documentId);

  /// The stored document byte-for-byte, or null when this scope has none.
  ///
  /// Exists so a caller can answer "has the user edited a card since this
  /// assembly was built?" without decoding: the guard assembly is reused while
  /// its inputs are unchanged, and re-parsing the whole list on every refresh
  /// just to compare it would be work done at the wrong time. A value that is
  /// present but not a string is reported as a fixed marker rather than as
  /// null — absent and corrupt must not fingerprint identically, or repairing
  /// one into the other would not register as a change.
  String? rawDocument() {
    if (!_store.containsKey(_documentKey)) return null;
    final Object? raw = _store.get(_documentKey);
    return raw is String ? raw : '!corrupt';
  }

  /// The stored cards, decoded as far as this build can.
  ///
  /// Synchronous and never throws: the card list is read while a comment list
  /// binds, and a storage failure there must not be able to stop the binding.
  RuleCardDocument read() {
    // Presence is asked first so that a key holding null is reported as corrupt
    // rather than as absent: something wrote that key, and calling it "never
    // saved" would hide a broken write behind an innocent empty state.
    final bool present = _store.containsKey(_documentKey);
    final Object? raw = _store.get(_documentKey);
    if (!present && raw == null) {
      return const RuleCardDocument(
        cards: <RuleCard>[],
        status: RuleCardLoadStatus.absent,
      );
    }
    final List<RuleCard>? cards = raw == null
        ? null
        : RuleCard.decodeList(raw);
    if (cards == null) {
      return const RuleCardDocument(
        cards: <RuleCard>[],
        status: RuleCardLoadStatus.corrupt,
      );
    }
    return RuleCardDocument(cards: cards, status: RuleCardLoadStatus.ok);
  }

  /// Replaces the stored list with [cards].
  ///
  /// Every write in this class ends here, so the cap is enforced in one place
  /// instead of once per caller.
  Future<void> write(List<RuleCard> cards) async {
    if (cards.length > RuleCard.maxCards) {
      throw ArgumentError.value(
        cards.length,
        'cards',
        'at most ${RuleCard.maxCards} cards may be stored',
      );
    }
    await _store.put(_documentKey, RuleCard.encodeList(cards));
  }

  /// Stores [card], replacing the card with its id in place or appending it.
  ///
  /// Replacing in place keeps the user's ordering: a card edited in the settings
  /// form must not jump from its position to the end of the list.
  ///
  /// Does nothing when the document is corrupt: see [_readForWrite].
  Future<void> upsert(RuleCard card) async {
    final RuleCardDocument? document = _readForWrite();
    if (document == null) {
      return;
    }
    final List<RuleCard> next = <RuleCard>[];
    bool replaced = false;
    for (final existing in document.cards) {
      if (existing.id == card.id) {
        next.add(card);
        replaced = true;
      } else {
        next.add(existing);
      }
    }
    if (!replaced) {
      next.add(card);
    }
    await write(next);
  }

  /// Enables or disables [id]. Returns false when no such card is stored.
  ///
  /// A disabled card is kept, not deleted: disabling is "not now", not "forget",
  /// and the settings form has to keep showing it.
  ///
  /// Does nothing when the document is corrupt: see [_readForWrite].
  Future<bool> setEnabled(String id, bool enabled) async {
    final RuleCardDocument? document = _readForWrite();
    if (document == null) {
      return false;
    }
    final List<RuleCard> next = <RuleCard>[];
    bool found = false;
    bool changed = false;
    for (final card in document.cards) {
      if (card.id != id) {
        next.add(card);
        continue;
      }
      found = true;
      if (card.enabled == enabled) {
        next.add(card);
        continue;
      }
      changed = true;
      next.add(
        RuleCard(
          id: card.id,
          enabled: enabled,
          kind: card.kind,
          value: card.value,
          action: card.action,
          label: card.label,
        ),
      );
    }
    if (!found) {
      return false;
    }
    // Already in the requested state: rewriting the same document would be a
    // write the user did not cause, and it would also bump the box's revision.
    if (changed) {
      await write(next);
    }
    return true;
  }

  /// Removes [id] alone. Returns false when no such card is stored.
  ///
  /// Does nothing when the document is corrupt: see [_readForWrite].
  Future<bool> remove(String id) async {
    final RuleCardDocument? document = _readForWrite();
    if (document == null) {
      return false;
    }
    final List<RuleCard> next = <RuleCard>[];
    bool removed = false;
    for (final card in document.cards) {
      if (card.id == id) {
        removed = true;
      } else {
        next.add(card);
      }
    }
    if (!removed) {
      return false;
    }
    await write(next);
    return true;
  }

  /// Forgets every card of this account.
  ///
  /// Deletes the key rather than storing an empty list, so this is safe on a
  /// corrupt document too: nothing readable is being replaced, and a user who
  /// asks to drop their cards is not asking for an empty document to sit on top
  /// of the unreadable one.
  Future<void> clear() async {
    await _store.delete(_documentKey);
  }

  /// The stored document, or null when a write now would destroy it.
  ///
  /// `absent` is not a reason to refuse — there is nothing to lose — while
  /// `corrupt` is exactly that, and the empty card list a corrupt document
  /// reports would otherwise become the value written back.
  RuleCardDocument? _readForWrite() {
    final RuleCardDocument document = read();
    return document.status == RuleCardLoadStatus.corrupt ? null : document;
  }
}
