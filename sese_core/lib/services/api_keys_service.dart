import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../models/api_keys_config.dart';

/// Service that streams, fetches, and saves Firestore document `/system_config/api_keys`.
class ApiKeysService {
  final FirebaseFirestore? firestore;

  const ApiKeysService([this.firestore]);

  FirebaseFirestore? get _db {
    try {
      if (firestore != null) return firestore;
      if (Firebase.apps.isEmpty) return null;
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  Stream<ApiKeysConfig> streamApiKeys() {
    final db = _db;
    if (db == null) {
      return Stream<ApiKeysConfig>.value(const ApiKeysConfig())
          .asBroadcastStream();
    }
    return db
        .collection('system_config')
        .doc('api_keys')
        .snapshots()
        .map((snap) => ApiKeysConfig.fromMap(snap.data()))
        .handleError((Object error) {
      debugPrint('ApiKeysService.streamApiKeys fallback error: $error');
      return const ApiKeysConfig();
    });
  }

  Future<ApiKeysConfig> fetchApiKeys() async {
    final detailed = await fetchApiKeysDetailed();
    return detailed.config;
  }

  /// Fetches `/system_config/api_keys` while distinguishing a genuine server
  /// snapshot (`fromServer`) from network/permission errors (`hadError`) so
  /// callers never mistake an unauthenticated startup failure for an
  /// intentionally empty Hub configuration.
  Future<({ApiKeysConfig config, bool fromServer, bool hadError})>
      fetchApiKeysDetailed() async {
    final db = _db;
    if (db == null) {
      return (config: const ApiKeysConfig(), fromServer: false, hadError: true);
    }
    try {
      final snap = await db
          .collection('system_config')
          .doc('api_keys')
          .get()
          .timeout(const Duration(seconds: 6));
      if (snap.exists && snap.data() != null) {
        return (
          config: ApiKeysConfig.fromMap(snap.data()),
          fromServer: true,
          hadError: false,
        );
      }
      return (config: const ApiKeysConfig(), fromServer: true, hadError: false);
    } catch (e) {
      debugPrint('ApiKeysService.fetchApiKeys error: $e');
      try {
        final cached = await db
            .collection('system_config')
            .doc('api_keys')
            .get(const GetOptions(source: Source.cache));
        if (cached.exists && cached.data() != null) {
          return (
            config: ApiKeysConfig.fromMap(cached.data()),
            fromServer: false,
            hadError: false,
          );
        }
      } catch (_) {}
      return (config: const ApiKeysConfig(), fromServer: false, hadError: true);
    }
  }

  Future<void> saveApiKeys(ApiKeysConfig config) async {
    final db = _db;
    if (db == null) return;
    final data = config.toMap();
    data['updatedAt'] = FieldValue.serverTimestamp();
    await db
        .collection('system_config')
        .doc('api_keys')
        .set(data, SetOptions(merge: true));
  }

  /// Resets live monthly usage counters (`google_calls`, `mapbox_calls`) on
  /// `system_config/api_keys` (Hub admin operation).
  Future<void> resetUsageCounters() async {
    final db = _db;
    if (db == null) return;
    await db.collection('system_config').doc('api_keys').set({
      'google_calls': 0,
      'mapbox_calls': 0,
      'last_synced_month': ApiKeysConfig.currentUtcMonthKey(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  /// Increments the live monthly usage counter (`google_calls` or
  /// `mapbox_calls`) in `system_config/api_keys` via the `recordMapUsage`
  /// Cloud Function. Degrades silently when Firebase is unavailable.
  Future<void> recordMapUsage(String provider, {int delta = 1}) async {
    try {
      final normalized =
          provider.trim().toLowerCase() == 'mapbox' ? 'mapbox' : 'google';
      await FirebaseFunctions.instance
          .httpsCallable('recordMapUsage', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
          .call({'provider': normalized, 'delta': delta});
    } catch (e) {
      if (kDebugMode) {
        debugPrint('ApiKeysService.recordMapUsage skipped: $e');
      }
    }
  }
}
