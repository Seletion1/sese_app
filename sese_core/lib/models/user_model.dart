import 'driver_verification.dart';
import 'user_role.dart';
import 'package:sese_core/utils/safe_json.dart';

/// Single source of truth for authenticated users in sese_ride + sese_hub.
class AppUser {
  final String uid;
  final String fullName;
  final String email;
  final String phoneNumber;
  final UserRole role;
  final bool isActive;
  final DateTime createdAt;
  final String photoUrl;

  /// Driver onboarding state mirror from `drivers/{uid}.verificationStatus`
  /// (`pending_onboarding` / `pending` / `approved`). Empty for customers
  /// and hub staff. Drives AuthGate routing (onboarding vs home).
  final String verificationStatus;

  /// Cumulative rating metrics
  final double averageRating;
  final int totalRatingSum;
  final int totalRatingCount;

  /// Star Score % = (totalRatingSum / (totalRatingCount * 5)) * 100.
  /// 0.0 until the user has at least one rating.
  final double ratingPercentage;

  /// Sliding window of the last 50 rated trips (FIFO queue max length 50).
  final List<int> recentRatings;

  /// The human-readable sequential Member ID assigned upon verification
  /// (e.g. "SC0001" for customers, "SD0001" for drivers, "SH0001" for staff).
  /// Empty string until verified and assigned by Cloud Functions.
  /// Also serves as the user's sole referral code.
  final String sequentialId;

  /// UID or referral Member ID of the referrer who referred this user.
  final String referredBy;

  /// Set to true when this AppUser was newly created during this registration/sign-up session.
  final bool isNewRegistration;

  AppUser({
    required this.uid,
    required this.fullName,
    required this.email,
    required this.phoneNumber,
    required this.role,
    this.isActive = true,
    required this.createdAt,
    this.photoUrl = '',
    this.verificationStatus = '',
    this.averageRating = 5.0,
    this.totalRatingSum = 0,
    this.totalRatingCount = 0,
    this.sequentialId = '',
    this.referredBy = '',
    this.ratingPercentage = 0.0,
    this.recentRatings = const [],
    this.isNewRegistration = false,
  });

  /// Drivers are created pending — require admin approval in sese_hub.
  bool get isPendingDriver => role == UserRole.driver && !isActive;

  /// True while the driver has not yet submitted the Step 2 onboarding form.
  bool get isPendingOnboarding =>
      role == UserRole.driver &&
      verificationStatus == DriverVerification.pendingOnboarding;

  /// True once the account has been verified (`verified` or `approved`).
  bool get isVerified {
    final s = verificationStatus.trim().toLowerCase();
    return s == 'verified' || s == 'approved';
  }

  Map<String, dynamic> toMap() {
    final map = <String, dynamic>{
      'uid': uid,
      'fullName': fullName,
      'email': email,
      'role': role.name,
      'isActive': isActive,
      'createdAt': createdAt.toIso8601String(),
      'photoUrl': photoUrl,
      if (verificationStatus.isNotEmpty)
        'verificationStatus': verificationStatus,
      'averageRating': averageRating,
      'totalRatingSum': totalRatingSum,
      'totalRatingCount': totalRatingCount,
      'ratingPercentage': ratingPercentage,
      if (recentRatings.isNotEmpty) 'recentRatings': recentRatings,
      if (sequentialId.isNotEmpty) 'sequentialId': sequentialId,
      if (referredBy.isNotEmpty) 'referredBy': referredBy,
    };
    final trimmedPhone = phoneNumber.trim();
    if (trimmedPhone.isNotEmpty) {
      map['phoneNumber'] = trimmedPhone;
      map['phoneNumberE164'] = trimmedPhone;
    }
    return map;
  }

