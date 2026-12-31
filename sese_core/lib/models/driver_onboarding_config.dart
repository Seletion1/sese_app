/// Hub-editable compliance & risk-based face-check switches for driver
/// onboarding, Driver Profile identity verification, Manage Fleet vehicle
/// registration, and shift security checks.
///
/// Persisted at `platformConfig/driverOnboardingConfig` and written ONLY by
/// the `updateDriverOnboardingConfig` Cloud Function (Hub admins). Every
/// extra document switch defaults to `false` so registration stays fast today,
/// while risk-based face verification defaults to `true` to protect accounts
/// across device swaps without locking drivers to one phone.
///
/// The server (`functions/src/driverOnboardingConfig.ts`) and native Swift iOS
/// (`seseRide/seseRide/Models/DriverVerification.swift`) mirror these exact
/// keys and defaults.
class DriverOnboardingConfig {
  /// Firestore collection / document holding the switches.
  static const String collection = 'platformConfig';
  static const String documentId = 'driverOnboardingConfig';

  // Compliance switches (default false)
  static const String keyRequireIdBackPhoto = 'requireIdBackPhoto';
  static const String keyRequireSeparateDriverLicense =
      'requireSeparateDriverLicense';
  static const String keyRequireVehicleLicense = 'requireVehicleLicense';
  static const String keyRequireVehicleInsurance = 'requireVehicleInsurance';
  static const String keyRequireRoadworthiness = 'requireRoadworthiness';
  static const String keyRequireFullInspectionPhotos =
      'requireFullInspectionPhotos';

  // Risk-based instant face verification switches (default true)
  static const String keyEnableRiskFaceCheck = 'enableRiskFaceCheck';
  static const String keyTriggerOnDeviceSwitch = 'triggerOnDeviceSwitch';
  static const String keyTriggerAfterInactiveDays = 'triggerAfterInactiveDays';
  static const String keyTriggerOnUnusualZone = 'triggerOnUnusualZone';
  static const String keyUnusualZoneRadiusKm = 'unusualZoneRadiusKm';
  static const String keyTriggerOnHighUnpaidBalance =
      'triggerOnHighUnpaidBalance';
  static const String keyHighUnpaidBalanceThreshold =
      'highUnpaidBalanceThreshold';
  static const String keyTriggerOnUnusualDeliveryDelay =
      'triggerOnUnusualDeliveryDelay';
  static const String keyUnusualDeliveryDelayMinutes =
      'unusualDeliveryDelayMinutes';
  static const String keyCooldownHours = 'cooldownHours';

  final bool requireIdBackPhoto;
  final bool requireSeparateDriverLicense;
  final bool requireVehicleLicense;
  final bool requireVehicleInsurance;
  final bool requireRoadworthiness;
  final bool requireFullInspectionPhotos;

  final bool enableRiskFaceCheck;
  final bool triggerOnDeviceSwitch;
  final int triggerAfterInactiveDays;
  final bool triggerOnUnusualZone;
  final int unusualZoneRadiusKm;
  final bool triggerOnHighUnpaidBalance;
  final int highUnpaidBalanceThreshold;
  final bool triggerOnUnusualDeliveryDelay;
  final int unusualDeliveryDelayMinutes;
  final int cooldownHours;

  const DriverOnboardingConfig({
    this.requireIdBackPhoto = false,
    this.requireSeparateDriverLicense = false,
    this.requireVehicleLicense = false,
    this.requireVehicleInsurance = false,
    this.requireRoadworthiness = false,
    this.requireFullInspectionPhotos = false,
    this.enableRiskFaceCheck = true,
    this.triggerOnDeviceSwitch = true,
    this.triggerAfterInactiveDays = 3,
    this.triggerOnUnusualZone = true,
    this.unusualZoneRadiusKm = 40,
    this.triggerOnHighUnpaidBalance = true,
    this.highUnpaidBalanceThreshold = 15000,
    this.triggerOnUnusualDeliveryDelay = true,
    this.unusualDeliveryDelayMinutes = 90,
    this.cooldownHours = 12,
  });

  static const DriverOnboardingConfig defaults = DriverOnboardingConfig();

  static const DriverOnboardingConfig fullCompliance = DriverOnboardingConfig(
    requireIdBackPhoto: true,
    requireSeparateDriverLicense: true,
    requireVehicleLicense: true,
    requireVehicleInsurance: true,
    requireRoadworthiness: true,
    requireFullInspectionPhotos: true,
  );

