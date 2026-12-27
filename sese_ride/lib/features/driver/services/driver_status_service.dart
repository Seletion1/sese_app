import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:flutter/foundation.dart';

/// Signed GPS payload attached to every online-status request.
///
/// The coordinates are advisory only: the backend re-validates accuracy,
/// mock/spoof flags, and plausibility before granting any state change.
class DriverGpsFix {
  /// Reject fixes worse than this (client-side fail-fast; server re-checks).
  static const double maxAcceptableAccuracyMeters = 100.0;

  final double latitude;
  final double longitude;
  final double accuracyMeters;
  final DateTime timestamp;
  final bool isMocked;

  const DriverGpsFix({
    required this.latitude,
    required this.longitude,
    required this.accuracyMeters,
    required this.timestamp,
    this.isMocked = false,
  });

  Map<String, dynamic> toMap() => {
        'latitude': latitude,
        'longitude': longitude,
        'accuracy': accuracyMeters,
        'timestamp': timestamp.toIso8601String(),
        'isMocked': isMocked,
      };
}

/// Server decision for an online-status request.
class DriverStatusDecision {
  final bool granted;
  final String status;
  final String message;
  final String? sessionId;

  const DriverStatusDecision({
    required this.granted,
    required this.status,
    required this.message,
    this.sessionId,
  });

  factory DriverStatusDecision.fromMap(Map<String, dynamic> map) {
    return DriverStatusDecision(
      granted: map['granted'] == true || map['confirmed'] == true,
      status: (map['status'] ?? 'unknown').toString(),
      message: (map['message'] ?? '').toString(),
      sessionId: map['sessionId']?.toString(),
    );
  }
}

/// Snapshot of the server-authoritative driver availability record
/// from `driver_status/{driverId}`.
class DriverStatusSnapshot {
  final bool isOnline;
  final String status;
  final String? activeSessionId;

  const DriverStatusSnapshot({
    required this.isOnline,
    required this.status,
    this.activeSessionId,
  });

  factory DriverStatusSnapshot.fromMap(Map<String, dynamic>? map) {
    if (map == null) {
      return const DriverStatusSnapshot(isOnline: false, status: 'offline');
    }
    return DriverStatusSnapshot(
      isOnline: map['isOnline'] == true,
      status: (map['status'] ?? 'offline').toString(),
      activeSessionId: map['activeSessionId']?.toString(),
    );
  }
}

/// Thrown when the backend refuses (or cannot verify) a status change.
/// The UI must keep the previous (offline) state in this case.
class DriverStatusException implements Exception {
  final String code;
  final String message;
  final String printMessage;

  const DriverStatusException(this.code, this.message, [this.printMessage = '']);

  @override
  String toString() => 'DriverStatusException($code): $message';
}

/// Transport abstraction so the handshake is unit-testable without Firebase.
abstract class DriverStatusBackend {
  Future<Map<String, dynamic>> callGoOnline(
    String idToken, {
    required String driverId,
    required Map<String, dynamic> fix,
    String? vehicleId,
    String? sessionId,
    String? fcmToken,
  });

  Future<Map<String, dynamic>> callGoOffline({
    required String driverId,
    String? sessionId,
  });
}

/// Production transport: Firebase Callable Functions
/// (`goOnline` / `goOffline`). Auth travels as the Callable's verified
/// Firebase JWT (Bearer ID token), so the backend never trusts client claims.
class CloudFunctionsDriverStatusBackend implements DriverStatusBackend {
  final FirebaseFunctions? _functions;

  CloudFunctionsDriverStatusBackend([this._functions]);

