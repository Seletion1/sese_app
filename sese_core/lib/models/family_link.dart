import 'package:cloud_firestore/cloud_firestore.dart';

/// Shared role-based age calculation & E.164 phone normalization rules.
/// Mirrors `AgeVerificationRules` in `seseRide/seseRide/Models/FamilyLink.swift`.
class AgeVerificationRules {
  AgeVerificationRules._();

  static const int minCustomerAge = 13;
  static const int minAdultAge = 18;

  static const String driverUnderageMessage =
      'You must be at least 18 years old to register or verify a Driver / Commercial Partner account.';
  static const String customerUnderageMessage =
      'You must be at least 13 years old to create a SeSe Ride customer account.';

  static const List<String> emergencyRelationships = [
    'Parent',
    'Legal Guardian',
    'Adult Sibling',
    'Other',
  ];

  static const List<String> parentRelationships = [
    'Parent',
    'Legal Guardian',
  ];

  /// Calculates exact age in full years as of [now].
  static int calculateAge(DateTime dob, {DateTime? now}) {
    final ref = now ?? DateTime.now();
    int age = ref.year - dob.year;
    if (ref.month < dob.month ||
        (ref.month == dob.month && ref.day < dob.day)) {
      age--;
    }
    return age;
  }

  /// Parses Firestore [Timestamp], [DateTime], or ISO/YYYY-MM-DD [String] into [DateTime].
  static DateTime? parseDob(dynamic raw) {
    if (raw == null) return null;
    if (raw is DateTime) return raw;
    if (raw is Timestamp) return raw.toDate();
    final str = raw.toString().trim();
    if (str.isEmpty) return null;
    final iso = DateTime.tryParse(str);
    if (iso != null) return iso;
    // Support DD/MM/YYYY fallback
    final slash = RegExp(r'^(\d{1,2})/(\d{1,2})/(\d{4})$').firstMatch(str);
    if (slash != null) {
      final d = int.tryParse(slash.group(1)!);
      final m = int.tryParse(slash.group(2)!);
      final y = int.tryParse(slash.group(3)!);
      if (d != null && m != null && y != null) {
        return DateTime(y, m, d);
      }
    }
    return null;
  }

  static bool isDriverEligible(DateTime dob, {DateTime? now}) =>
      calculateAge(dob, now: now) >= minAdultAge;

  static bool isCustomerEligible(DateTime dob, {DateTime? now}) =>
      calculateAge(dob, now: now) >= minCustomerAge;

  static bool isMinor(DateTime dob, {DateTime? now}) =>
      calculateAge(dob, now: now) < minAdultAge;

  static bool requiresMinorEmergencyContact(DateTime dob, {DateTime? now}) {
    final age = calculateAge(dob, now: now);
    return age >= minCustomerAge && age < minAdultAge;
  }

  /// Formats a [DateTime] as `YYYY-MM-DD`.
  static String formatIsoDate(DateTime dob) =>
      '${dob.year.toString().padLeft(4, '0')}-'
      '${dob.month.toString().padLeft(2, '0')}-'
      '${dob.day.toString().padLeft(2, '0')}';

  /// Normalizes a phone number into E.164 format (defaulting Nigerian local
  /// `0XXXXXXXXXX` numbers to `+234XXXXXXXXXX`).
  /// Returns empty string if input has fewer than 8 digits.
  static String normalizePhone(
    String raw, {
    String defaultCountryCode = '+234',
  }) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';

    final hasPlus = trimmed.startsWith('+');
    final digits = trimmed.replaceAll(RegExp(r'\D'), '');
    if (digits.length < 8) return '';

    if (hasPlus) {
      return '+$digits';
    }
    if (digits.startsWith('00') && digits.length > 10) {
      return '+${digits.substring(2)}';
    }
    final ccDigits = defaultCountryCode.replaceAll(RegExp(r'\D'), '');
    if (digits.startsWith('0') && digits.length == 11 && ccDigits == '234') {
      return '+234${digits.substring(1)}';
    }
    if (digits.startsWith(ccDigits) && digits.length >= 12) {
      return '+$digits';
    }
    if (digits.length == 10 && ccDigits == '234') {
      return '+234$digits';
    }
    return '+$digits';
  }
}

