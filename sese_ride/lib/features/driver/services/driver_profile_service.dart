import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/sese_core.dart';

/// Read model for `drivers/{uid}` profile fields shown on the profile screen.
class DriverProfile {
  final String uid;
  final String fullName;
  final String email;
  final String phoneNumber;
  final String photoUrl;
  final String homeAddress;
  final DateTime? dateOfBirth;
  final String verificationStatus;
  final String licenseNo;
  final String initialVehicleType;
  final DateTime? createdAt;

  /// Compliance expiry dates stored on `drivers/{uid}`.
  ///
  /// Null means the driver has not yet entered a value (treated as unknown,
  /// not expired). The server never auto-sets these; the driver enters them
  /// from their physical documents via [DriverProfileService.saveDocumentExpiry].
  final DateTime? licenseExpiry;
  final DateTime? inspectionExpiry;
  final DateTime? insuranceExpiry;

  /// Hub audit flags on `drivers/{uid}`. Drivers may only go Online when
  /// both [isProfileVerified] and [isVehicleVerified] are true.
  final bool isProfileVerified;
  final bool isVehicleVerified;
  final bool canGoOnline;

  /// Per-field review map written by hub. Keys are field IDs
  /// (e.g. `homeAddress`, `licenseNo`, `idFront`). Empty when no review
  /// has been submitted yet.
  final Map<String, FieldReviewStatus> fieldReviewStatus;

  /// Overall rejection reason from the hub when [verificationStatus] is
  /// `rejected`. Empty when not rejected or no reason provided.
  final String profileRejectionReason;

  /// The human-readable sequential driver ID assigned upon verification
  /// (e.g. "SD0001"). Empty string until verified and assigned by Cloud Functions.
  final String sequentialId;

  /// Cumulative rating stats mirrored to `drivers/{uid}` by [submitTripRating].
  final double averageRating;
  final int totalRatingSum;
  final int totalRatingCount;

  /// Star Score % = (windowSum / (windowCount * 5)) * 100 on last 50 rated trips.
  final double ratingPercentage;

  /// Rolling window of the last 50 rated trips (FIFO queue max length 50).
  final List<int> recentRatings;

  /// Resubmitted photo tracking fields for 6-month cooldown & review pipeline.
  final String pendingPhotoUrl;
  final bool isPendingPhotoReview;
  final String photoVerificationStatus;
  final DateTime? lastPhotoApprovedAt;
  final DateTime? photoResubmittedAt;
  final String photoRejectionReason;

  /// Staged profile edit fields awaiting SeSe Hub approval (live fields stay
  /// on the previously approved version until approved).
  final bool hasPendingProfileUpdate;
  final String pendingUpdateStatus;
  final Map<String, dynamic> pendingProfileChanges;

  const DriverProfile({
    required this.uid,
    this.fullName = '',
    this.email = '',
    this.phoneNumber = '',
    this.photoUrl = '',
    this.homeAddress = '',
    this.dateOfBirth,
    this.verificationStatus = '',
    this.licenseNo = '',
    this.initialVehicleType = '',
    this.createdAt,
    this.licenseExpiry,
    this.inspectionExpiry,
    this.insuranceExpiry,
    this.isProfileVerified = false,
    this.isVehicleVerified = false,
    this.canGoOnline = false,
    this.fieldReviewStatus = const {},
    this.profileRejectionReason = '',
    this.sequentialId = '',
    this.averageRating = 5.0,
    this.totalRatingSum = 0,
    this.totalRatingCount = 0,
    this.ratingPercentage = 0.0,
    this.recentRatings = const [],
    this.pendingPhotoUrl = '',
    this.isPendingPhotoReview = false,
    this.photoVerificationStatus = '',
    this.lastPhotoApprovedAt,
    this.photoResubmittedAt,
    this.photoRejectionReason = '',
    this.hasPendingProfileUpdate = false,
    this.pendingUpdateStatus = '',
    this.pendingProfileChanges = const {},
  });