  factory AppUser.fromMap(Map<String, dynamic> map) {
    final avg = safeNum(map['averageRating'])?.toDouble() ?? 5.0;
    final count = safeNum(map['totalRatingCount'])?.toInt() ?? 0;
    final rawPct = safeNum(map['ratingPercentage'])?.toDouble();
    final pct = (rawPct != null && rawPct > 0.0)
        ? rawPct
        : (count > 0 || avg > 0 ? ((avg / 5.0) * 100.0).clamp(0.0, 100.0) : 0.0);

    final kycMap = map['kycData'] is Map
        ? Map<String, dynamic>.from(map['kycData'] as Map)
        : const <String, dynamic>{};

    String joinParts(Iterable<dynamic> parts) => parts
        .map((p) => (p ?? '').toString().trim())
        .where((p) => p.isNotEmpty)
        .join(' ');

    final rawFull = (map['fullName'] ?? '').toString().trim();
    final splitFull = joinParts([map['firstName'], map['middleName'], map['lastName']]);
    final dispFull = (map['displayName'] ?? '').toString().trim();
    final kycFull = (kycMap['fullName'] ?? '').toString().trim();
    final kycSplitFull = joinParts([kycMap['firstName'], kycMap['middleName'], kycMap['lastName']]);

    final resolvedFullName = rawFull.isNotEmpty
        ? rawFull
        : splitFull.isNotEmpty
            ? splitFull
            : dispFull.isNotEmpty
                ? dispFull
                : kycFull.isNotEmpty
                    ? kycFull
                    : kycSplitFull;

    final resolvedEmail =
        (map['email'] ?? map['normalizedEmail'] ?? kycMap['email'] ?? '')
            .toString()
            .trim();

    final resolvedPhone = (map['phoneNumber'] ??
            map['phoneNumberE164'] ??
            map['phone'] ??
            kycMap['phoneNumber'] ??
            kycMap['primaryPhone'] ??
            '')
        .toString()
        .trim();

    return AppUser(
      uid: map['uid'] ?? '',
      fullName: resolvedFullName,
      email: resolvedEmail,
      phoneNumber: resolvedPhone,
      role: UserRoleExtension.fromString(map['role'] ?? 'customer'),
      isActive: map['isActive'] ?? true,
      createdAt: _parseDateTime(map['createdAt']),
      photoUrl: (map['photoUrl'] ??
              map['photoURL'] ??
              map['selfieUrl'] ??
              (map['kycData'] is Map ? map['kycData']['selfieUrl'] : null) ??
              map['profileImageUrl'] ??
              map['avatarUrl'] ??
              '')
          .toString(),
      verificationStatus: (map['verificationStatus'] ??
              map['profileStatus'] ??
              map['customerVerificationStatus'] ??
              (map['isVerifiedCustomer'] == true || map['isProfileVerified'] == true
                  ? 'verified'
                  : ''))
          .toString(),
      averageRating: avg,
      totalRatingSum: safeNum(map['totalRatingSum'])?.toInt() ?? 0,
      totalRatingCount: count,
      ratingPercentage: pct,
      recentRatings: () {
        final raw = map['recentRatings'];
        if (raw is List) {
          return raw.map((e) => safeNum(e)?.toInt() ?? 5).whereType<int>().toList();
        }
        return const <int>[];
      }(),
      sequentialId: (map['sequentialId'] ?? '').toString(),
      referredBy: (map['referredBy'] ?? map['referrerId'] ?? map['referred_by_code'] ?? '').toString().trim(),
    );
  }

  static DateTime _parseDateTime(dynamic value) {
    if (value == null) return DateTime.now();
    if (value is DateTime) return value;
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
    if (value is String) return DateTime.tryParse(value) ?? DateTime.now();
    try {
      final dynamic dyn = value;
      return dyn.toDate() as DateTime;
    } catch (_) {}
    return DateTime.now();
  }

  AppUser copyWith({
    String? uid,
    String? fullName,
    String? email,
    String? phoneNumber,
    UserRole? role,
    bool? isActive,
    DateTime? createdAt,
    String? photoUrl,
    String? verificationStatus,
    double? averageRating,
    int? totalRatingSum,
    int? totalRatingCount,
    double? ratingPercentage,
    String? sequentialId,
    String? referredBy,
    bool? isNewRegistration,
  }) {
    return AppUser(
      uid: uid ?? this.uid,
      fullName: fullName ?? this.fullName,
      email: email ?? this.email,
      phoneNumber: phoneNumber ?? this.phoneNumber,
      role: role ?? this.role,
      isActive: isActive ?? this.isActive,
      createdAt: createdAt ?? this.createdAt,
      photoUrl: photoUrl ?? this.photoUrl,
      verificationStatus: verificationStatus ?? this.verificationStatus,
      averageRating: averageRating ?? this.averageRating,
      totalRatingSum: totalRatingSum ?? this.totalRatingSum,
      totalRatingCount: totalRatingCount ?? this.totalRatingCount,
      ratingPercentage: ratingPercentage ?? this.ratingPercentage,
      sequentialId: sequentialId ?? this.sequentialId,
      referredBy: referredBy ?? this.referredBy,
      isNewRegistration: isNewRegistration ?? this.isNewRegistration,
    );
  }
}
