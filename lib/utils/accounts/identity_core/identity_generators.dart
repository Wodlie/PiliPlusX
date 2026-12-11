import 'dart:convert' show ascii, utf8;

import 'package:PiliPlus/utils/accounts/identity_core/identity_contracts.dart';
import 'package:PiliPlus/utils/accounts/identity_core/identity_owner.dart';
import 'package:PiliPlus/utils/accounts/identity_core/identity_profile.dart';
import 'package:crypto/crypto.dart' show md5, sha256;

final class IdentityCoreGenerationContext implements IdentityGenerationContext {
  const IdentityCoreGenerationContext({
    required this.owner,
    this.storedProfile,
  });

  @override
  final IdentityOwnerKey owner;

  @override
  final IdentityProfileView? storedProfile;
}

final class IdentityCoreProfileValidator
    implements IdentityProfileValidator<IdentityCoreProfile> {
  const IdentityCoreProfileValidator();

  @override
  IdentityValidationResult validate(IdentityCoreProfile profile) {
    final ownerKey = profile.owner.key.trim();
    if (ownerKey.isEmpty) {
      return const IdentityValidationResult.invalid(
        'Identity core profile requires a non-empty owner key.',
      );
    }
    return IdentityCoreGenerators.validateBuvid(profile.buvid);
  }
}

final class IdentityCoreProfileGenerator
    implements IdentityProfileGenerator<IdentityCoreProfile> {
  const IdentityCoreProfileGenerator();

  static const _validator = IdentityCoreProfileValidator();

  @override
  IdentityCoreProfile generate(IdentityGenerationContext context) {
    final storedProfile = context.storedProfile;
    if (storedProfile != null && storedProfile.owner.key == context.owner.key) {
      final profile = IdentityCoreProfile(
        owner: context.owner,
        buvid: storedProfile.buvid,
      );
      if (_validator.validate(profile).isValid) {
        return profile;
      }
    }

    return IdentityCoreProfile(
      owner: context.owner,
      buvid: IdentityCoreGenerators.generateBuvidForOwner(context.owner),
    );
  }
}

abstract final class IdentityCoreGenerators {
  static const _defaultBuvidPrefix = 'XY';
  static const _buvidPrefixes = {
    'XX',
    'XU',
    'XZ',
    'XW',
    'XY',
    'XG',
    'XF',
  };

  static final RegExp buvidRegExp = RegExp(r'^X[A-Z][0-9A-F]{35}$');
  static final RegExp buvid3RegExp = RegExp(r'^[0-9A-F]{32}\d{5}infoc$');

  static String generateBuvid({String prefix = _defaultBuvidPrefix}) {
    return generateBuvidForOwner(
      const IdentityOwnerKey.guest(),
      prefix: prefix,
    );
  }

  static String generateBuvidForOwner(
    IdentityOwnerKey owner, {
    String prefix = _defaultBuvidPrefix,
  }) {
    return deriveBuvidFromSeed('buvid:${owner.key}', prefix: prefix);
  }

  static String deriveBuvidFromSeed(
    String rawId, {
    String prefix = _defaultBuvidPrefix,
  }) {
    final normalizedPrefix = _normalizeBuvidPrefix(prefix);
    final normalizedId = rawId
        .replaceAll(RegExp(r'[^0-9A-Za-z]'), '')
        .toUpperCase();
    if (normalizedId.isEmpty) {
      throw ArgumentError.value(
        rawId,
        'rawId',
        'BUVID seed must contain at least one ASCII letter or digit.',
      );
    }

    final digest = md5
        .convert(ascii.encode(normalizedId))
        .toString()
        .toUpperCase();
    final extracted = '${digest[2]}${digest[12]}${digest[22]}';
    return '$normalizedPrefix$extracted$digest';
  }

  static IdentityValidationResult validateBuvid(String buvid) {
    final normalized = buvid.trim().toUpperCase();
    if (!buvidRegExp.hasMatch(normalized)) {
      return const IdentityValidationResult.invalid(
        'BUVID must be uppercase and 37 characters long.',
      );
    }

    final prefix = normalized.substring(0, 2);
    if (!_buvidPrefixes.contains(prefix)) {
      return IdentityValidationResult.invalid(
        'Unsupported BUVID prefix: $prefix.',
      );
    }

    final md5Body = normalized.substring(5);
    final expectedExtract = '${md5Body[2]}${md5Body[12]}${md5Body[22]}';
    if (normalized.substring(2, 5) != expectedExtract) {
      return const IdentityValidationResult.invalid(
        'BUVID extracted checksum characters do not match the MD5 body.',
      );
    }

    return const IdentityValidationResult.valid();
  }

  static String generateBuvid3() {
    return '${_randomUpperHex(32)}${_randomDigits(5)}infoc';
  }

  static IdentityValidationResult validateBuvid3(String buvid3) {
    return buvid3RegExp.hasMatch(buvid3)
        ? const IdentityValidationResult.valid()
        : const IdentityValidationResult.invalid(
            'buvid3 must match 32 uppercase hex chars + 5 digits + infoc.',
          );
  }

  static String _normalizeBuvidPrefix(String prefix) {
    final normalized = prefix.trim().toUpperCase();
    if (!_buvidPrefixes.contains(normalized)) {
      throw ArgumentError.value(
        prefix,
        'prefix',
        'BUVID prefix must be one of ${_buvidPrefixes.join(', ')}.',
      );
    }
    return normalized;
  }

  static List<int> _seedBytes(String seed) =>
      sha256.convert(utf8.encode(seed)).bytes;

  static int _randomCounter = 0;

  static String _randomUpperHex(int length) {
    return _randomFromAlphabet(length, '0123456789ABCDEF');
  }

  static String _randomDigits(int length) {
    return _randomFromAlphabet(length, '0123456789');
  }

  static String _randomFromAlphabet(int length, String alphabet) {
    final codeUnits = alphabet.codeUnits;
    final buffer = StringBuffer();
    for (var index = 0; index < length; index++) {
      buffer.writeCharCode(
        codeUnits[_secureishIndex(length: codeUnits.length, salt: index)],
      );
    }
    return buffer.toString();
  }

  static int _secureishIndex({required int length, required int salt}) {
    final bytes = _seedBytes(
      'random:$salt:${_randomCounter++}:${DateTime.now().microsecondsSinceEpoch}',
    );
    return bytes[salt % bytes.length] % length;
  }
}
