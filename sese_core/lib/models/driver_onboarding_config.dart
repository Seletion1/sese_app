/// Hub-editable compliance switches for driver onboarding, Driver Profile
/// identity verification, and Manage Fleet vehicle registration.
///
/// Persisted at `platformConfig/driverOnboardingConfig` and written ONLY by
/// the `updateDriverOnboardingConfig` Cloud Function (Hub admins). Every
/// switch defaults to `false` so registration stays fast today; the
/// underlying upload rows / AI checks are never deleted from code — flipping
/// a switch ON in the Hub re-enables the requirement live, with no redeploy.
///
/// The server (`functions/src/driverOnboardingConfig.ts`) mirrors these
/// exact keys and defaults so client UI gating and AI approval gating can
/// never disagree.
class DriverOnboardingConfig {
  /// Firestore collection / document holding the switches.
  static const String collection = 'platformConfig';
  static const String documentId = 'driverOnboardingConfig';

  // Stable Firestore keys (shared with Hub + Cloud Functions).
  static const String keyRequireIdBackPhoto = 'requireIdBackPhoto';
  static const String keyRequireSeparateDriverLicense =
      'requireSeparateDriverLicense';
  static const String keyRequireVehicleLicense = 'requireVehicleLicense';
  static const String keyRequireVehicleInsurance = 'requireVehicleInsurance';
  static const String keyRequireRoadworthiness = 'requireRoadworthiness';
  static const String keyRequireFullInspectionPhotos =
      'requireFullInspectionPhotos';

  /// Government ID back photo. OFF → front photo only.
  final bool requireIdBackPhoto;

  /// Separate Driver's License section (number + front/back photos) in
  /// addition to the Government ID. OFF → never asked twice.
  final bool requireSeparateDriverLicense;

  /// Vehicle License upload (+ expiry) in Manage Fleet.
  final bool requireVehicleLicense;

  /// Insurance Certificate upload (+ expiry) in Manage Fleet.
  final bool requireVehicleInsurance;

  /// Roadworthiness Certificate upload (+ expiry) in Manage Fleet.
  final bool requireRoadworthiness;

  /// Full inspection angle set (sides, interior). OFF → minimal plate
  /// photos only: Front + Back for 4-wheelers, Back only for 2/3-wheelers.
  final bool requireFullInspectionPhotos;

  const DriverOnboardingConfig({
    this.requireIdBackPhoto = false,
    this.requireSeparateDriverLicense = false,
    this.requireVehicleLicense = false,
    this.requireVehicleInsurance = false,
    this.requireRoadworthiness = false,
    this.requireFullInspectionPhotos = false,
  });

  /// All switches OFF — the fast-registration default.
  static const DriverOnboardingConfig defaults = DriverOnboardingConfig();

  /// Every requirement ON — the legacy full-compliance contract. Used by the
  /// Hub verification desk / tests that must see every possible slot.
  static const DriverOnboardingConfig fullCompliance = DriverOnboardingConfig(
    requireIdBackPhoto: true,
    requireSeparateDriverLicense: true,
    requireVehicleLicense: true,
    requireVehicleInsurance: true,
    requireRoadworthiness: true,
    requireFullInspectionPhotos: true,
  );

  /// Tolerant parser: anything other than a literal `true` is OFF, so a
  /// missing doc / malformed field can never silently add friction.
  factory DriverOnboardingConfig.fromMap(Map<String, dynamic>? map) {
    final m = map ?? const <String, dynamic>{};
    bool b(String k) => m[k] == true;
    return DriverOnboardingConfig(
      requireIdBackPhoto: b(keyRequireIdBackPhoto),
      requireSeparateDriverLicense: b(keyRequireSeparateDriverLicense),
      requireVehicleLicense: b(keyRequireVehicleLicense),
      requireVehicleInsurance: b(keyRequireVehicleInsurance),
      requireRoadworthiness: b(keyRequireRoadworthiness),
      requireFullInspectionPhotos: b(keyRequireFullInspectionPhotos),
    );
  }

  Map<String, dynamic> toMap() => {
        keyRequireIdBackPhoto: requireIdBackPhoto,
        keyRequireSeparateDriverLicense: requireSeparateDriverLicense,
        keyRequireVehicleLicense: requireVehicleLicense,
        keyRequireVehicleInsurance: requireVehicleInsurance,
        keyRequireRoadworthiness: requireRoadworthiness,
        keyRequireFullInspectionPhotos: requireFullInspectionPhotos,
      };

  DriverOnboardingConfig copyWith({
    bool? requireIdBackPhoto,
    bool? requireSeparateDriverLicense,
    bool? requireVehicleLicense,
    bool? requireVehicleInsurance,
    bool? requireRoadworthiness,
    bool? requireFullInspectionPhotos,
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
      other.requireFullInspectionPhotos == requireFullInspectionPhotos;

  @override
  int get hashCode => Object.hash(
        requireIdBackPhoto,
        requireSeparateDriverLicense,
        requireVehicleLicense,
        requireVehicleInsurance,
        requireRoadworthiness,
        requireFullInspectionPhotos,
      );
}
