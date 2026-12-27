import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

/// Admin-controlled feature configuration stored at `system_configs/request_address`.
class RequestAddressConfig {
  final bool enabled;
  final int holdTimeoutMinutes;
  final int maxActiveRequestsPerUser;
  final bool allowWebPinAdjustment;

  const RequestAddressConfig({
    this.enabled = true,
    this.holdTimeoutMinutes = 30,
    this.maxActiveRequestsPerUser = 3,
    this.allowWebPinAdjustment = true,
  });

  factory RequestAddressConfig.fromMap(Map<String, dynamic>? map) {
    if (map == null) return const RequestAddressConfig();
    return RequestAddressConfig(
      enabled: map['enabled'] is bool ? map['enabled'] as bool : true,
      holdTimeoutMinutes: map['holdTimeoutMinutes'] is num
          ? (map['holdTimeoutMinutes'] as num).toInt().clamp(5, 120)
          : 30,
      maxActiveRequestsPerUser: map['maxActiveRequestsPerUser'] is num
          ? (map['maxActiveRequestsPerUser'] as num).toInt().clamp(1, 10)
          : 3,
      allowWebPinAdjustment: map['allowWebPinAdjustment'] is bool
          ? map['allowWebPinAdjustment'] as bool
          : true,
    );
  }
}

/// Snapshot of a `pending_pin_requests/{requestId}` document.
class PendingPinRequest {
  final String requestId;
  final String initiatorId;
  final String initiatorName;
  final String initiatorPhone;
  final double initiatorLat;
  final double initiatorLng;
  final String initiatorAddress;
  final String serviceType; // 'ride' | 'send_item' | 'receive_item'
  final List<String> selectedVehicleTypes;
  final String paymentMethod; // 'cash'
  final String payerRole; // 'sender' | 'receiver'
  final String targetPhone;
  final String targetName;
  final String? targetUserId;
  final String status; // awaiting_pin | accepted | declined | expired | cancelled | broadcasted
  final int holdTimeoutMinutes;
  final bool allowWebPinAdjustment;
  final DateTime? expiresAt;
  final String? tripId;

  const PendingPinRequest({
    required this.requestId,
    required this.initiatorId,
    required this.initiatorName,
    required this.initiatorPhone,
    required this.initiatorLat,
    required this.initiatorLng,
    required this.initiatorAddress,
    required this.serviceType,
    required this.selectedVehicleTypes,
    this.paymentMethod = 'cash',
    this.payerRole = 'sender',
    required this.targetPhone,
    this.targetName = '',
    this.targetUserId,
    required this.status,
    this.holdTimeoutMinutes = 30,
    this.allowWebPinAdjustment = true,
    this.expiresAt,
    this.tripId,
  });

  bool get isExpired =>
      expiresAt != null && DateTime.now().isAfter(expiresAt!);

  bool get isTimedOut =>
      status == 'expired' || (status == 'awaiting_pin' && isExpired);

  bool get isAwaitingPin => status == 'awaiting_pin' && !isExpired;

  bool get isAcceptedOrBroadcasted =>
      status == 'accepted' || status == 'broadcasted';

  String get orderTypeLabel {
    switch (serviceType) {
      case 'ride':
        return 'Ride Destination';
      case 'receive_item':
        return 'Package Pickup';
      case 'send_item':
      default:
        return 'Package Drop-off';
    }
  }

  String get paymentInfoLabel {
    if (serviceType == 'ride') return 'Rider Pays Cash';
    return payerRole == 'receiver' ? 'Receiver Pays Cash' : 'Sender Pays Cash';
  }

  String get shareUrl => 'https://sesetech.com/pin/$requestId';

