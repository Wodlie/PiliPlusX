/// Namespaced storage keys for every ContentGuard artifact.
///
/// Key shape is `contentGuard.<domain>.<accountScopeId>.<id>`. Call sites never
/// concatenate key strings themselves: every key goes through [entry], and
/// every prefix scan through [prefix] / [idOf], so a typo cannot silently
/// write into another domain or another account.
library;

/// Key builder. Account scope is an opaque digest (see `AccountScope.id`).
abstract final class ContentGuardStorageKeys {
  /// Root namespace; nothing else in the shared box may start with this.
  static const String root = 'contentGuard';

  /// Segment separator.
  static const String separator = '.';

  /// Name of the dedicated Hive box this namespace lives in.
  ///
  /// ContentGuard owns a box of its own instead of sharing `localCache`: that box
  /// is a discardable cache (evicted, compacted and cleared wholesale), while an
  /// account's ledger and its accepted/rejected decisions are durable state. One
  /// box for both makes a cache reset delete records it never owned.
  static const String boxName = 'contentGuard';

  /// Prefix shared by this box's own control state, never by a record.
  ///
  /// `_meta` is not a domain: nothing under it is scoped to an account, nothing
  /// under it goes through [entry], and every scan over [root] must exclude it.
  /// One definition, so a control key added later is excluded by construction
  /// instead of by remembering to add it to each scan.
  static const String metaPrefix = '$root${separator}_meta${separator}';

  /// Move-control key, written into the **target** box only.
  ///
  /// Not a namespace member: it carries no separator suffix and is excluded from
  /// every source scan, so it can never be mistaken for a `contentGuard.*` entry
  /// that still needs importing.
  static const String boxMoveMarker =
      'contentGuard._meta.boxMove.localCache.v1';

  /// API key for the user-configured AI endpoint; written into this box only.
  ///
  /// `_meta` is not a domain: this key carries no account scope, never goes
  /// through [entry], and lives here instead of in `setting` because
  /// `GStorage.exportAllSettings()` exports `setting` — a key that a WebDAV
  /// backup can carry off the device is not a secret. It is also not
  /// `SettingBoxKey.aiSummaryApiKey`: that key is inside `setting` and is
  /// therefore exported today.
  ///
  /// Must be excluded by every scan over the `contentGuard.` prefix, the same way
  /// [boxMoveMarker] is: it is control state of this box, not a record.
  static const String aiApiKey = 'contentGuard._meta.aiApiKey';

  /// Copy of every source key is complete; the source has not been pruned yet.
  static const String boxMoveCopying = 'copying';

  /// Copy finished — a resumed pass only runs the prune stage.
  static const String boxMoveCopied = 'copied';

  /// Prune finished; nothing is left to do for this source box.
  static const String boxMoveDone = 'done';

  static const String rules = 'rules';
  static const String operators = 'operators';
  static const String decisions = 'decisions';
  static const String violations = 'violations';
  static const String suggestions = 'suggestions';
  static const String feedback = 'feedback';
  static const String profiles = 'profiles';
  static const String mediaFeatures = 'mediaFeatures';
  static const String models = 'models';
  static const String secrets = 'secrets';

  /// Every domain this layer is allowed to write.
  static const List<String> domains = <String>[
    rules,
    operators,
    decisions,
    violations,
    suggestions,
    feedback,
    profiles,
    mediaFeatures,
    models,
    secrets,
  ];

  /// `contentGuard.<domain>.<accountScopeId>`
  static String domain(String domain, String accountScopeId) {
    _checkSegment(domain, 'domain');
    _checkSegment(accountScopeId, 'accountScopeId');
    return '$root$separator$domain$separator$accountScopeId';
  }

  /// `contentGuard.<domain>.<accountScopeId>.` — the scan prefix for [domain].
  static String prefix(String domain, String accountScopeId) =>
      '${ContentGuardStorageKeys.domain(domain, accountScopeId)}$separator';

  /// `contentGuard.<domain>.<accountScopeId>.<id>`
  static String entry(String domain, String accountScopeId, String id) {
    _checkSegment(id, 'id');
    return '${prefix(domain, accountScopeId)}$id';
  }

  /// Extracts `id` from [key], or `null` when [key] is not inside this scope.
  static String? idOf(String domain, String accountScopeId, String key) {
    final head = prefix(domain, accountScopeId);
    if (!key.startsWith(head)) {
      return null;
    }
    final id = key.substring(head.length);
    return id.isEmpty ? null : id;
  }

  /// Throws [ArgumentError] for anything that would break the key shape.
  static void _checkSegment(String value, String label) {
    if (value.isEmpty) {
      throw ArgumentError.value(value, label, 'must not be empty');
    }
    if (value.contains(separator)) {
      throw ArgumentError.value(
        value,
        label,
        'must not contain the key separator "$separator"',
      );
    }
  }
}