/// Emergency contact payload stored on `users/{uid}.emergencyContact`.
class EmergencyContactModel {
  final String fullName;
  final String relationship;
  final String phoneNumber;
  final String phoneNormalized;
  final bool guardianConfirmed;
  final DateTime? addedAt;

  const EmergencyContactModel({
    required this.fullName,
    required this.relationship,
    required this.phoneNumber,
    required this.phoneNormalized,
    this.guardianConfirmed = true,
    this.addedAt,
  });

  bool get isValid =>
      fullName.trim().length >= 2 &&
      relationship.trim().isNotEmpty &&
      phoneNormalized.length >= 10 &&
      guardianConfirmed;

  Map<String, dynamic> toMap({bool useServerTimestamp = true}) => {
        'fullName': fullName.trim(),
        'relationship': relationship.trim(),
        'phoneNumber': phoneNumber.trim(),
        'phoneNormalized': phoneNormalized.trim(),
        'guardianConfirmed': guardianConfirmed,
        'addedAt': useServerTimestamp
            ? FieldValue.serverTimestamp()
            : (addedAt != null ? Timestamp.fromDate(addedAt!) : FieldValue.serverTimestamp()),
      };

  Map<String, dynamic> toCallableMap() => {
        'fullName': fullName.trim(),
        'relationship': relationship.trim(),
        'phoneNumber': phoneNumber.trim(),
        'phoneNormalized': phoneNormalized.trim(),
        'guardianConfirmed': guardianConfirmed,
      };

  static EmergencyContactModel? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final name = (map['fullName'] ?? map['name'] ?? '').toString().trim();
    final phone = (map['phoneNumber'] ?? map['phone'] ?? '').toString().trim();
    if (name.isEmpty && phone.isEmpty) return null;
    final norm = (map['phoneNormalized'] ?? '').toString().trim();
    return EmergencyContactModel(
      fullName: name,
      relationship: (map['relationship'] ?? 'Parent').toString().trim(),
      phoneNumber: phone,
      phoneNormalized: norm.isNotEmpty
          ? norm
          : AgeVerificationRules.normalizePhone(phone),
      guardianConfirmed: map['guardianConfirmed'] == true,
      addedAt: AgeVerificationRules.parseDob(map['addedAt']),
    );
  }
}

/// Shared Firestore model for `family_links/{linkId}`.
/// Mirrors `FamilyLink` in `seseRide/seseRide/Models/FamilyLink.swift`.
class FamilyLink {
  static const String statusPendingParentApproval = 'pending_parent_approval';
  static const String statusPendingChildApproval = 'pending_child_approval';
  static const String statusLinked = 'linked';
  static const String statusUnregistered = 'unregistered';
  static const String statusInvited = 'invited';
  static const String statusDeclined = 'declined';

  final String id;
  final String? parentUid;
  final String parentName;
  final String parentPhoneNormalized;
  final String? childUid;
  final String childName;
  final String childPhoneNormalized;
  final String relationship;
  final String initiatedBy; // 'child' | 'parent'
  final String status;
  final DateTime? createdAt;
  final DateTime? confirmedAt;
  final bool isLockedByGuardian;
  final String? guardianUid;
  final bool guardianPinSet;
  final int failedPinAttempts;
  final DateTime? pinLockedUntil;

  const FamilyLink({
    required this.id,
    this.parentUid,
    required this.parentName,
    required this.parentPhoneNormalized,
    this.childUid,
    required this.childName,
    required this.childPhoneNormalized,
    required this.relationship,
    required this.initiatedBy,
    required this.status,
    this.createdAt,
    this.confirmedAt,
    this.isLockedByGuardian = false,
    this.guardianUid,
    this.guardianPinSet = false,
    this.failedPinAttempts = 0,
    this.pinLockedUntil,
  });

  bool get isLinked => status == statusLinked;
  bool get isDeclined => status == statusDeclined;

