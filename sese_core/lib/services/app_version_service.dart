import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

/// Unified dual-platform release metadata stored at Firestore `/app_config/versions`.
/// 1-to-1 parity with `AppVersionService.swift` in `seseRide`.
class AppVersionConfig {
  final String iosLatestVersion;
  final int iosLatestBuild;
  final String androidLatestVersion;
  final int androidLatestBuild;
  final int maxBehindReleases;
  final String iosStoreUrl;
  final String androidStoreUrl;

  const AppVersionConfig({
    this.iosLatestVersion = '1.0.3',
    this.iosLatestBuild = 4,
    this.androidLatestVersion = '1.0.49',
    this.androidLatestBuild = 50,
    this.maxBehindReleases = 3,
    this.iosStoreUrl = 'https://apps.apple.com',
    this.androidStoreUrl =
        'https://play.google.com/store/apps/details?id=com.sesetech.sese_ride',
  });

  factory AppVersionConfig.fromMap(Map<String, dynamic>? data) {
    if (data == null) return const AppVersionConfig();
    String str(String key, String fallback) {
      final v = (data[key] ?? '').toString().trim();
      return v.isEmpty ? fallback : v;
    }

    int numInt(String key, int fallback) {
      final raw = data[key];
      if (raw is num && raw.toInt() > 0) return raw.toInt();
      final parsed = int.tryParse((raw ?? '').toString());
      return (parsed != null && parsed > 0) ? parsed : fallback;
    }

    return AppVersionConfig(
      iosLatestVersion: str('iosLatestVersion', '1.0.3'),
      iosLatestBuild: numInt('iosLatestBuild', 4),
      androidLatestVersion: str('androidLatestVersion', '1.0.49'),
      androidLatestBuild: numInt('androidLatestBuild', 50),
      maxBehindReleases: numInt('maxBehindReleases', 3),
      iosStoreUrl: str('iosStoreUrl', 'https://apps.apple.com'),
      androidStoreUrl: str(
        'androidStoreUrl',
        'https://play.google.com/store/apps/details?id=com.sesetech.sese_ride',
      ),
    );
  }

  Map<String, dynamic> toMap() => {
        'iosLatestVersion': iosLatestVersion.trim(),
        'iosLatestBuild': iosLatestBuild,
        'androidLatestVersion': androidLatestVersion.trim(),
        'androidLatestBuild': androidLatestBuild,
        'maxBehindReleases': maxBehindReleases,
        'iosStoreUrl': iosStoreUrl.trim(),
        'androidStoreUrl': androidStoreUrl.trim(),
        'updatedAt': FieldValue.serverTimestamp(),
      };
}

/// Shared Firestore `/app_config/versions` service for `sese_ride` and `sese_hub`.
class AppVersionService {
  static final AppVersionService instance = AppVersionService._();
  AppVersionService._();

  DocumentReference<Map<String, dynamic>>? get _doc {
    try {
      return FirebaseFirestore.instance.collection('app_config').doc('versions');
    } catch (_) {
      return null;
    }
  }

  Stream<AppVersionConfig> streamVersions() {
    final doc = _doc;
    if (doc == null) return Stream.value(const AppVersionConfig());
    return doc
        .snapshots()
        .map((snap) => AppVersionConfig.fromMap(snap.data()))
        .handleError((_) {});
  }

  Future<AppVersionConfig?> fetchVersions() async {
    final doc = _doc;
    if (doc == null) return null;
    try {
      final snap = await doc.get().timeout(const Duration(seconds: 6));
      if (!snap.exists || snap.data() == null) return null;
      return AppVersionConfig.fromMap(snap.data());
    } catch (e) {
      debugPrint('AppVersionService.fetchVersions failed: $e');
      return null;
    }
  }

  Future<void> saveVersions(AppVersionConfig config) async {
    final doc = _doc;
    if (doc == null) return;
    await doc.set(config.toMap(), SetOptions(merge: true));
  }
}
