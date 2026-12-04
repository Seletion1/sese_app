import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../models/trip_models.dart';

/// Server-minted public live tracking link for an active trip.
class TripShareLink {
  final String token;
  final String shareUrl;
  final String fallbackUrl;
  final DateTime expiresAt;
  final String sharedByRole;

  const TripShareLink({
    required this.token,
    required this.shareUrl,
    required this.fallbackUrl,
    required this.expiresAt,
    required this.sharedByRole,
  });

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

class TripShareException implements Exception {
  final String code;
  final String userMessage;

  const TripShareException(this.code, this.userMessage);

  @override
  String toString() => 'TripShareException($code): $userMessage';
}

/// Manages secure live trip sharing links via Cloud Functions (`createTripShareLink`
/// and `revokeTripShareLink`). Usable by customers, linked 3-way participants,
/// and assigned drivers.
class TripShareService {
  TripShareService._();
  static final TripShareService instance = TripShareService._();

  final Map<String, TripShareLink> _cache = {};

  FirebaseFunctions get _fn => FirebaseFunctions.instance;

  /// Returns an existing cached active link for [tripId] if still valid,
  /// or mints/reuses one from the server.
  Future<TripShareLink> createOrGetShareLink(
    String tripId, {
    bool forceRefresh = false,
  }) async {
    final cleanId = tripId.trim();
    if (cleanId.isEmpty) {
      throw const TripShareException('invalid-argument', 'Trip ID is missing.');
    }

    if (!forceRefresh) {
      final cached = _cache[cleanId];
      if (cached != null && !cached.isExpired) {
        return cached;
      }
    }

    try {
      final res = await _callWithAuthRetry(
        'createTripShareLink',
        {'tripId': cleanId},
      );
      final data = Map<String, dynamic>.from(res.data as Map);
      final token = (data['token'] ?? '').toString().trim();
      final shareUrl = (data['shareUrl'] ?? '').toString().trim();
      final fallbackUrl = (data['fallbackUrl'] ?? '').toString().trim();
      final expMs = (data['expiresAt'] as num?)?.toInt() ??
          DateTime.now().add(const Duration(hours: 24)).millisecondsSinceEpoch;
      final role = (data['sharedByRole'] ?? 'customer').toString();

      if (token.isEmpty || shareUrl.isEmpty) {
        throw const TripShareException(
          'invalid-response',
          'Could not create a tracking link right now. Please try again.',
        );
      }

      final link = TripShareLink(
        token: token,
        shareUrl: shareUrl,
        fallbackUrl: fallbackUrl.isNotEmpty ? fallbackUrl : shareUrl,
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expMs),
        sharedByRole: role,
      );
      _cache[cleanId] = link;
      return link;
    } on TripShareException {
      rethrow;
    } on FirebaseFunctionsException catch (e) {
      if (kDebugMode) {
        debugPrint('TripShareService.createOrGetShareLink error: ${e.code} ${e.message}');
      }
      throw TripShareException(
        e.code,
        _friendlyError(e),
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint('TripShareService.createOrGetShareLink unexpected: $e');
      }
      throw const TripShareException(
        'unknown',
        'Unable to generate a live trip link. Check your connection and try again.',
      );
    }
  }

  /// Immediately revokes the active share link(s) for [tripId].
  Future<void> revokeShareLink({
    required String tripId,
    String? token,
  }) async {
    final cleanId = tripId.trim();
    try {
      await _callWithAuthRetry('revokeTripShareLink', {
        if (cleanId.isNotEmpty) 'tripId': cleanId,
        if (token != null && token.trim().isNotEmpty) 'token': token.trim(),
      });
      _cache.remove(cleanId);
    } on FirebaseFunctionsException catch (e) {
      throw TripShareException(e.code, _friendlyError(e));
    } catch (_) {
      throw const TripShareException(
        'unknown',
        'Could not stop sharing right now. Please try again.',
      );
    }
  }

  /// Drops any locally cached link (e.g. when the trip ends).
  void clearCachedLink(String tripId) {
    _cache.remove(tripId.trim());
  }

  /// Builds a clear, privacy-safe share text for WhatsApp, SMS, and system share sheets.
  static String buildShareMessage({
    required ActiveTrip trip,
    required TripShareLink link,
    bool isDriver = false,
  }) {
    final isDelivery = trip.serviceType != 'ride';
    final kind = isDelivery ? 'SeSe delivery' : 'SeSe ride';
    final intro = isDriver
        ? 'Follow my live $kind in any browser:'
        : 'Track my live $kind in any browser:';

    final details = <String>[intro, link.shareUrl];
    if (trip.dropoffAddress.trim().isNotEmpty) {
      details.add('Destination: ${trip.dropoffAddress.trim()}');
    }
    final plate = trip.driver?.plateNumber.trim() ?? '';
    final vehicle = trip.driver?.vehicleLabel.trim() ?? '';
    if (vehicle.isNotEmpty || plate.isNotEmpty) {
      final includePlate = plate.isNotEmpty &&
          !vehicle.toLowerCase().contains(plate.toLowerCase());
      final vehicleLine = [vehicle, if (includePlate) '($plate)']
          .where((s) => s.isNotEmpty)
          .join(' ');
      details.add('Vehicle: $vehicleLine');
    }
    details.add('Live tracking stops automatically when the trip ends.');
    return details.join('\n');
  }

  Future<HttpsCallableResult<dynamic>> _callWithAuthRetry(
    String name,
    Map<String, dynamic> payload,
  ) async {
    try {
      return await _fn.httpsCallable(name).call(payload);
    } on FirebaseFunctionsException catch (e) {
      if (e.code == 'unauthenticated') {
        try {
          await FirebaseAuth.instance.currentUser?.getIdToken(true);
        } catch (_) {}
        return await _fn.httpsCallable(name).call(payload);
      }
      rethrow;
    }
  }

  String _friendlyError(FirebaseFunctionsException e) {
    switch (e.code) {
      case 'failed-precondition':
        return e.message ?? 'This trip has already ended and can no longer be shared.';
      case 'permission-denied':
        return 'Only participants on this trip can share its live link.';
      case 'not-found':
        return 'This trip is no longer available.';
      case 'unauthenticated':
        return 'Please sign in again to share your trip.';
      case 'unavailable':
      case 'deadline-exceeded':
        return 'Network issue while creating share link. Please try again.';
      default:
        return (e.message != null && e.message!.trim().isNotEmpty)
            ? e.message!.trim()
            : 'Unable to share this trip right now.';
    }
  }
}