  String get effectiveGuardianUid =>
      (guardianUid != null && guardianUid!.isNotEmpty)
          ? guardianUid!
          : (parentUid ?? '');

  bool get isPinInCooldown =>
      pinLockedUntil != null && pinLockedUntil!.isAfter(DateTime.now());

  int get remainingPinCooldownMinutes {
    if (pinLockedUntil == null) return 0;
    final diff = pinLockedUntil!.difference(DateTime.now()).inSeconds;
    if (diff <= 0) return 0;
    return (diff / 60).ceil();
  }

  bool isParentSide(String uid, String myPhoneNormalized) {
    if (parentUid != null && parentUid == uid) return true;
    if (myPhoneNormalized.isNotEmpty &&
        parentPhoneNormalized == myPhoneNormalized &&
        childUid != uid) {
      return true;
    }
    return false;
  }

  bool isChildSide(String uid, String myPhoneNormalized) {
    if (childUid != null && childUid == uid) return true;
    if (myPhoneNormalized.isNotEmpty &&
        childPhoneNormalized == myPhoneNormalized &&
        parentUid != uid) {
      return true;
    }
    return false;
  }

  /// Whether this link requires an Accept/Decline action from [uid].
  bool needsActionFrom(String uid, String myPhoneNormalized) {
    if (isParentSide(uid, myPhoneNormalized)) {
      return status == statusPendingParentApproval ||
          status == statusUnregistered;
    }
    if (isChildSide(uid, myPhoneNormalized)) {
      return status == statusPendingChildApproval || status == statusInvited;
    }
    return false;
  }

  factory FamilyLink.fromMap(String id, Map<String, dynamic> map) {
    DateTime? parseTs(dynamic v) {
      if (v is Timestamp) return v.toDate();
      if (v is DateTime) return v;
      if (v is String) return DateTime.tryParse(v);
      return null;
    }

    String? optStr(dynamic v) {
      final s = (v ?? '').toString().trim();
      return s.isEmpty ? null : s;
    }

    return FamilyLink(
      id: id,
      parentUid: optStr(map['parentUid']),
      parentName: (map['parentName'] ?? '').toString().trim(),
      parentPhoneNormalized:
          (map['parentPhoneNormalized'] ?? '').toString().trim(),
      childUid: optStr(map['childUid']),
      childName: (map['childName'] ?? '').toString().trim(),
      childPhoneNormalized:
          (map['childPhoneNormalized'] ?? '').toString().trim(),
      relationship: (map['relationship'] ?? 'Parent').toString().trim(),
      initiatedBy: (map['initiatedBy'] ?? 'child').toString().trim(),
      status: (map['status'] ?? statusUnregistered).toString().trim(),
      createdAt: parseTs(map['createdAt']),
      confirmedAt: parseTs(map['confirmedAt']),
      isLockedByGuardian: map['isLockedByGuardian'] == true,
      guardianUid: optStr(map['guardianUid']),
      guardianPinSet: map['guardianPinSet'] == true,
      failedPinAttempts: (map['failedPinAttempts'] is num)
          ? (map['failedPinAttempts'] as num).toInt()
          : 0,
      pinLockedUntil: parseTs(map['pinLockedUntil']),
    );
  }

  Map<String, dynamic> toMap() => {
        'parentUid': parentUid,
        'parentName': parentName,
        'parentPhoneNormalized': parentPhoneNormalized,
        'childUid': childUid,
        'childName': childName,
        'childPhoneNormalized': childPhoneNormalized,
        'relationship': relationship,
        'initiatedBy': initiatedBy,
        'status': status,
        'createdAt': createdAt != null
            ? Timestamp.fromDate(createdAt!)
            : FieldValue.serverTimestamp(),
        'confirmedAt':
            confirmedAt != null ? Timestamp.fromDate(confirmedAt!) : null,
        'isLockedByGuardian': isLockedByGuardian,
        'guardianUid': guardianUid,
        'guardianPinSet': guardianPinSet,
        'failedPinAttempts': failedPinAttempts,
        'pinLockedUntil': pinLockedUntil != null
            ? Timestamp.fromDate(pinLockedUntil!)
            : null,
      };
}