  static int _clampInt(dynamic raw, int fallback, int min, int max) {
    final n = raw is num ? raw.round() : int.tryParse('${raw ?? ''}');
    if (n == null) return fallback;
    return n.clamp(min, max);
  }

  factory DriverOnboardingConfig.fromMap(Map<String, dynamic>? map) {
    final m = map ?? const <String, dynamic>{};
    bool optIn(String k) => m[k] == true;
    bool optOut(String k) => m[k] != false;
    return DriverOnboardingConfig(
      requireIdBackPhoto: optIn(keyRequireIdBackPhoto),
      requireSeparateDriverLicense: optIn(keyRequireSeparateDriverLicense),
      requireVehicleLicense: optIn(keyRequireVehicleLicense),
      requireVehicleInsurance: optIn(keyRequireVehicleInsurance),
      requireRoadworthiness: optIn(keyRequireRoadworthiness),
      requireFullInspectionPhotos: optIn(keyRequireFullInspectionPhotos),
      enableRiskFaceCheck: optOut(keyEnableRiskFaceCheck),
      triggerOnDeviceSwitch: optOut(keyTriggerOnDeviceSwitch),
      triggerAfterInactiveDays:
          _clampInt(m[keyTriggerAfterInactiveDays], 3, 0, 90),
      triggerOnUnusualZone: optOut(keyTriggerOnUnusualZone),
      unusualZoneRadiusKm: _clampInt(m[keyUnusualZoneRadiusKm], 40, 5, 500),
      triggerOnHighUnpaidBalance: optOut(keyTriggerOnHighUnpaidBalance),
      highUnpaidBalanceThreshold:
          _clampInt(m[keyHighUnpaidBalanceThreshold], 15000, 1000, 1000000),
      triggerOnUnusualDeliveryDelay: optOut(keyTriggerOnUnusualDeliveryDelay),
      unusualDeliveryDelayMinutes:
          _clampInt(m[keyUnusualDeliveryDelayMinutes], 90, 30, 600),
      cooldownHours: _clampInt(m[keyCooldownHours], 12, 1, 168),
    );
  }

  Map<String, dynamic> toMap() => {
        keyRequireIdBackPhoto: requireIdBackPhoto,
        keyRequireSeparateDriverLicense: requireSeparateDriverLicense,
        keyRequireVehicleLicense: requireVehicleLicense,
        keyRequireVehicleInsurance: requireVehicleInsurance,
        keyRequireRoadworthiness: requireRoadworthiness,
        keyRequireFullInspectionPhotos: requireFullInspectionPhotos,
        keyEnableRiskFaceCheck: enableRiskFaceCheck,
        keyTriggerOnDeviceSwitch: triggerOnDeviceSwitch,
        keyTriggerAfterInactiveDays: triggerAfterInactiveDays,
        keyTriggerOnUnusualZone: triggerOnUnusualZone,
        keyUnusualZoneRadiusKm: unusualZoneRadiusKm,
        keyTriggerOnHighUnpaidBalance: triggerOnHighUnpaidBalance,
        keyHighUnpaidBalanceThreshold: highUnpaidBalanceThreshold,
        keyTriggerOnUnusualDeliveryDelay: triggerOnUnusualDeliveryDelay,
        keyUnusualDeliveryDelayMinutes: unusualDeliveryDelayMinutes,
        keyCooldownHours: cooldownHours,
      };

