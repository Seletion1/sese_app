import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';

import '../models/driver_onboarding_config.dart';

/// Live reader/writer for the Hub compliance switches at
/// `platformConfig/driverOnboardingConfig`.
///
/// Clients stream the doc so a Hub toggle re-enables a requirement in the
/// Driver app immediately (no redeploy). Writes go through the
/// `updateDriverOnboardingConfig` callable — Firestore rules deny direct
/// client writes. Degrades to [DriverOnboardingConfig.defaults] when Firebase
/// is absent (widget tests) or the doc is missing.
class DriverOnboardingConfigService {
  DriverOnboardingConfigService._();
  static final DriverOnboardingConfigService instance =
      DriverOnboardingConfigService._();

  DriverOnboardingConfig _last = DriverOnboardingConfig.defaults;

  /// Last value seen on the stream (or defaults) — handy as `initialData`.
  DriverOnboardingConfig get currentConfig => _last;

  DocumentReference<Map<String, dynamic>> _ref() => FirebaseFirestore.instance
      .collection(DriverOnboardingConfig.collection)
      .doc(DriverOnboardingConfig.documentId);

  Stream<DriverOnboardingConfig> streamConfig() {
    try {
      return _ref()
          .snapshots()
          .map((snap) => _last = DriverOnboardingConfig.fromMap(snap.data()))
          .handleError((_) => DriverOnboardingConfig.defaults);
    } catch (_) {
      return Stream.value(DriverOnboardingConfig.defaults);
    }
  }

  Future<DriverOnboardingConfig> fetchConfig() async {
    try {
      final snap = await _ref().get();
      return _last = DriverOnboardingConfig.fromMap(snap.data());
    } catch (_) {
      return DriverOnboardingConfig.defaults;
    }
  }

  /// Hub-only: persists the switches via the admin-gated Cloud Function.
  Future<void> updateConfig(DriverOnboardingConfig config) async {
    final callable = FirebaseFunctions.instance.httpsCallable(
      'updateDriverOnboardingConfig',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
    );
    await callable.call<dynamic>(config.toMap());
    _last = config;
  }
}
