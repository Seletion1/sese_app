import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

/// Unified, Firestore-rules-safe profile photo resolver and publisher shared
/// across `sese_ride` (customer + driver modes), `sese_hub`, and in-app call UI.
///
/// Why this exists:
/// - `firestore.rules` restricts `users/{uid}` reads to the owner and Hub staff
///   (protecting PII like phone, email, and KYC data).
/// - `users/{uid}/public/profile` is readable by ANY authenticated user and
///   writable by the owner for `{ fullName, displayName, firstName, photoUrl,
///   photoURL, updatedAt }`.
/// - Mirroring the authenticated user's profile photo into
///   `users/{uid}/public/profile` and reading from it guarantees that drivers
///   always see the customer's real photo, customers always see the driver's
///   real photo, and in-app calls always display the remote participant's photo.
class PublicProfileAvatarService extends ChangeNotifier {
  PublicProfileAvatarService._();

  static final PublicProfileAvatarService instance =
      PublicProfileAvatarService._();

  final Map<String, String> _cache = <String, String>{};
  final Map<String, DateTime> _emptyRetryAfter = <String, DateTime>{};
  final Set<String> _inFlight = <String>{};
  final Set<String> _syncedKeys = <String>{};

  static const Duration _emptyCooldown = Duration(seconds: 45);

  /// Extracts the first non-empty HTTP(S) profile photo URL across all legacy
  /// and canonical field names used across `users`, `drivers`, `trips`, and `bids`.
  static String extractPhotoUrl(Map<String, dynamic>? data) {
    if (data == null || data.isEmpty) return '';
    const keys = <String>[
      'photoUrl',
      'photoURL',
      'profileImageUrl',
      'profilePhotoUrl',
      'avatarUrl',
      'customerPhotoUrl',
      'customerPhoto',
      'driverPhotoUrl',
      'driverPhoto',
      'photo',
      'imageUrl',
    ];
    for (final k in keys) {
      final raw = data[k];
      if (raw is String) {
        final trimmed = raw.trim();
        if (trimmed.isNotEmpty) return trimmed;
      }
    }
    return '';
  }

  /// Mirrors the signed-in user's non-empty display name and photo URL into the
  /// public projection `users/{uid}/public/profile` (permitted by Firestore rules
  /// for the owner) and backfills `users/{uid}.photoUrl` if missing.
  Future<void> syncOwnPublicProfile({
    required String uid,
    String? fullName,
    String? photoUrl,
  }) async {
    final cleanUid = uid.trim();
    if (cleanUid.isEmpty) return;

    String resolvedPhoto = (photoUrl ?? '').trim();
    String resolvedName = (fullName ?? '').trim();

    try {
      if (Firebase.apps.isEmpty) return;
      final authUser = FirebaseAuth.instance.currentUser;
      if (authUser == null || authUser.uid != cleanUid) return;

      if (resolvedPhoto.isEmpty) {
        resolvedPhoto = (authUser.photoURL ?? '').trim();
      }
      if (resolvedName.isEmpty) {
        resolvedName = (authUser.displayName ?? '').trim();
      }

      if (resolvedPhoto.isNotEmpty) {
        _cache[cleanUid] = resolvedPhoto;
        _emptyRetryAfter.remove(cleanUid);
      }

      final syncKey = '$cleanUid|$resolvedName|$resolvedPhoto';
      if (_syncedKeys.contains(syncKey)) return;
      if (resolvedPhoto.isEmpty && resolvedName.isEmpty) return;
      _syncedKeys.add(syncKey);

      final firstName = resolvedName.isNotEmpty
          ? resolvedName.split(RegExp(r'\s+')).first
          : '';
      final publicPayload = <String, dynamic>{
        if (resolvedName.isNotEmpty) 'fullName': resolvedName,
        if (resolvedName.isNotEmpty) 'displayName': resolvedName,
        if (firstName.isNotEmpty) 'firstName': firstName,
        if (resolvedPhoto.isNotEmpty) 'photoUrl': resolvedPhoto,
        if (resolvedPhoto.isNotEmpty) 'photoURL': resolvedPhoto,
        'updatedAt': FieldValue.serverTimestamp(),
      };

      final db = FirebaseFirestore.instance;
      await db
          .collection('users')
          .doc(cleanUid)
          .collection('public')
          .doc('profile')
          .set(publicPayload, SetOptions(merge: true));

      // Also ensure users/{uid}.photoUrl is populated when missing so backend
      // Cloud Functions (createTrip, etc.) read it directly without extra lookups.
      if (resolvedPhoto.isNotEmpty) {
        try {
          await db.collection('users').doc(cleanUid).set(
            {
              'photoUrl': resolvedPhoto,
              'photoURL': resolvedPhoto,
            },
            SetOptions(merge: true),
          );
        } catch (_) {
          // Non-fatal: users/{uid} may have restricted fields on some accounts.
        }
      }
    } catch (e) {
      debugPrint('PublicProfileAvatarService.syncOwnPublicProfile warning: $e');
    }
  }