  DriverOnboardingConfig copyWith({
    bool? requireIdBackPhoto,
    bool? requireSeparateDriverLicense,
    bool? requireVehicleLicense,
    bool? requireVehicleInsurance,
    bool? requireRoadworthiness,
    bool? requireFullInspectionPhotos,
    bool? enableRiskFaceCheck,
    bool? triggerOnDeviceSwitch,
    int? triggerAfterInactiveDays,
    bool? triggerOnUnusualZone,
    int? unusualZoneRadiusKm,
    bool? triggerOnHighUnpaidBalance,
    int? highUnpaidBalanceThreshold,
    bool? triggerOnUnusualDeliveryDelay,
    int? unusualDeliveryDelayMinutes,
    int? cooldownHours,
  }) {
    return DriverOnboardingConfig(
      requireIdBackPhoto: requireIdBackPhoto ?? this.requireIdBackPhoto,
      requireSeparateDriverLicense:
          requireSeparateDriverLicense ?? this.requireSeparateDriverLicense,
      requireVehicleLicense:
          requireVehicleLicense ?? this.requireVehicleLicense,
      requireVehicleInsurance:
          requireVehicleInsurance ?? this.requireVehicleInsurance,
      requireRoadworthiness:
          requireRoadworthiness ?? this.requireRoadworthiness,
      requireFullInspectionPhotos:
          requireFullInspectionPhotos ?? this.requireFullInspectionPhotos,
      enableRiskFaceCheck: enableRiskFaceCheck ?? this.enableRiskFaceCheck,
      triggerOnDeviceSwitch:
          triggerOnDeviceSwitch ?? this.triggerOnDeviceSwitch,
      triggerAfterInactiveDays:
          triggerAfterInactiveDays ?? this.triggerAfterInactiveDays,
      triggerOnUnusualZone: triggerOnUnusualZone ?? this.triggerOnUnusualZone,
      unusualZoneRadiusKm: unusualZoneRadiusKm ?? this.unusualZoneRadiusKm,
      triggerOnHighUnpaidBalance:
          triggerOnHighUnpaidBalance ?? this.triggerOnHighUnpaidBalance,
      highUnpaidBalanceThreshold:
          highUnpaidBalanceThreshold ?? this.highUnpaidBalanceThreshold,
      triggerOnUnusualDeliveryDelay:
          triggerOnUnusualDeliveryDelay ?? this.triggerOnUnusualDeliveryDelay,
      unusualDeliveryDelayMinutes:
          unusualDeliveryDelayMinutes ?? this.unusualDeliveryDelayMinutes,
      cooldownHours: cooldownHours ?? this.cooldownHours,
    );
  }

  /// Whether the separate Driver's License section should be shown for the
  /// chosen Government ID type. Picking "Driver's License" as the ID never
  /// prompts for it a second time, regardless of the switch.
  bool shouldAskSeparateDriverLicense(String idType) {
    if (!requireSeparateDriverLicense) return false;
    final t = idType.trim().toLowerCase().replaceAll('’', "'");
    return !(t == "driver's license" ||
        t == 'drivers license' ||
        t == 'driver license' ||
        t == 'drivers_license');
  }

  @override
  bool operator ==(Object other) =>
      other is DriverOnboardingConfig &&
      other.requireIdBackPhoto == requireIdBackPhoto &&
      other.requireSeparateDriverLicense == requireSeparateDriverLicense &&
      other.requireVehicleLicense == requireVehicleLicense &&
      other.requireVehicleInsurance == requireVehicleInsurance &&
      other.requireRoadworthiness == requireRoadworthiness &&
      other.requireFullInspectionPhotos == requireFullInspectionPhotos &&
      other.enableRiskFaceCheck == enableRiskFaceCheck &&
      other.triggerOnDeviceSwitch == triggerOnDeviceSwitch &&
      other.triggerAfterInactiveDays == triggerAfterInactiveDays &&
      other.triggerOnUnusualZone == triggerOnUnusualZone &&
      other.unusualZoneRadiusKm == unusualZoneRadiusKm &&
      other.triggerOnHighUnpaidBalance == triggerOnHighUnpaidBalance &&
      other.highUnpaidBalanceThreshold == highUnpaidBalanceThreshold &&
      other.triggerOnUnusualDeliveryDelay == triggerOnUnusualDeliveryDelay &&
      other.unusualDeliveryDelayMinutes == unusualDeliveryDelayMinutes &&
      other.cooldownHours == cooldownHours;

  @override
  int get hashCode => Object.hash(
        requireIdBackPhoto,
        requireSeparateDriverLicense,
        requireVehicleLicense,
        requireVehicleInsurance,
        requireRoadworthiness,
        requireFullInspectionPhotos,
        enableRiskFaceCheck,
        triggerOnDeviceSwitch,
        triggerAfterInactiveDays,
        triggerOnUnusualZone,
        unusualZoneRadiusKm,
        triggerOnHighUnpaidBalance,
        highUnpaidBalanceThreshold,
        triggerOnUnusualDeliveryDelay,
        unusualDeliveryDelayMinutes,
        cooldownHours,
      );
}
