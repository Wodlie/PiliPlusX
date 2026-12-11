import 'dart:convert' show utf8;

import 'package:hive_ce/hive.dart';

final class AppDeviceProfile {
  factory AppDeviceProfile({
    required String brand,
    required String model,
    required String osver,
  }) => AppDeviceProfile._(
    brand: _normalizeBrand(brand),
    model: _normalizeModel(model),
    osver: _normalizeOsver(osver),
  );

  const AppDeviceProfile._({
    required this.brand,
    required this.model,
    required this.osver,
  });

  final String brand;
  final String model;
  final String osver;

  static const _brandAliases = <String, String>{
    'honor': 'HONOR',
    'huawei honor': 'HONOR',
    'oneplus': 'OnePlus',
    'oppo': 'OPPO',
    'redmi': 'Redmi',
    'samsung': 'Samsung',
    'xiaomi': 'Xiaomi',
  };

  Map<String, dynamic> toJson() => {
    'brand': brand,
    'model': model,
    'osver': osver,
  };

  factory AppDeviceProfile.fromJson(Map json) => AppDeviceProfile(
    brand: json['brand'] as String,
    model: json['model'] as String,
    osver: json['osver'] as String,
  );

  static String _normalizeBrand(String value) {
    final normalized = value.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (normalized.isEmpty) {
      throw ArgumentError.value(
        value,
        'brand',
        'Device brand cannot be empty.',
      );
    }
    return _brandAliases[normalized.toLowerCase()] ?? normalized;
  }

  static String _normalizeModel(String value) {
    final normalized = value
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        .toUpperCase();
    if (normalized.isEmpty) {
      throw ArgumentError.value(
        value,
        'model',
        'Device model cannot be empty.',
      );
    }
    return normalized;
  }

  static String _normalizeOsver(String value) {
    final normalized = value.trim();
    if (!RegExp(r'^\d+(?:\.\d+)?$').hasMatch(normalized)) {
      throw ArgumentError.value(
        value,
        'osver',
        'Device Android version must be a numeric string.',
      );
    }
    return normalized;
  }

  bool get hasGenericPlaceholderFields {
    final normalizedBrand = brand.trim().toLowerCase();
    final normalizedModel = model.trim().toLowerCase();
    return normalizedBrand == 'android' ||
        normalizedModel == 'android' ||
        normalizedModel == 'device' ||
        normalizedModel == 'phone';
  }

  @override
  int get hashCode => Object.hash(brand, model, osver);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AppDeviceProfile &&
          brand == other.brand &&
          model == other.model &&
          osver == other.osver;
}

class AppDeviceProfileAdapter extends TypeAdapter<AppDeviceProfile> {
  @override
  final int typeId = 13;

  @override
  AppDeviceProfile read(BinaryReader reader) {
    final numOfFields = reader.readByte();
    final fields = <int, dynamic>{
      for (int i = 0; i < numOfFields; i++) reader.readByte(): reader.read(),
    };
    return AppDeviceProfile(
      brand: fields[0] as String,
      model: fields[1] as String,
      osver: fields[2] as String,
    );
  }

  @override
  void write(BinaryWriter writer, AppDeviceProfile obj) {
    writer
      ..writeByte(3)
      ..writeByte(0)
      ..write(obj.brand)
      ..writeByte(1)
      ..write(obj.model)
      ..writeByte(2)
      ..write(obj.osver);
  }

  @override
  int get hashCode => typeId.hashCode;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AppDeviceProfileAdapter &&
          runtimeType == other.runtimeType &&
          typeId == other.typeId;
}

final class AppRequestProfile {
  const AppRequestProfile({
    required this.deviceProfile,
    required this.mobiApp,
    required this.platform,
    required this.channel,
    required this.build,
    required this.versionName,
    required this.requestDevice,
    required this.appId,
  });