  /// Synchronously returns the best known photo URL for [uid], kicking off a
  /// deduplicated async lookup against `users/{uid}/public/profile` when
  /// [directUrl] is empty and [uid] is not yet cached.
  String? resolveOrTrigger(String? uid, {String? directUrl}) {
    final direct = (directUrl ?? '').trim();
    final cleanUid = (uid ?? '').trim();
    if (direct.isNotEmpty) {
      if (cleanUid.isNotEmpty && _cache[cleanUid] != direct) {
        _cache[cleanUid] = direct;
        _emptyRetryAfter.remove(cleanUid);
      }
      return direct;
    }
    if (cleanUid.isEmpty) return null;

    // Fast path: if querying the currently signed-in user, check FirebaseAuth.
    try {
      if (Firebase.apps.isNotEmpty) {
        final current = FirebaseAuth.instance.currentUser;
        if (current != null && current.uid == cleanUid) {
          final authPhoto = (current.photoURL ?? '').trim();
          if (authPhoto.isNotEmpty) {
            _cache[cleanUid] = authPhoto;
            return authPhoto;
          }
        }
      }
    } catch (_) {}

    final cached = _cache[cleanUid];
    if (cached != null && cached.isNotEmpty) {
      return cached;
    }

    final retryAt = _emptyRetryAfter[cleanUid];
    if (retryAt != null && DateTime.now().isBefore(retryAt)) {
      return null;
    }

    if (!_inFlight.contains(cleanUid)) {
      _inFlight.add(cleanUid);
      unawaited(_fetchPublicAvatar(cleanUid));
    }
    return null;
  }

  /// Seeds the in-memory cache with a known photo URL (e.g. from a stream doc).
  void prime(String? uid, String? photoUrl) {
    final cleanUid = (uid ?? '').trim();
    final cleanUrl = (photoUrl ?? '').trim();
    if (cleanUid.isEmpty || cleanUrl.isEmpty) return;
    if (_cache[cleanUid] != cleanUrl) {
      _cache[cleanUid] = cleanUrl;
      _emptyRetryAfter.remove(cleanUid);
      notifyListeners();
    }
  }

  Future<void> _fetchPublicAvatar(String uid) async {
    try {
      if (Firebase.apps.isEmpty) return;
      final db = FirebaseFirestore.instance;
      String found = '';

      // 1. Primary: public projection readable by ANY authenticated user.
      try {
        final pubSnap = await db
            .collection('users')
            .doc(uid)
            .collection('public')
            .doc('profile')
            .get();
        found = extractPhotoUrl(pubSnap.data());
      } catch (_) {}

      // 2. Secondary: driver public profile doc (also authenticated-readable).
      if (found.isEmpty) {
        try {
          final drvPubSnap = await db
              .collection('drivers')
              .doc(uid)
              .collection('profile')
              .doc('public_profile')
              .get();
          found = extractPhotoUrl(drvPubSnap.data());
        } catch (_) {}
      }

      // 3. Tertiary: private users/{uid} (succeeds for owner or Hub staff/admins).
      if (found.isEmpty) {
        try {
          final userSnap = await db.collection('users').doc(uid).get();
          found = extractPhotoUrl(userSnap.data());
        } catch (_) {}
      }

      if (found.isNotEmpty) {
        _cache[uid] = found;
        _emptyRetryAfter.remove(uid);
        notifyListeners();
      } else {
        _emptyRetryAfter[uid] = DateTime.now().add(_emptyCooldown);
      }
    } catch (_) {
      _emptyRetryAfter[uid] = DateTime.now().add(_emptyCooldown);
    } finally {
      _inFlight.remove(uid);
    }
  }
}