  factory DriverProfile.fromMap(String uid, Map<String, dynamic> map) {
    DateTime? when;
    final raw = map['createdAt'] ?? map['joinedAt'] ?? map['submittedAt'];
    try {
      if (raw != null) when = (raw as dynamic).toDate() as DateTime?;
    } catch (_) {
      if (raw is String) when = DateTime.tryParse(raw);
    }

    /// Safely converts a Firestore Timestamp, ISO-8601 String, DD/MM/YYYY, or
    /// legacy 8-digit DDMMYYYY string to DateTime.
    DateTime? parseDate(dynamic v) {
      if (v == null) return null;
      try {
        return (v as dynamic).toDate() as DateTime;
      } catch (_) {
        if (v is String) {
          final trimmed = v.trim();
          if (trimmed.isEmpty) return null;
          final iso = DateTime.tryParse(trimmed);
          if (iso != null) return iso;
          final dmy =
              RegExp(r'^(\d{1,2})[/\-](\d{1,2})[/\-](\d{4})$').firstMatch(trimmed);
          if (dmy != null) {
            final d = int.tryParse(dmy.group(1)!);
            final m = int.tryParse(dmy.group(2)!);
            final y = int.tryParse(dmy.group(3)!);
            if (d != null && m != null && y != null) return DateTime(y, m, d);
          }
          final digits = trimmed.replaceAll(RegExp(r'\D'), '');
          if (digits.length == 8) {
            final d = int.tryParse(digits.substring(0, 2)) ?? 0;
            final m = int.tryParse(digits.substring(2, 4)) ?? 0;
            final y = int.tryParse(digits.substring(4, 8)) ?? 0;
            if (y >= 1900 && y <= 2100 && m >= 1 && m <= 12 && d >= 1 && d <= 31) {
              return DateTime(y, m, d);
            }
          }
        }
        return null;
      }
    }

    final avgRating = (map['averageRating'] as num?)?.toDouble() ?? 5.0;
    final ratingCount = (map['totalRatingCount'] as num?)?.toInt() ?? 0;
    final rawPct = (map['ratingPercentage'] as num?)?.toDouble();
    final pct = (rawPct != null && rawPct > 0.0)
        ? rawPct
        : (ratingCount > 0 || avgRating > 0 ? ((avgRating / 5.0) * 100.0).clamp(0.0, 100.0) : 0.0);

    return DriverProfile(
      uid: uid,
      fullName: (map['fullName'] ?? map['name'] ?? '').toString(),
      email: (map['email'] ?? '').toString(),
      phoneNumber:
          (map['phoneNumber'] ?? map['phone'] ?? '').toString(),
      photoUrl: (map['photoUrl'] ??
              map['photoURL'] ??
              map['selfieUrl'] ??
              map['profileImageUrl'] ??
              map['avatarUrl'] ??
              '')
          .toString(),
      homeAddress:
          (map['residentialAddress'] ?? map['homeAddress'] ?? map['address'] ?? '')
              .toString(),
      dateOfBirth: parseDate(map['dateOfBirth'] ?? map['dob']),
      verificationStatus:
          (map['verificationStatus'] ?? '').toString(),
      licenseNo: (map['driversLicenseNumber'] ??
              map['licenseNo'] ??
              map['licenseNumber'] ??
              '')
          .toString(),
      initialVehicleType:
          (map['vehicleType'] ?? map['initialVehicleType'] ?? '').toString(),
      createdAt: when,
      licenseExpiry: parseDate(map['licenseExpiry']),
      inspectionExpiry: parseDate(map['inspectionExpiry']),
      insuranceExpiry: parseDate(map['insuranceExpiry']),
      isProfileVerified: map['isProfileVerified'] == true,
      isVehicleVerified: map['isVehicleVerified'] == true,
      canGoOnline: map['canGoOnline'] == true,
      fieldReviewStatus: () {
        final raw = map['fieldReviewStatus'];
        if (raw is Map) {
          return Map.fromEntries(
            raw.entries
                .whereType<MapEntry<String, dynamic>>()
                .where((e) => e.value is Map)
                .map((e) => MapEntry(
                      e.key,
                      FieldReviewStatus.fromMap(
                          Map<String, dynamic>.from(e.value as Map)),
                    )),
          );
        }
        return const <String, FieldReviewStatus>{};
      }(),
      profileRejectionReason: (map['rejectionReason'] ??
              map[DriverVerification.fieldProfileRejectionReason] ??
              '')
          .toString(),
      sequentialId: (map['sequentialId'] ?? '').toString(),
      averageRating: avgRating,
      totalRatingSum: (map['totalRatingSum'] as num?)?.toInt() ?? 0,
      totalRatingCount: ratingCount,
      ratingPercentage: pct,
      recentRatings: () {
        final raw = map['recentRatings'];
        if (raw is List) {
          return raw.map((e) => safeNum(e)?.toInt() ?? 5).whereType<int>().toList();
        }
        return const <int>[];
      }(),
      pendingPhotoUrl: (map['pendingPhotoUrl'] ?? '').toString(),
      isPendingPhotoReview: map['isPendingPhotoReview'] == true ||
          map['photoVerificationStatus'] == 'pending_review' ||
          (map['pendingPhotoUrl'] != null &&
              map['pendingPhotoUrl'].toString().trim().isNotEmpty),
      photoVerificationStatus:
          (map['photoVerificationStatus'] ?? '').toString(),
      lastPhotoApprovedAt:
          parseDate(map['lastPhotoApprovedAt'] ?? map['profileApprovedAt']),
      photoResubmittedAt: parseDate(map['photoResubmittedAt']),
      photoRejectionReason: (map['photoRejectionReason'] ?? '').toString(),
      pendingProfileChanges: () {
        final rawChanges =
            map['pendingProfileChanges'] ?? map['pendingProfileUpdates'];
        if (rawChanges is Map) {
          return Map<String, dynamic>.from(rawChanges);
        }
        return const <String, dynamic>{};
      }(),
      hasPendingProfileUpdate: map['hasPendingProfileUpdate'] == true ||
          map['isPendingProfileUpdate'] == true ||
          (map['pendingUpdateStatus'] ?? '').toString().toLowerCase() ==
              'pending_review',
      pendingUpdateStatus: (map['pendingUpdateStatus'] ?? '').toString(),
    );
  }

