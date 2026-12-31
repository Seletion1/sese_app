import 'package:cloud_firestore/cloud_firestore.dart';

import 'driver_onboarding_config.dart';

DateTime? _parseReadinessDate(dynamic raw) {
  if (raw == null) return null;
  if (raw is Timestamp) return raw.toDate();
  if (raw is DateTime) return raw;
  if (raw is int) return DateTime.fromMillisecondsSinceEpoch(raw);
  if (raw is num) return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
  if (raw is String) return DateTime.tryParse(raw);
  return null;
}

/// Global admin-managed config stored at `appConfig/driverReadiness`.
/// 1-to-1 Dart mirror of `DriverReadinessConfig` in `seseRide/seseRide/Models/DriverReadiness.swift`.
class DriverReadinessConfig {
  static const List<String> defaultSampleCustomerNames = [
    'Amina O.',
    'Chinedu K.',
    'Tunde B.',
    'Zainab M.',
    'Emeka A.',
    'Funke D.',
  ];

  static const String defaultPickupLabel =
      'Your Current Location (Practice Pickup)';
  static const String defaultDropoffLabel =
      'Your Current Location (Practice Drop-off)';

  final bool enabled;
  final int acceptTimeoutSeconds;
  final int retryCooldownSeconds;
  final int maxConsecutiveAutoRetries;
  final bool requireWalletCheck;
  final List<String> sampleCustomerNames;
  final String samplePickupLabel;
  final String sampleDropoffLabel;

  static const DriverReadinessConfig defaults = DriverReadinessConfig();

  const DriverReadinessConfig({
    this.enabled = true,
    this.acceptTimeoutSeconds = 30,
    this.retryCooldownSeconds = 120,
    this.maxConsecutiveAutoRetries = 3,
    this.requireWalletCheck = true,
    this.sampleCustomerNames = defaultSampleCustomerNames,
    this.samplePickupLabel = defaultPickupLabel,
    this.sampleDropoffLabel = defaultDropoffLabel,
  });

  DriverReadinessConfig copyWith({
    bool? enabled,
    int? acceptTimeoutSeconds,
    int? retryCooldownSeconds,
    int? maxConsecutiveAutoRetries,
    bool? requireWalletCheck,
    List<String>? sampleCustomerNames,
    String? samplePickupLabel,
    String? sampleDropoffLabel,
  }) {
    return DriverReadinessConfig(
      enabled: enabled ?? this.enabled,
      acceptTimeoutSeconds: acceptTimeoutSeconds ?? this.acceptTimeoutSeconds,
      retryCooldownSeconds: retryCooldownSeconds ?? this.retryCooldownSeconds,
      maxConsecutiveAutoRetries:
          maxConsecutiveAutoRetries ?? this.maxConsecutiveAutoRetries,
      requireWalletCheck: requireWalletCheck ?? this.requireWalletCheck,
      sampleCustomerNames: sampleCustomerNames ?? this.sampleCustomerNames,
      samplePickupLabel: samplePickupLabel ?? this.samplePickupLabel,
      sampleDropoffLabel: sampleDropoffLabel ?? this.sampleDropoffLabel,
    );
  }

  factory DriverReadinessConfig.fromMap(Map<String, dynamic>? map) {
    if (map == null) return const DriverReadinessConfig();
    final rawNames = map['sampleCustomerNames'];
    final names = rawNames is List
        ? rawNames
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : <String>[];
    final timeout = map['acceptTimeoutSeconds'] is num
        ? (map['acceptTimeoutSeconds'] as num).round().clamp(10, 120)
        : 30;
    final cooldown = map['retryCooldownSeconds'] is num
        ? (map['retryCooldownSeconds'] as num).round().clamp(10, 3600)
        : 120;
    final maxRetries = map['maxConsecutiveAutoRetries'] is num
        ? (map['maxConsecutiveAutoRetries'] as num).round().clamp(1, 10)
        : 3;
    final pickup = (map['samplePickupLabel'] ?? '').toString().trim();
    final dropoff = (map['sampleDropoffLabel'] ?? '').toString().trim();
    return DriverReadinessConfig(
      enabled: map['enabled'] != false,
      acceptTimeoutSeconds: timeout,
      retryCooldownSeconds: cooldown,
      maxConsecutiveAutoRetries: maxRetries,
      requireWalletCheck: map['requireWalletCheck'] != false,
      sampleCustomerNames:
          names.isNotEmpty ? names : defaultSampleCustomerNames,
      samplePickupLabel: pickup.isNotEmpty ? pickup : defaultPickupLabel,
      sampleDropoffLabel: dropoff.isNotEmpty ? dropoff : defaultDropoffLabel,
    );
  }

  Map<String, dynamic> toCallableMap() => {
        'enabled': enabled,
        'acceptTimeoutSeconds': acceptTimeoutSeconds,
        'retryCooldownSeconds': retryCooldownSeconds,
        'maxConsecutiveAutoRetries': maxConsecutiveAutoRetries,
        'requireWalletCheck': requireWalletCheck,
        'sampleCustomerNames': sampleCustomerNames,
        'samplePickupLabel': samplePickupLabel,
        'sampleDropoffLabel': sampleDropoffLabel,
      };
}

