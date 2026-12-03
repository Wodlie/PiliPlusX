/// The one credential this slice stores: the API key of the user's endpoint.
///
/// Pure Dart on purpose — the only imports are the store contract and the key
/// constants, both Flutter-, get- and Hive-free, so the read paths can be
/// exercised by a plain `dart` check over an in-memory store.
///
/// ## Why the key is not a setting
///
/// `GStorage.exportAllSettings()` exports the whole `setting` box (and the
/// WebDAV backup reuses that same payload), so anything stored there leaves the
/// device on a backup. Configuration the user typed is fine to export; the key
/// is not, so it lives in the dedicated ContentGuard box, which no export
/// reads. It is also not `SettingBoxKey.aiSummaryApiKey`, which is inside
/// `setting` and is therefore exported today.
///
/// ## The key never leaves this layer as a string
///
/// [read] returns it to the caller that is about to build a request header, and
/// nothing else: no `toString`, no logging, no exception message, and no
/// UI-facing string is derived from it here.
library;

import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';

/// Read/write access to the AI endpoint's API key.
abstract final class AiCredentials {
  /// The trimmed key, or null when nothing usable is stored.
  ///
  /// A blank value reads as "no key" rather than as a configured key with an
  /// empty string: an empty `Authorization` header is not the same request as
  /// no header, and the caller decides the difference by this one answer.
  static String? read(KeyValueStore store) {
    final value = store.get(ContentGuardStorageKeys.aiApiKey);
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Stores [apiKey] trimmed; blank is the same thing as [clear].
  ///
  /// Blank-means-clear is the contract, not a convenience: it keeps "the user
  /// emptied the field" and "the user removed the key" from being two states,
  /// one of which no path would ever clean up.
  static Future<void> write(KeyValueStore store, String apiKey) async {
    final trimmed = apiKey.trim();
    if (trimmed.isEmpty) {
      await clear(store);
      return;
    }
    await store.put(ContentGuardStorageKeys.aiApiKey, trimmed);
  }

  /// Removes the stored key; safe to call when none is stored.
  static Future<void> clear(KeyValueStore store) =>
      store.delete(ContentGuardStorageKeys.aiApiKey);

  /// Whether [store] holds a usable key.
  ///
  /// Takes the store as a parameter rather than reading a global box: the
  /// caller owns the box handle (and its null-when-unopened degradation), and
  /// this layer must stay unaware of Hive.
  static bool isConfigured(KeyValueStore store) => read(store) != null;
}
