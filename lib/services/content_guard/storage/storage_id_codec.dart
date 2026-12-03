/// The single spelling of a ContentGuard key segment.
///
/// Every domain that has to put a platform id — or a pair of them — into a
/// storage key goes through this class, so one id has exactly one key spelling:
/// violations escape a comment id, feedback escapes a `(targetKind, targetId)`
/// pair, and neither keeps a private copy of the escape that could drift from
/// the other. It lives in `storage/` rather than in either domain because both
/// are consumers of it, not owners.
library;

import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';

/// Escapes an arbitrary id so it is safe as one [ContentGuardStorageKeys]
/// segment.
///
/// Only the separator itself and the escape character are encoded, so a plain
/// comment id stays readable in the box while a dotted one cannot forge a key
/// path.
abstract final class StorageIdCodec {
  static const int _escapeRune = 0x25; // '%'
  static const int _separatorRune =
      0x2E; // '.' — ContentGuardStorageKeys.separator

  /// Separator used by [encodePair]; equals the storage key separator, which the
  /// outer [encode] escapes.
  static const String separator = ContentGuardStorageKeys.separator;

  /// Encodes [raw]. Throws [ArgumentError] for a blank id: an empty segment
  /// would collapse two different entries onto one key.
  static String encode(String raw) {
    if (raw.isEmpty) {
      throw ArgumentError.value(raw, 'raw', 'must not be empty');
    }
    final buffer = StringBuffer();
    for (final rune in raw.runes) {
      if (rune == _escapeRune || rune == _separatorRune) {
        buffer.write('%');
        buffer.write(rune.toRadixString(16).toUpperCase().padLeft(2, '0'));
      } else {
        buffer.writeCharCode(rune);
      }
    }
    return buffer.toString();
  }

  /// Joins two escaped ids into one key segment that is still dot-free.
  ///
  /// The pair separator is itself escaped away, so `('a.b', 'c')` and
  /// `('a', 'b.c')` stay two different segments — the collision a naive
  /// `a + '.' + b` would produce.
  static String encodePair(String first, String second) =>
      encode('${encode(first)}$separator${encode(second)}');

  /// Reverses [encodePair]; returns null unless the segment holds exactly one
  /// separator, i.e. unless it really was produced by [encodePair].
  static (String, String)? decodePair(String encoded) {
    final joined = decode(encoded);
    final index = joined.indexOf(separator);
    if (index < 0 || joined.indexOf(separator, index + 1) >= 0) {
      return null;
    }
    return (
      decode(joined.substring(0, index)),
      decode(joined.substring(index + 1)),
    );
  }

  /// Reverses [encode]; returns the input unchanged when it holds no escapes.
  static String decode(String encoded) {
    if (!encoded.contains('%')) {
      return encoded;
    }
    final runes = encoded.runes.toList();
    final buffer = StringBuffer();
    for (var i = 0; i < runes.length; i++) {
      final rune = runes[i];
      if (rune != _escapeRune) {
        buffer.writeCharCode(rune);
        continue;
      }
      if (i + 2 >= runes.length) {
        return encoded;
      }
      final hex = String.fromCharCodes(<int>[runes[i + 1], runes[i + 2]]);
      final value = int.tryParse(hex, radix: 16);
      if (value == null) {
        return encoded;
      }
      buffer.writeCharCode(value);
      i += 2;
    }
    return buffer.toString();
  }
}