  // ---------------------------------------------------------------------------
  // 6-Month Photo Cooldown & Eligibility Helpers
  // ---------------------------------------------------------------------------

  /// Cooldown window constant: 180 days (~ 6 months).
  static const int photoCooldownDays = 180;

  DateTime? get _effectiveLastPhotoApprovedAt =>
      lastPhotoApprovedAt ??
      (photoUrl.trim().isNotEmpty && isProfileVerified ? createdAt : null);

  /// Returns true if the driver is currently eligible to add or change their profile photo.
  ///
  /// - Drivers currently awaiting photo review ([isPendingPhotoReview]) are locked.
  /// - Any user who already has a Hub-approved photo must wait 180 days (~6 months)
  ///   after approval before adding/changing again.
  bool get isPhotoUpdateEligible {
    if (isPendingPhotoReview) return false;
    final lastApproved = _effectiveLastPhotoApprovedAt;
    if (lastApproved == null) return true;
    final elapsedDays = DateTime.now().difference(lastApproved).inDays;
    return elapsedDays >= photoCooldownDays;
  }

  /// Calculates the remaining days until the driver becomes eligible for their next 6-month photo update.
  int get photoUpdateCooldownDaysRemaining {
    if (isPhotoUpdateEligible) return 0;
    final lastApproved = _effectiveLastPhotoApprovedAt;
    if (lastApproved == null) return 0;
    final nextAvailable = lastApproved.add(const Duration(days: photoCooldownDays));
    final remaining = nextAvailable.difference(DateTime.now()).inDays;
    return remaining > 0 ? remaining : 0;
  }