class DriverReadinessPreflight {
  final bool notificationsOk;
  final bool locationOk;
  final bool? batteryOptIgnored;
  final bool walletOk;
  final DateTime? updatedAt;

  const DriverReadinessPreflight({
    this.notificationsOk = false,
    this.locationOk = false,
    this.batteryOptIgnored,
    this.walletOk = false,
    this.updatedAt,
  });

  factory DriverReadinessPreflight.fromMap(dynamic raw) {
    if (raw is! Map) return const DriverReadinessPreflight();
    final map = Map<String, dynamic>.from(raw);
    return DriverReadinessPreflight(
      notificationsOk: map['notificationsOk'] == true,
      locationOk: map['locationOk'] == true,
      batteryOptIgnored: map['batteryOptIgnored'] == null
          ? null
          : map['batteryOptIgnored'] == true,
      walletOk: map['walletOk'] == true,
      updatedAt: _parseReadinessDate(map['updatedAt']),
    );
  }
}

/// Server-managed readiness fields on `drivers/{driverUid}`.
class DriverReadinessState {
  /// `null` means legacy/pre-existing driver (treated as exempt/ready).
  /// `false` means newly approved or admin-reset driver requiring 1-order practice ride.
  /// `true` means completed via practice ride or admin override.
  final bool? readinessCompleted;
  final DateTime? readinessCompletedAt;
  final String? readinessCompletedBy; // 'practice' | 'admin_override' | null
  final int readinessAttempts;
  final int readinessRejections;
  final int readinessConsecutiveMisses;
  final bool readinessPaused;
  final String? readinessActiveRideId;
  final DateTime? readinessRetryAvailableAt;
  final DriverReadinessPreflight? readinessPreflight;

  const DriverReadinessState({
    this.readinessCompleted,
    this.readinessCompletedAt,
    this.readinessCompletedBy,
    this.readinessAttempts = 0,
    this.readinessRejections = 0,
    this.readinessConsecutiveMisses = 0,
    this.readinessPaused = false,
    this.readinessActiveRideId,
    this.readinessRetryAvailableAt,
    this.readinessPreflight,
  });

  static const DriverReadinessState empty = DriverReadinessState();

  /// True ONLY when `readinessCompleted === false` (legacy `null` is exempt).
  bool get requiresPracticeRide => readinessCompleted == false;

  bool get isEffectivelyReady => readinessCompleted != false;

  bool isBlockedByReadiness(DriverReadinessConfig config) =>
      config.enabled && readinessCompleted == false;

  bool get isLegacyExempt => readinessCompleted == null;

  bool get isInCooldown =>
      readinessRetryAvailableAt != null &&
      readinessRetryAvailableAt!.isAfter(DateTime.now());

  /// Checks whether a driver is missing any Hub-enabled compliance requirement.
  /// When all [DriverOnboardingConfig] switches are `false`, this never blocks
  /// onboarding or readiness checks.
  bool isBlockedByOnboardingCompliance(
    Map<String, dynamic>? driverData,
    DriverOnboardingConfig onboardingConfig,
  ) {
    if (driverData == null) return false;
    if (onboardingConfig.requireIdBackPhoto) {
      final back = (driverData['idBackUrl'] ?? '').toString().trim();
      if (back.isEmpty) return true;
    }
    final idType = (driverData['idType'] ?? 'NIN').toString();
    if (onboardingConfig.shouldAskSeparateDriverLicense(idType)) {
      final licFront = (driverData['driversLicenseFrontUrl'] ??
              driverData['driverLicenseFrontUrl'] ??
              '')
          .toString()
          .trim();
      final licBack = (driverData['driversLicenseBackUrl'] ??
              driverData['driverLicenseBackUrl'] ??
              '')
          .toString()
          .trim();
      if (licFront.isEmpty || licBack.isEmpty) return true;
    }
    return false;
  }

  Duration get cooldownRemaining => Duration(seconds: remainingCooldownSeconds);

  DriverReadinessPreflight? get preflight => readinessPreflight;

  String get adminStatusLabel => adminBadgeLabel;

  int get remainingCooldownSeconds {
    if (readinessRetryAvailableAt == null) return 0;
    final secs =
        readinessRetryAvailableAt!.difference(DateTime.now()).inSeconds;
    return secs > 0 ? secs : 0;
  }

  String get adminBadgeLabel {
    if (readinessCompleted == null) return 'Exempt / Legacy';
    if (readinessCompleted == true) {
      return readinessCompletedBy == 'admin_override'
          ? 'Ready (Admin Override)'
          : 'Ready';
    }
    if (readinessPaused) return 'Paused (Repeated Misses)';
    if (isInCooldown) return 'In Cooldown';
    return 'Pending Practice Ride';
  }