  factory PendingPinRequest.fromMap(String id, Map<String, dynamic> map) {
    final coords = map['initiatorCoords'] is Map
        ? Map<String, dynamic>.from(map['initiatorCoords'] as Map)
        : const <String, dynamic>{};
    DateTime? parseDate(dynamic v) {
      if (v is Timestamp) return v.toDate();
      if (v is DateTime) return v;
      if (v is num) return DateTime.fromMillisecondsSinceEpoch(v.toInt());
      if (v is String) return DateTime.tryParse(v);
      return null;
    }

    return PendingPinRequest(
      requestId: id,
      initiatorId: (map['initiatorId'] ?? '').toString(),
      initiatorName: (map['initiatorName'] ?? 'SeSe User').toString(),
      initiatorPhone: (map['initiatorPhone'] ?? '').toString(),
      initiatorLat: (coords['lat'] as num?)?.toDouble() ?? 0.0,
      initiatorLng: (coords['lng'] as num?)?.toDouble() ?? 0.0,
      initiatorAddress: (map['initiatorAddress'] ?? '').toString(),
      serviceType: (map['serviceType'] ?? 'send_item').toString(),
      selectedVehicleTypes: (map['selectedVehicleTypes'] is List)
          ? (map['selectedVehicleTypes'] as List)
              .map((e) => e.toString())
              .toList()
          : const [],
      paymentMethod: (map['paymentMethod'] ?? 'cash').toString(),
      payerRole: (map['payerRole'] ?? 'sender').toString(),
      targetPhone: (map['targetPhone'] ?? '').toString(),
      targetName: (map['targetName'] ?? '').toString(),
      targetUserId: map['targetUserId']?.toString(),
      status: (map['status'] ?? 'awaiting_pin').toString(),
      holdTimeoutMinutes: (map['holdTimeoutMinutes'] as num?)?.toInt() ?? 30,
      allowWebPinAdjustment: map['allowWebPinAdjustment'] != false,
      expiresAt: parseDate(map['expiresAt']),
      tripId: map['tripId']?.toString(),
    );
  }
}

/// Result returned when creating a peer-to-peer address request.
class CreatedPinRequestResult {
  final String requestId;
  final String shareUrl;
  final int holdTimeoutMinutes;
  final bool recipientRegistered;

  const CreatedPinRequestResult({
    required this.requestId,
    required this.shareUrl,
    required this.holdTimeoutMinutes,
    required this.recipientRegistered,
  });
}

/// Service managing Peer-to-Peer Request Address configuration, creation,
/// incoming recipient stream, and acceptance/decline actions.
class PinRequestService {
  PinRequestService._();
  static final PinRequestService instance = PinRequestService._();

  final Set<String> _claimedTripNavIds = <String>{};

  /// Claims one-time auto-navigation to [LiveTripScreen] for [tripId] so
  /// stacked routes (Home + ConfirmationScreen) never push duplicate screens.
  bool claimTripNavigation(String tripId) {
    if (tripId.isEmpty) return false;
    return _claimedTripNavIds.add(tripId);
  }

  static String normalizePhoneDigits(String raw) {
    final digits = raw.replaceAll(RegExp(r'\D'), '');
    if (digits.startsWith('0') && digits.length == 11) {
      return '234${digits.substring(1)}';
    }
    return digits;
  }

  /// Watches `system_configs/request_address` live. Safely emits defaults when
  /// Firebase is unavailable (e.g. unit tests).
  Stream<RequestAddressConfig> watchConfig() {
    try {
      if (Firebase.apps.isEmpty) {
        return Stream.value(const RequestAddressConfig());
      }
      return FirebaseFirestore.instance
          .collection('system_configs')
          .doc('request_address')
          .snapshots()
          .map((snap) => RequestAddressConfig.fromMap(snap.data()))
          .handleError((Object e) {
        debugPrint('[PinRequestService] watchConfig error: $e');
      });
    } catch (_) {
      return Stream.value(const RequestAddressConfig());
    }
  }

