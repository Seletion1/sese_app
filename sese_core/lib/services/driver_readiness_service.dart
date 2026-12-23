import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:sese_core/models/driver_readiness.dart';

/// Shared Firestore + Cloud Functions service for the Driver Readiness Check
/// (`appConfig/driverReadiness`, `trainingRides/{rideId}`, and `drivers/{uid}`).
/// 1-to-1 Dart mirror of `DriverReadinessService` in `seseRide/seseRide/Services/DriverReadinessService.swift`.
class DriverReadinessService {
  DriverReadinessService._();
  static final DriverReadinessService instance = DriverReadinessService._();

  DriverReadinessConfig get currentConfig => DriverReadinessConfig.defaults;

  FirebaseFirestore get _db => FirebaseFirestore.instance;
  FirebaseFunctions get _functions => FirebaseFunctions.instance;

  Stream<DriverReadinessConfig> streamConfig() {
    try {
      return _db
          .collection('appConfig')
          .doc('driverReadiness')
          .snapshots()
          .map((snap) => DriverReadinessConfig.fromMap(snap.data()))
          .handleError((_) => const DriverReadinessConfig());
    } catch (_) {
      return Stream.value(const DriverReadinessConfig());
    }
  }

  Future<DriverReadinessConfig> fetchConfig() async {
    try {
      final snap =
          await _db.collection('appConfig').doc('driverReadiness').get();
      return DriverReadinessConfig.fromMap(snap.data());
    } catch (_) {
      return const DriverReadinessConfig();
    }
  }

  Stream<DriverReadinessState> streamDriverReadinessState(String driverUid) {
    if (driverUid.isEmpty) return Stream.value(const DriverReadinessState());
    try {
      return _db
          .collection('drivers')
          .doc(driverUid)
          .snapshots()
          .map((snap) => DriverReadinessState.fromDriverMap(snap.data()))
          .handleError((_) => const DriverReadinessState());
    } catch (_) {
      return Stream.value(const DriverReadinessState());
    }
  }

  Stream<TrainingRideModel?> streamTrainingRide(String rideId) {
    if (rideId.isEmpty) return Stream.value(null);
    try {
      return _db
          .collection('trainingRides')
          .doc(rideId)
          .snapshots()
          .map((snap) => snap.exists && snap.data() != null
              ? TrainingRideModel.fromMap(snap.id, snap.data()!)
              : null)
          .handleError((_) => null);
    } catch (_) {
      return Stream.value(null);
    }
  }

  Stream<TrainingRideModel?> streamLatestTrainingRideForDriver(
      String driverUid) {
    if (driverUid.isEmpty) return Stream.value(null);
    try {
      return _db
          .collection('trainingRides')
          .where('driverUid', isEqualTo: driverUid)
          .orderBy('createdAt', descending: true)
          .limit(1)
          .snapshots()
          .map((snap) {
        if (snap.docs.isEmpty) return null;
        final d = snap.docs.first;
        return TrainingRideModel.fromMap(d.id, d.data());
      }).handleError((_) => null);
    } catch (_) {
      return Stream.value(null);
    }
  }

  /// Reads the driver's real `wallets/{driverUid}.seseCredits` and compares
  /// against `system_configs/financials` minimum balance (strictly read-only).
  Future<({bool ok, double balance, double minBalance})>
      checkWalletEligibilityReadOnly(String driverUid) async {
    try {
      final results = await Future.wait([
        _db.collection('wallets').doc(driverUid).get(),
        _db.collection('system_configs').doc('financials').get(),
      ]);
      final wData = results[0].data() ?? const <String, dynamic>{};
      final fData = results[1].data() ?? const <String, dynamic>{};
      final balance = wData['seseCredits'] is num
          ? (wData['seseCredits'] as num).toDouble()
          : 0.0;
      final rawMin =
          fData['minCreditUnitsToOnline'] ?? fData['minWalletBalanceToOnline'];
      final minBal = rawMin is num ? rawMin.toDouble() : 1.0;
      return (ok: balance >= minBal, balance: balance, minBalance: minBal);
    } catch (_) {
      return (ok: false, balance: 0.0, minBalance: 1.0);
    }
  }

  Future<Map<String, dynamic>> startDriverReadinessRide({
    required double lat,
    required double lng,
    String? addressLabel,
    bool manualStart = false,
  }) async {
    final callable = _functions.httpsCallable(
      'startDriverReadinessRide',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 25)),
    );
    final res = await callable.call<dynamic>({
      'lat': lat,
      'lng': lng,
      if (addressLabel != null && addressLabel.trim().isNotEmpty)
        'addressLabel': addressLabel.trim(),
      if (manualStart) 'manualStart': true,
    });
    return res.data is Map
        ? Map<String, dynamic>.from(res.data as Map)
        : const <String, dynamic>{};
  }

  Future<void> saveDriverReadinessPreflight({
    required bool notificationsOk,
    required bool locationOk,
    required bool? batteryOptIgnored,
    required bool walletOk,
  }) async {
    final callable = _functions.httpsCallable(
      'saveDriverReadinessPreflight',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
    );
    await callable.call<dynamic>({
      'notificationsOk': notificationsOk,
      'locationOk': locationOk,
      'batteryOptIgnored': batteryOptIgnored,
      'walletOk': walletOk,
    });
  }

  Future<Map<String, dynamic>> rejectOrExpireDriverReadinessRide({
    required String rideId,
    required String reason, // 'rejected' | 'expired'
  }) async {
    final callable = _functions.httpsCallable(
      'rejectOrExpireDriverReadinessRide',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    final res = await callable.call<dynamic>({
      'rideId': rideId,
      'reason': reason,
    });
    return res.data is Map
        ? Map<String, dynamic>.from(res.data as Map)
        : const <String, dynamic>{};
  }

  Future<Map<String, dynamic>> advanceDriverReadinessRide({
    required String rideId,
    required String nextStatus, // 'accepted' | 'arrived' | 'picked_up' | 'delivered'
  }) async {
    final callable = _functions.httpsCallable(
      'advanceDriverReadinessRide',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    final res = await callable.call<dynamic>({
      'rideId': rideId,
      'nextStatus': nextStatus,
    });
    return res.data is Map
        ? Map<String, dynamic>.from(res.data as Map)
        : const <String, dynamic>{};
  }

  Future<void> resetDriverReadiness(String driverUid) async {
    final callable = _functions.httpsCallable(
      'resetDriverReadiness',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    await callable.call<dynamic>({'driverUid': driverUid});
  }

  Future<void> markDriverReadinessCompleted(String driverUid) async {
    final callable = _functions.httpsCallable(
      'markDriverReadinessCompleted',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    await callable.call<dynamic>({'driverUid': driverUid});
  }

  Future<void> updateDriverReadinessConfig(DriverReadinessConfig config) async {
    final callable = _functions.httpsCallable(
      'updateDriverReadinessConfig',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    await callable.call<dynamic>(config.toCallableMap());
  }
}