  factory DriverReadinessState.fromDriverMap(Map<String, dynamic>? map) {
    if (map == null) return const DriverReadinessState();
    final rawCompleted = map['readinessCompleted'];
    final activeId = (map['readinessActiveRideId'] ?? '').toString().trim();
    final completedBy = (map['readinessCompletedBy'] ?? '').toString().trim();
    return DriverReadinessState(
      readinessCompleted: rawCompleted is bool ? rawCompleted : null,
      readinessCompletedAt: _parseReadinessDate(map['readinessCompletedAt']),
      readinessCompletedBy: completedBy.isEmpty ? null : completedBy,
      readinessAttempts: map['readinessAttempts'] is num
          ? (map['readinessAttempts'] as num).toInt()
          : 0,
      readinessRejections: map['readinessRejections'] is num
          ? (map['readinessRejections'] as num).toInt()
          : 0,
      readinessConsecutiveMisses: map['readinessConsecutiveMisses'] is num
          ? (map['readinessConsecutiveMisses'] as num).toInt()
          : 0,
      readinessPaused: map['readinessPaused'] == true,
      readinessActiveRideId: activeId.isEmpty ? null : activeId,
      readinessRetryAvailableAt:
          _parseReadinessDate(map['readinessRetryAvailableAt']),
      readinessPreflight: map['readinessPreflight'] is Map
          ? DriverReadinessPreflight.fromMap(map['readinessPreflight'])
          : null,
    );
  }
}

/// Practice ride document stored strictly in `trainingRides/{rideId}`.
class TrainingRideModel {
  static const String statusPending = 'pending';
  static const String statusAccepted = 'accepted';
  static const String statusArrived = 'arrived';
  static const String statusPickedUp = 'picked_up';
  static const String statusDelivered = 'delivered';
  static const String statusRejected = 'rejected';
  static const String statusExpired = 'expired';
  static const String statusCancelledIneligible = 'cancelled_ineligible';

  final String rideId;
  final String driverUid;
  final String sampleCustomerName;
  final String pickupLabel;
  final String dropoffLabel;
  final double pickupLat;
  final double pickupLng;
  final double dropoffLat;
  final double dropoffLng;
  final String status;
  final bool pushSent;
  final String? pushError;
  final DateTime? createdAt;
  final DateTime? expiresAt;
  final DateTime? completedAt;
  final String? failureReason;

  const TrainingRideModel({
    required this.rideId,
    required this.driverUid,
    required this.sampleCustomerName,
    required this.pickupLabel,
    required this.dropoffLabel,
    required this.pickupLat,
    required this.pickupLng,
    required this.dropoffLat,
    required this.dropoffLng,
    required this.status,
    this.pushSent = false,
    this.pushError,
    this.createdAt,
    this.expiresAt,
    this.completedAt,
    this.failureReason,
  });

  bool get isActive =>
      status == statusPending ||
      status == statusAccepted ||
      status == statusArrived ||
      status == statusPickedUp;

  bool get isPending => status == statusPending;
  bool get isDelivered => status == statusDelivered;
  bool get isRejected => status == statusRejected;
  bool get isExpired => status == statusExpired;
  bool get isCancelledIneligible => status == statusCancelledIneligible;

  String get customerName => sampleCustomerName;
  String get pickupAddress => pickupLabel;
  String get dropoffAddress => dropoffLabel;

  factory TrainingRideModel.fromMap(String rideId, Map<String, dynamic> map) {
    final errStr = (map['pushError'] ?? '').toString().trim();
    final failStr = (map['failureReason'] ?? '').toString().trim();
    return TrainingRideModel(
      rideId: rideId.isNotEmpty
          ? rideId
          : (map['rideId'] ?? '').toString().trim(),
      driverUid: (map['driverUid'] ?? '').toString().trim(),
      sampleCustomerName:
          (map['sampleCustomerName'] ?? 'Practice Rider').toString().trim(),
      pickupLabel: (map['pickupLabel'] ??
              DriverReadinessConfig.defaultPickupLabel)
          .toString()
          .trim(),
      dropoffLabel: (map['dropoffLabel'] ??
              DriverReadinessConfig.defaultDropoffLabel)
          .toString()
          .trim(),
      pickupLat: map['pickupLat'] is num
          ? (map['pickupLat'] as num).toDouble()
          : 0.0,
      pickupLng: map['pickupLng'] is num
          ? (map['pickupLng'] as num).toDouble()
          : 0.0,
      dropoffLat: map['dropoffLat'] is num
          ? (map['dropoffLat'] as num).toDouble()
          : 0.0,
      dropoffLng: map['dropoffLng'] is num
          ? (map['dropoffLng'] as num).toDouble()
          : 0.0,
      status: (map['status'] ?? statusPending).toString().trim(),
      pushSent: map['pushSent'] == true,
      pushError: errStr.isEmpty ? null : errStr,
      createdAt: _parseReadinessDate(map['createdAt'] ?? map['createdAtMs']),
      expiresAt: _parseReadinessDate(map['expiresAt'] ?? map['expiresAtMs']),
      completedAt:
          _parseReadinessDate(map['completedAt'] ?? map['completedAtMs']),
      failureReason: failStr.isEmpty ? null : failStr,
    );
  }
}
