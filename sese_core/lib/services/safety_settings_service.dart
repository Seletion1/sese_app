import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/models/sos_alert.dart';

/// Reads, streams, and updates remote safety configuration stored in
/// `app_config/safety_settings` (with safe defaults when unset).
///
/// Mirrors `SafetySettingsService` in
/// `seseRide/seseRide/Services/SafetySettingsService.swift`.
class SafetySettingsService {
  SafetySettingsService._();
  static final SafetySettingsService instance = SafetySettingsService._();

  static const String collectionName = 'app_config';
  static const String documentId = 'safety_settings';

  FirebaseFirestore? _customFirestore;
  SafetySettings _cached = SafetySettings.defaults;

  SafetySettings get current => _cached;

  void setFirestoreForTesting(FirebaseFirestore? firestore) {
    _customFirestore = firestore;
  }

  DocumentReference<Map<String, dynamic>>? get _docRef {
    try {
      final db = _customFirestore ?? FirebaseFirestore.instance;
      return db.collection(collectionName).doc(documentId);
    } catch (_) {
      return null;
    }
  }

  /// Fetches the latest [SafetySettings], falling back to safe defaults on
  /// missing document or transient network error.
  Future<SafetySettings> fetchSettings() async {
    final ref = _docRef;
    if (ref == null) return _cached;
    try {
      final snap = await ref.get().timeout(const Duration(seconds: 4));
      if (!snap.exists || snap.data() == null) {
        _cached = SafetySettings.defaults;
        return _cached;
      }
      _cached = SafetySettings.fromMap(snap.data());
      return _cached;
    } catch (e) {
      debugPrint('[SafetySettingsService] fetchSettings fallback: $e');
      return _cached;
    }
  }

  /// Streams `app_config/safety_settings` live with safe defaults.
  Stream<SafetySettings> streamSettings() {
    final ref = _docRef;
    if (ref == null) return Stream.value(_cached);
    return ref.snapshots().map((snap) {
      if (!snap.exists || snap.data() == null) {
        _cached = SafetySettings.defaults;
        return _cached;
      }
      _cached = SafetySettings.fromMap(snap.data());
      return _cached;
    }).handleError((Object e) {
      debugPrint('[SafetySettingsService] streamSettings error: $e');
    });
  }

  /// Persists admin-updated safety settings to `app_config/safety_settings`.
  Future<void> saveSettings(
    SafetySettings settings, {
    required String updatedByUid,
  }) async {
    final ref = _docRef;
    if (ref == null) {
      throw StateError('Firestore is not available.');
    }
    await ref.set(
      settings.toFirestoreMap(updatedByUid: updatedByUid),
      SetOptions(merge: true),
    );
    _cached = settings;
  }
}