  /// The exact date when the next 6-month photo update window opens.
  DateTime? get nextPhotoUpdateAvailableDate {
    final lastApproved = _effectiveLastPhotoApprovedAt;
    if (lastApproved == null) return null;
    return lastApproved.add(const Duration(days: photoCooldownDays));
  }

  // ---------------------------------------------------------------------------
  // Expiry helpers (used by both the UI and the dashboard guard).
  // ---------------------------------------------------------------------------

  /// Returns the label of the first mandatory document that is expired (past
  /// today at midnight), or null when all are within date or not yet entered.
  String? get firstExpiredDocument {
    final today = _todayMidnight();
    if (licenseExpiry != null && licenseExpiry!.isBefore(today)) {
      return "Driver's License";
    }
    if (inspectionExpiry != null && inspectionExpiry!.isBefore(today)) {
      return 'Vehicle Inspection Certificate';
    }
    if (insuranceExpiry != null && insuranceExpiry!.isBefore(today)) {
      return 'Vehicle Insurance Policy';
    }
    return null;
  }

  /// Returns the label of the first document expiring within the next 7 days
  /// (but not yet expired), or null when nothing is imminently due.
  String? get firstSoonExpiringDocument {
    final today = _todayMidnight();
    final warnCutoff = today.add(const Duration(days: 7));
    if (licenseExpiry != null &&
        !licenseExpiry!.isBefore(today) &&
        licenseExpiry!.isBefore(warnCutoff)) {
      return "Driver's License";
    }
    if (inspectionExpiry != null &&
        !inspectionExpiry!.isBefore(today) &&
        inspectionExpiry!.isBefore(warnCutoff)) {
      return 'Vehicle Inspection Certificate';
    }
    if (insuranceExpiry != null &&
        !insuranceExpiry!.isBefore(today) &&
        insuranceExpiry!.isBefore(warnCutoff)) {
      return 'Vehicle Insurance Policy';
    }
    return null;
  }

  static DateTime _todayMidnight() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day);
  }
}

/// Thrown for profile failures. Carries a [userMessage] safe for SnackBars.
class DriverProfileException implements Exception {
  final String code;
  final String userMessage;

  const DriverProfileException(this.code, this.userMessage);

  @override
  String toString() => 'DriverProfileException($code): $userMessage';
}

/// Driver profile data + actions.
///
/// - Reads `drivers/{uid}` (read-only profile + registration details).
/// - Phone edits write `phoneNumber` + `phoneNumberE164` (Firestore rules
///   require the valid E.164 pair on every driver update).
/// - Avatar capture is camera-only ([ImagePickerSource.camera] equivalent);
///   gallery is never offered so submissions stay authentic.
class DriverProfileService {
  final FirebaseFirestore? _firestore;
  final FirebaseStorage? _storage;

  /// Test seams: override camera capture / upload without platform plugins.
  final Future<XFile?> Function()? pickImageOverride;
  final Future<String> Function(XFile file, String uid)? uploadOverride;

  DriverProfileService(
      {this._firestore,
      this._storage,
      this.pickImageOverride,
      this.uploadOverride});