  /// Creates a new `pending_pin_requests/{requestId}` via the backend callable
  /// `createPendingPinRequest` (which checks feature flag, enforces max active
  /// requests per user, detects if recipient is registered on SeSe Ride, and
  /// sends an immediate high-priority push ring if registered).
  Future<CreatedPinRequestResult> createPinRequest({
    required String serviceType,
    required List<String> selectedVehicleTypes,
    required double initiatorLat,
    required double initiatorLng,
    required String initiatorAddress,
    required String payerRole,
    required String targetPhone,
    String targetName = '',
  }) async {
    final callable =
        FirebaseFunctions.instance.httpsCallable('createPendingPinRequest', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
    final res = await callable.call<Map<String, dynamic>>({
      'serviceType': serviceType,
      'selectedVehicleTypes': selectedVehicleTypes,
      'initiatorCoords': {'lat': initiatorLat, 'lng': initiatorLng},
      'initiatorAddress': initiatorAddress,
      'paymentMethod': 'cash',
      'payerRole': payerRole,
      'targetPhone': targetPhone.trim(),
      if (targetName.trim().isNotEmpty) 'targetName': targetName.trim(),
    });
    final data = Map<String, dynamic>.from(res.data);
    final requestId = (data['requestId'] ?? '').toString();
    final holdMins = (data['holdTimeoutMinutes'] as num?)?.toInt() ?? 30;
    final registered = data['recipientRegistered'] == true;
    final shareUrl =
        (data['shareUrl'] ?? 'https://sesetech.com/pin/$requestId').toString();
    return CreatedPinRequestResult(
      requestId: requestId,
      shareUrl: shareUrl,
      holdTimeoutMinutes: holdMins,
      recipientRegistered: registered,
    );
  }

  /// Streams unexpired `awaiting_pin` requests targeting this registered user.
  Stream<List<PendingPinRequest>> watchIncomingForUser(String uid) {
    if (uid.isEmpty) return Stream.value(const []);
    try {
      if (Firebase.apps.isEmpty) return Stream.value(const []);
      return FirebaseFirestore.instance
          .collection('pending_pin_requests')
          .where('targetUserId', isEqualTo: uid)
          .where('status', isEqualTo: 'awaiting_pin')
          .snapshots()
          .map((snap) => snap.docs
              .map((d) => PendingPinRequest.fromMap(d.id, d.data()))
              .where((r) => r.isAwaitingPin && r.initiatorId != uid)
              .toList())
          .handleError((Object e) {
        debugPrint('[PinRequestService] watchIncomingForUser error: $e');
      });
    } catch (_) {
      return Stream.value(const []);
    }
  }

  /// Accepts an incoming address request, writing target coordinates/address
  /// and transitioning `status` to `'accepted'` (which triggers backend
  /// `onPinRequestAccepted` auto-fare calculation and immediate driver broadcast).
  Future<void> acceptPinRequest({
    required String requestId,
    required double lat,
    required double lng,
    required String address,
    required String targetUserId,
    String? targetName,
  }) async {
    await FirebaseFirestore.instance
        .collection('pending_pin_requests')
        .doc(requestId)
        .update({
      'targetCoords': {'lat': lat, 'lng': lng},
      'targetAddress': address.trim(),
      'targetUserId': targetUserId,
      if (targetName != null && targetName.trim().isNotEmpty)
        'targetName': targetName.trim(),
      'status': 'accepted',
      'acceptedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }

  /// Declines an incoming address request.
  Future<void> declinePinRequest(String requestId) async {
    await FirebaseFirestore.instance
        .collection('pending_pin_requests')
        .doc(requestId)
        .update({
      'status': 'declined',
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }

  /// Streams active (`awaiting_pin` or `expired`) outbound requests initiated
  /// by [uid] so the Home Screen can render a persistent confirmation banner,
  /// countdown timer, timeout retry/cancel card, and survive app restarts.
  Stream<List<PendingPinRequest>> watchOutboundForUser(String uid) {
    if (uid.isEmpty) return Stream.value(const []);
    try {
      if (Firebase.apps.isEmpty) return Stream.value(const []);
      return FirebaseFirestore.instance
          .collection('pending_pin_requests')
          .where('initiatorId', isEqualTo: uid)
          .where('status', whereIn: const ['awaiting_pin', 'expired'])
          .snapshots()
          .map((snap) {
            final list = snap.docs
                .map((d) => PendingPinRequest.fromMap(d.id, d.data()))
                .toList();
            list.sort((a, b) {
              final aExp = a.expiresAt?.millisecondsSinceEpoch ?? 0;
              final bExp = b.expiresAt?.millisecondsSinceEpoch ?? 0;
              return bExp.compareTo(aExp);
            });
            return list;
          })
          .handleError((Object e) {
            debugPrint('[PinRequestService] watchOutboundForUser error: $e');
          });
    } catch (_) {
      return Stream.value(const []);
    }
  }

  /// Streams a single `pending_pin_requests/{requestId}` document in real time.
  Stream<PendingPinRequest?> watchRequest(String requestId) {
    if (requestId.isEmpty) return Stream.value(null);
    try {
      if (Firebase.apps.isEmpty) return Stream.value(null);
      return FirebaseFirestore.instance
          .collection('pending_pin_requests')
          .doc(requestId)
          .snapshots()
          .map((snap) {
            if (!snap.exists || snap.data() == null) return null;
            return PendingPinRequest.fromMap(snap.id, snap.data()!);
          })
          .handleError((Object e) {
            debugPrint('[PinRequestService] watchRequest error: $e');
          });
    } catch (_) {
      return Stream.value(null);
    }
  }

  /// Cancels an awaiting or expired address request created by the sender.
  Future<void> cancelPinRequest(String requestId) async {
    await FirebaseFirestore.instance
        .collection('pending_pin_requests')
        .doc(requestId)
        .update({
      'status': 'cancelled',
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }

  /// Retries an awaiting or expired address request via `retryPendingPinRequest`,
  /// extending `expiresAt` and re-ringing registered SeSe Ride recipients.
  Future<void> retryPinRequest(String requestId) async {
    final callable =
        FirebaseFunctions.instance.httpsCallable('retryPendingPinRequest', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
    await callable.call<Map<String, dynamic>>({'requestId': requestId});
  }
}