  final AppDeviceProfile deviceProfile;
  final String mobiApp;
  final String platform;
  final String channel;
  final int build;
  final String versionName;
  final String requestDevice;
  final int appId;

  String get brand => deviceProfile.brand;

  String get model => deviceProfile.model;

  String get osver => deviceProfile.osver;

  AppRequestProfile copyWithDeviceProfile(AppDeviceProfile value) =>
      AppRequestProfile(
        deviceProfile: value,
        mobiApp: mobiApp,
        platform: platform,
        channel: channel,
        build: build,
        versionName: versionName,
        requestDevice: requestDevice,
        appId: appId,
      );
}

abstract final class AppDeviceProfiles {
  static const List<AppDeviceProfile> _curatedPool = [
    AppDeviceProfile._(
      brand: 'Xiaomi',
      model: '23046RP50C',
      osver: '15',
    ),
    AppDeviceProfile._(
      brand: 'HONOR',
      model: 'ELP-AN10',
      osver: '16',
    ),
    AppDeviceProfile._(
      brand: 'Samsung',
      model: 'SM-S9280',
      osver: '16',
    ),
    AppDeviceProfile._(
      brand: 'OnePlus',
      model: 'PJZ110',
      osver: '16',
    ),
    AppDeviceProfile._(
      brand: 'Xiaomi',
      model: '23127PN0CC',
      osver: '14',
    ),
    AppDeviceProfile._(
      brand: 'Samsung',
      model: 'SM-A5560',
      osver: '15',
    ),
  ];

  static const AppDeviceProfile _sharedDevice = AppDeviceProfile._(
    brand: 'Xiaomi',
    model: '23046RP50C',
    osver: '15',
  );

  /// 本地账号身份档案基线（仅用于 Hive 兼容与本地 BUVID 派生，不再用于任何私有请求伪装）。
  static const AppRequestProfile android = AppRequestProfile(
    deviceProfile: _sharedDevice,
    mobiApp: 'android',
    platform: 'android',
    channel: 'master',
    build: 9130500,
    versionName: '9.13.0',
    requestDevice: 'phone',
    appId: 1,
  );

  /// 历史 `android_i` 账号档位兼容定义（仅用于本地身份迁移，不驱动网络请求）。
  static const AppRequestProfile androidIntl = AppRequestProfile(
    deviceProfile: _sharedDevice,
    mobiApp: 'android_i',
    platform: 'android',
    channel: 'master',
    build: 9130300,
    versionName: '6.6.0',
    requestDevice: 'phone',
    appId: 14,
  );

  static AppRequestProfile forMobiApp(String? mobiApp) => switch (mobiApp) {
    'android_i' => androidIntl,
    _ => android,
  };

  static AppDeviceProfile get defaultDeviceProfile =>
      defaultDeviceProfileForOwner('guest');

  static List<AppDeviceProfile> get curatedPool =>
      List.unmodifiable(_curatedPool);

  static AppDeviceProfile defaultDeviceProfileForOwner(String ownerKey) {
    final normalizedOwnerKey = ownerKey.trim().isEmpty
        ? 'guest'
        : ownerKey.trim();
    return _curatedPool[_stableIndex('device-profile:$normalizedOwnerKey')];
  }

  static AppRequestProfile resolve({
    String? ownerKey,
    AppDeviceProfile? deviceProfile,
    AppRequestProfile base = android,
  }) {
    final resolvedDeviceProfile =
        deviceProfile ?? defaultDeviceProfileForOwner(ownerKey ?? 'guest');
    if (identical(resolvedDeviceProfile, base.deviceProfile) ||
        resolvedDeviceProfile == base.deviceProfile) {
      return base;
    }
    return base.copyWithDeviceProfile(resolvedDeviceProfile);
  }

  static int _stableIndex(String seed) {
    var hash = 0x811c9dc5;
    for (final value in utf8.encode(seed)) {
      hash ^= value;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash % _curatedPool.length;
  }
}