  FirebaseFunctions? get _fn {
    try {
      return _functions ?? FirebaseFunctions.instance;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Map<String, dynamic>> callGoOnline(
    String idToken, {
    required String driverId,
    required Map<String, dynamic> fix,
    String? vehicleId,
    String? sessionId,
    String? fcmToken,
  }) async {
    final fn = _fn;
    if (fn == null) {
      throw const DriverStatusException(
        'backend-unavailable',
        'Network connection unstable. Please check your connection and try again.',
      );
    }
    try {
      final payload = <String, dynamic>{
        'driverId': driverId,
        'fix': fix,
        'idToken': idToken,
        if (vehicleId != null && vehicleId.isNotEmpty) 'vehicleId': vehicleId,
        if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
        if (fcmToken != null && fcmToken.isNotEmpty) 'fcmToken': fcmToken,
      };
      final result = await fn.httpsCallable('goOnline', options: HttpsCallableOptions(timeout: const Duration(seconds: 15))).call(payload);
      return Map<String, dynamic>.from(result.data as Map);
    } on FirebaseFunctionsException catch (e) {
      final code = e.code.toLowerCase();
      final msg = (e.message ?? '').trim();
      if (code == 'unauthenticated' || msg.toLowerCase() == 'unauthenticated' || msg.contains('unauthenticated')) {
        // Auth session recovery: refresh token and retry once before failing
        try {
          final user = fb.FirebaseAuth.instance.currentUser;
          if (user != null) {
            await user.reload();
            final refreshedToken = await user.getIdToken(true);
            if (refreshedToken != null && refreshedToken.isNotEmpty) {
              final retryPayload = <String, dynamic>{
                'driverId': driverId,
                'fix': fix,
                'idToken': refreshedToken,
                if (vehicleId != null && vehicleId.isNotEmpty) 'vehicleId': vehicleId,
                if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
                if (fcmToken != null && fcmToken.isNotEmpty) 'fcmToken': fcmToken,
              };
              final retryResult = await fn.httpsCallable('goOnline', options: HttpsCallableOptions(timeout: const Duration(seconds: 15))).call(retryPayload);
              return Map<String, dynamic>.from(retryResult.data as Map);
            }
          }
        } catch (retryErr) {
          debugPrint('CloudFunctionsDriverStatusBackend: goOnline token refresh retry failed: $retryErr');
          if (retryErr is FirebaseFunctionsException && retryErr.code != 'unauthenticated') {
            throw DriverStatusException(retryErr.code, (retryErr.message ?? '').trim());
          }
        }
        throw const DriverStatusException(
          'unauthenticated',
          'Session expired. Please sign in again to go online.',
        );
      }
      throw DriverStatusException(e.code, msg.isEmpty ? 'Online request denied.' : msg);
    }
  }

  @override
  Future<Map<String, dynamic>> callGoOffline({
    required String driverId,
    String? sessionId,
  }) async {
    final fn = _fn;
    if (fn == null) {
      throw const DriverStatusException(
        'backend-unavailable',
        'Network connection unstable. Please check your connection and try again.',
      );
    }
    final payload = <String, dynamic>{
      'driverId': driverId,
      if (sessionId != null && sessionId.isNotEmpty) 'sessionId': sessionId,
    };
    try {
      final result = await fn.httpsCallable('goOffline', options: HttpsCallableOptions(timeout: const Duration(seconds: 15))).call(payload);
      return Map<String, dynamic>.from(result.data as Map);
    } on FirebaseFunctionsException catch (e) {
      final code = e.code.toLowerCase();
      final msg = (e.message ?? '').trim();
      if (code == 'unauthenticated' || msg.toLowerCase() == 'unauthenticated' || msg.contains('unauthenticated')) {
        // Auth session recovery: refresh token and retry once before failing
        try {
          final user = fb.FirebaseAuth.instance.currentUser;
          if (user != null) {
            await user.reload();
            final refreshedToken = await user.getIdToken(true);
            if (refreshedToken != null && refreshedToken.isNotEmpty) {
              final retryResult = await fn.httpsCallable('goOffline', options: HttpsCallableOptions(timeout: const Duration(seconds: 15))).call(payload);
              return Map<String, dynamic>.from(retryResult.data as Map);
            }
          }
        } catch (retryErr) {
          debugPrint('CloudFunctionsDriverStatusBackend: goOffline token refresh retry failed: $retryErr');
        }
        throw const DriverStatusException(
          'unauthenticated',
          'Session expired. Please sign in again.',
        );
      }
      throw DriverStatusException(e.code, msg.isEmpty ? 'Offline request denied.' : msg);
    }
  }
}

/// Zero-trust driver availability handshake.
///
/// The client is presentation-only: it NEVER flips `_isOnline` itself.
/// Every transition requires a server grant:
/// - `requestGoOnline` → `goOnline()` callable with Bearer ID token + signed
///   GPS fix + unique session ID.
/// - `requestGoOffline` → `goOffline()` callable.
/// - `driverStatusStream` → real-time Firestore listener on `driver_status/{uid}`
///   to immediately sync multi-device session terminations.
class DriverStatusService {
  final DriverStatusBackend _backend;
  final Future<String?> Function()? _idTokenProvider;
  final fb.FirebaseAuth? _authExplicit;

  DriverStatusService({
    DriverStatusBackend? backend,
    this._idTokenProvider,
    fb.FirebaseAuth? auth,
  })  : _backend = backend ?? CloudFunctionsDriverStatusBackend(),
        _authExplicit = auth;

  Future<String?> _resolveIdToken() async {
    final provider = _idTokenProvider;
    if (provider != null) {
      try {
        return await provider();
      } catch (e) {
        debugPrint('DriverStatusService: idTokenProvider error: $e');
        return null;
      }
    }
    try {
      final auth = _authExplicit ?? fb.FirebaseAuth.instance;
      final currentUser = auth.currentUser ?? fb.FirebaseAuth.instance.currentUser;
      if (currentUser == null) return null;
      try {
        return await currentUser.getIdToken(true);
      } catch (e) {
        debugPrint('DriverStatusService: getIdToken(true) failed, trying cached/reloaded token: $e');
        try {
          return await currentUser.getIdToken(false);
        } catch (_) {
          try {
            await currentUser.reload();
            return await currentUser.getIdToken(true);
          } catch (_) {
            return null;
          }
        }
      }
    } catch (e) {
      debugPrint('DriverStatusService: getIdToken error: $e');
      return null;
    }
  }

  /// Fail-fast client pre-checks. These are UX only — the server re-validates
  /// everything and is the sole authority.
  void _precheckFix(DriverGpsFix fix) {
    if (fix.isMocked) {
      throw const DriverStatusException(
        'gps-spoofed',
        'Mock location detected. Disable mock locations to go online.',
      );
    }
    if (fix.accuracyMeters > DriverGpsFix.maxAcceptableAccuracyMeters) {
      if (kDebugMode) {
        debugPrint(
          'DriverStatusService: GPS accuracy too low (meters: ${fix.accuracyMeters}, '
          'limit: ${DriverGpsFix.maxAcceptableAccuracyMeters})',
        );
      }
      throw const DriverStatusException(
        'gps-inaccurate',
        'GPS accuracy too low. Move to open sky and try again.',
      );
    }
  }

  Future<DriverStatusDecision> requestGoOnline({
    required String driverId,
    required DriverGpsFix fix,
    String? vehicleId,
    String? sessionId,
    String? fcmToken,
  }) async {
    _precheckFix(fix);
    final idToken = await _resolveIdToken();
    if (idToken == null || idToken.isEmpty) {
      throw const DriverStatusException(
        'unauthenticated',
        'Session expired. Please sign in again to go online.',
      );
    }
    final data = await _backend.callGoOnline(
      idToken,
      driverId: driverId,
      fix: fix.toMap(),
      vehicleId: vehicleId,
      sessionId: sessionId,
      fcmToken: fcmToken,
    );
    return DriverStatusDecision.fromMap(data);
  }

  Future<DriverStatusDecision> requestGoOffline({
    required String driverId,
    String? sessionId,
  }) async {
    final data = await _backend.callGoOffline(
      driverId: driverId,
      sessionId: sessionId,
    );
    return DriverStatusDecision.fromMap(data);
  }

  /// Real-time stream of `driver_status/{driverId}` document.
  Stream<DriverStatusSnapshot> driverStatusStream(String driverId) {
    if (driverId.isEmpty) {
      return Stream.value(const DriverStatusSnapshot(isOnline: false, status: 'offline'));
    }
    try {
      return FirebaseFirestore.instance
          .collection('driver_status')
          .doc(driverId)
          .snapshots()
          .map((doc) => DriverStatusSnapshot.fromMap(doc.data()));
    } catch (_) {
      return Stream.value(const DriverStatusSnapshot(isOnline: false, status: 'offline'));
    }
  }
}