  FirebaseFirestore? get _db {
    try {
      return _firestore ?? FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  /// Live driver profile. Null when unavailable/denied (ends, no retry loop).
  Stream<DriverProfile?> profileStream(String uid) {
    final db = _db;
    if (db == null || uid.isEmpty) return Stream.value(null);
    return db
        .collection('drivers')
        .doc(uid)
        .snapshots()
        .map((doc) => doc.data() == null
            ? null
            : DriverProfile.fromMap(doc.id, doc.data()!))
        .handleError((Object _) => null);
  }

  /// Normalizes a raw phone entry to E.164. Delegates to [SesePhoneSanitizer].
  /// Returns null when the result is not a valid E.164 number.
  static String? toE164(String raw) {
    if (raw.trim().isEmpty) return null;
    final normalized = SesePhoneSanitizer.normalize(raw, defaultIsoCode: 'NG');
    if (!SesePhoneSanitizer.isValidE164(normalized)) return null;
    return normalized;
  }

  /// Saves the driver's phone number via server-side `updateProfile` when
  /// connected so uniqueness is atomically enforced against `unique_identifiers`.
  Future<void> savePhoneNumber(String uid, String rawPhone) async {
    final e164 = toE164(rawPhone);
    if (e164 == null) {
      throw const DriverProfileException(
        'invalid-phone',
        'Enter a valid phone number (e.g. 0803 123 4567).',
      );
    }
    final db = _db;
    if (db == null || uid.isEmpty) {
      throw const DriverProfileException(
        'unavailable',
        'Profile service unavailable. Try again.',
      );
    }
    if (_firestore == null) {
      try {
        await FirebaseFunctions.instance
            .httpsCallable(
              'updateProfile',
              options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
            )
            .call<Map<String, dynamic>>({
          'phoneNumber': e164,
        });
        return;
      } on FirebaseFunctionsException catch (e) {
        if (e.code == 'already-exists') {
          throw const DriverProfileException(
            'already-exists',
            'Check your documents and try again',
          );
        }
        throw DriverProfileException(
          e.code,
          e.message?.isNotEmpty == true
              ? e.message!
              : 'Could not save the phone number. Check your connection.',
        );
      } catch (e) {
        debugPrint('DriverProfileService.savePhoneNumber callable error: $e');
        throw const DriverProfileException(
          'save-failed',
          'Could not save the phone number. Check your connection.',
        );
      }
    }
    try {
      await db.collection('drivers').doc(uid).update({
        'phoneNumber': e164,
        'phoneNumberE164': e164,
        'phoneNormalized': e164,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      // Best-effort mirror to users/{uid} so phone lookups stay in sync.
      try {
        await db.collection('users').doc(uid).set({
          'phoneNumber': e164,
          'phoneNumberE164': e164,
          'phoneNormalized': e164,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
    } catch (e) {
      debugPrint('DriverProfileService.savePhoneNumber error: $e');
      throw const DriverProfileException(
        'save-failed',
        'Could not save the phone number. Check your connection.',
      );
    }
  }

  /// Writes document expiry dates to `drivers/{uid}`.
  ///
  /// Any null argument is omitted from the update, so callers can save a
  /// single field without clobbering the others.
  Future<void> saveDocumentExpiry(
    String uid, {
    DateTime? licenseExpiry,
    DateTime? inspectionExpiry,
    DateTime? insuranceExpiry,
  }) async {
    final db = _db;
    if (db == null || uid.isEmpty) {
      throw const DriverProfileException(
        'unavailable',
        'Profile service unavailable. Try again.',
      );
    }
    final payload = <String, dynamic>{
      'updatedAt': FieldValue.serverTimestamp(),
    };
    if (licenseExpiry != null) payload['licenseExpiry'] = licenseExpiry;
    if (inspectionExpiry != null) payload['inspectionExpiry'] = inspectionExpiry;
    if (insuranceExpiry != null) payload['insuranceExpiry'] = insuranceExpiry;
    try {
      await db
          .collection('drivers')
          .doc(uid)
          .set(payload, SetOptions(merge: true));
    } catch (e) {
      debugPrint('DriverProfileService.saveDocumentExpiry error: $e');
      throw const DriverProfileException(
        'save-failed',
        'Could not save document expiry dates. Check your connection.',
      );
    }
  }

  /// Updates a single editable profile field (`fullName`, `homeAddress`,
  /// `licenseNo`, `initialVehicleType`) on `drivers/{uid}`, creating the doc
  /// if it does not exist yet and clearing any stale per-field review entry so
  /// SeseHub sees the fresh value. Also mirrors `fullName` to `users/{uid}`
  /// when present.
  Future<void> updateProfileField(
    String uid,
    String fieldId,
    dynamic newValue,
  ) async {
    final db = _db;
    if (db == null || uid.isEmpty) {
      throw const DriverProfileException(
        'unavailable',
        'Profile service unavailable. Try again.',
      );
    }
    try {
      final docRef = db.collection('drivers').doc(uid);
      final snap = await docRef.get();
      final canonicalUpdates = <String, dynamic>{fieldId: newValue};
      if (fieldId == 'licenseNo' || fieldId == 'driversLicenseNumber') {
        final upper = newValue.toString().trim().toUpperCase();
        canonicalUpdates['licenseNo'] = upper;
        canonicalUpdates['driversLicenseNumber'] = upper;
      } else if (fieldId == 'initialVehicleType' || fieldId == 'vehicleType') {
        final clean = newValue.toString().trim();
        canonicalUpdates['initialVehicleType'] = clean;
        canonicalUpdates['vehicleType'] = clean;
      } else if (fieldId == 'homeAddress' || fieldId == 'residentialAddress') {
        final clean = newValue.toString().trim();
        canonicalUpdates['homeAddress'] = clean;
        canonicalUpdates['residentialAddress'] = clean;
      }

      if (snap.exists) {
        final existingData = snap.data() ?? const <String, dynamic>{};
        final existingStatus =
            (existingData['verificationStatus'] ?? '').toString().toLowerCase();
        final isVerified = existingData['isProfileVerified'] == true ||
            existingStatus == 'approved' ||
            existingStatus == 'verified';

        if (isVerified) {
          // Verified drivers never overwrite their live approved profile directly.
          // Stage edits cleanly via update() so stale keys in prior pending maps
          // cannot fail Firestore rules validation.
          await docRef.update({
            'pendingProfileChanges': canonicalUpdates,
            'pendingProfileUpdates': canonicalUpdates,
            'hasPendingProfileUpdate': true,
            'hasPendingProfileEdit': true,
            'isPendingProfileUpdate': true,
            'pendingUpdateStatus': 'pending_review',
            'pendingUpdateSubmittedAt': FieldValue.serverTimestamp(),
            'profileUpdateSubmittedAt': FieldValue.serverTimestamp(),
            'profileUpdateRejectionReason': '',
            'updatedAt': FieldValue.serverTimestamp(),
          });
          return;
        }

        // Unverified / grace drivers may update allowed profile fields directly
        // without touching server-managed `verificationStatus`.
        await docRef.update({
          ...canonicalUpdates,
          '${DriverVerification.fieldReviewStatus}.$fieldId':
              FieldValue.delete(),
          'updatedAt': FieldValue.serverTimestamp(),
        });
      } else {
        await docRef.set({
          ...canonicalUpdates,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
      if (fieldId == 'fullName') {
        try {
          final userDoc = await db.collection('users').doc(uid).get();
          if (userDoc.exists) {
            await db.collection('users').doc(uid).update({
              'fullName': newValue,
              'name': newValue,
              'updatedAt': FieldValue.serverTimestamp(),
            });
          }
        } catch (_) {}
      }
    } catch (e) {
      debugPrint('DriverProfileService.updateProfileField error: $e');
      throw const DriverProfileException(
        'save-failed',
        'Could not save your change. Check your connection.',
      );
    }
  }

  /// Backward-compatible alias for [updateProfileField].
  Future<void> updateRejectedField(
    String uid,
    String fieldId,
    dynamic newValue,
  ) =>
      updateProfileField(uid, fieldId, newValue);

  /// Marks the driver profile as re-submitted for hub review after the driver
  /// has corrected rejected fields. Sets verificationStatus back to `pending`
  /// and `isPendingReview` to true.
  Future<void> resubmitProfile(String uid) async {
    final db = _db;
    if (db == null || uid.isEmpty) {
      throw const DriverProfileException(
        'unavailable',
        'Profile service unavailable. Try again.',
      );
    }
    try {
      await db.collection('drivers').doc(uid).update({
        DriverVerification.fieldStatus: DriverVerification.pendingReview,
        'isPendingReview': true,
        'isProfileVerified': false,
        'isVehicleVerified': false,
        'canGoOnline': false,
        'rejectionReason': '',
        DriverVerification.fieldProfileRejectionReason: FieldValue.delete(),
        'submittedAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('DriverProfileService.resubmitProfile error: $e');
      throw const DriverProfileException(
        'save-failed',
        'Could not submit your profile. Check your connection.',
      );
    }
  }

  /// Captures a driver photo with the device camera ONLY and publishes it.
  /// Delegates to [resubmitProfilePhoto] for unified 6-month cooldown & review handling.
  Future<String?> captureAndPublishAvatar(String uid) async {
    return resubmitProfilePhoto(uid);
  }

  /// Captures and resubmits a driver profile photo for SeseHub review.
  ///
  /// Enforces 6-month cooldown and review locks for verified drivers. Writes
  /// [pendingPhotoUrl] and sets [isPendingPhotoReview] to true. Active [photoUrl]
  /// remains unchanged until approved by SeseHub.
  Future<String?> resubmitProfilePhoto(String uid) async {
    if (uid.isEmpty) {
      throw const DriverProfileException(
          'invalid-user', 'Sign in again to update your photo.');
    }

    final db = _db;
    if (db != null) {
      final doc = await db.collection('drivers').doc(uid).get();
      if (doc.exists && doc.data() != null) {
        final profile = DriverProfile.fromMap(uid, doc.data()!);
        if (profile.isPendingPhotoReview) {
          throw const DriverProfileException(
            'pending-review',
            'Your profile photo update is currently under review by SeSe Support.',
          );
        }
        if (!profile.isPhotoUpdateEligible) {
          final remainingDays = profile.photoUpdateCooldownDaysRemaining;
          throw DriverProfileException(
            'cooldown-active',
            'Profile photo can only be updated once every 6 months. Next update available in $remainingDays day${remainingDays == 1 ? '' : 's'}.',
          );
        }
      }
    }

    final permission =
        await MediaPermissionService.ensureFor(ImageSource.camera);
    if (permission != MediaPermissionOutcome.granted) return null;

    final XFile? file = pickImageOverride != null
        ? await pickImageOverride!()
        : await ImageCompressionService.pickAndCompressImage(
            source: ImageSource.camera,
            preferredCameraDevice: CameraDevice.front,
            targetScreen: 'driver_profile',
            targetField: 'profile_photo',
            userId: uid,
          );
    if (file == null) return null; // user cancelled

    final url = uploadOverride != null
        ? await uploadOverride!(file, uid)
        : await _uploadAvatar(uid, file);

    if (db != null) {
      // Every photo addition or change goes to pendingPhotoUrl for Hub approval.
      // Active photoUrl remains unchanged until approved by SeseHub, which then
      // activates the 6-month (180-day) lock via lastPhotoApprovedAt.
      await db.collection('drivers').doc(uid).set({
        'pendingPhotoUrl': url,
        'isPendingPhotoReview': true,
        'photoVerificationStatus': 'pending_review',
        'photoRejectionReason': '',
        'photoResubmittedAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    }

    return url;
  }

  Future<String> _uploadAvatar(String uid, XFile file) async {
    FirebaseStorage getStorage() {
      try {
        return _storage ?? FirebaseStorage.instance;
      } catch (_) {
        throw const DriverProfileException(
          'unavailable',
          'Photo upload is unavailable. Try again.',
        );
      }
    }

    try {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final ref =
          getStorage().ref('driver_photos/$uid/profile_$stamp.jpg');
      final rawBytes = await file.readAsBytes();
      final bytes = await ImageCompressionService.compressBytes(rawBytes);
      await ref.putData(
        bytes,
        SettableMetadata(contentType: 'image/jpeg'),
      );
      return await ref.getDownloadURL();
    } catch (e) {
      debugPrint('DriverProfileService._uploadAvatar error: $e');
      if (e is DriverProfileException) rethrow;
      throw const DriverProfileException(
        'upload-failed',
        'Photo upload failed. Check your connection and try again.',
      );
    }
  }
}
