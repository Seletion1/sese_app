import 'dart:ui' as ui;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../financial/sese_currency_formatter.dart';
import 'country_detection_service.dart';

/// Borderless Country, Local Currency & Cached Daily Exchange Rate service.
///
/// Runs immediately on app boot so every screen has a zero-latency currency
/// context (`1 Sese Credit = 1 Local Currency Unit`) and cached USD-base FX
/// rates from `system_config/exchange_rates` for cross-border bookings.
class CountryCurrencyService {
  CountryCurrencyService._();
  static final CountryCurrencyService instance = CountryCurrencyService._();

  final ValueNotifier<SeseCurrencyInfo> current = ValueNotifier<SeseCurrencyInfo>(
    SeseCurrencyFormatter.forCountry('NG'),
  );

  Map<String, double> _usdRates = const {'USD': 1.0};
  Map<String, double> get usdRates => _usdRates;

  SeseCurrencyInfo get info => current.value;
  String get countryCode => current.value.countryCode;
  String get currencyCode => current.value.currencyCode;
  String get currencySymbol => current.value.currencySymbol;

  /// Resolves country/currency immediately via device locale (0ms) and refines
  /// via GPS / SharedPreferences override + cached Firestore exchange rates.
  Future<SeseCurrencyInfo> initializeOnBoot({
    FirebaseFirestore? firestore,
    String? uid,
    bool isDriver = false,
  }) async {
    // 1. Instant 0ms fallback from PlatformDispatcher locale
    try {
      final localeCountry = ui.PlatformDispatcher.instance.locale.countryCode;
      if (localeCountry != null && localeCountry.trim().length == 2) {
        final code = localeCountry.trim().toUpperCase();
        if (SeseCurrencyFormatter.catalog.containsKey(code)) {
          current.value = SeseCurrencyFormatter.forCountry(code);
        }
      }
    } catch (_) {}

    // 2. Full detection (manual override -> GPS -> timezone -> locale)
    try {
      final detectedCode =
          await CountryDetectionService.instance.detectCountryCode();
      current.value = SeseCurrencyFormatter.forCountry(detectedCode);
    } catch (e) {
      debugPrint('CountryCurrencyService detectCountryCode warning: $e');
    }

    // 3. Load cached daily exchange rates in background
    await refreshCachedRates(firestore: firestore);

    // 4. Persist detected country/currency onto user/driver profile if signed in
    if (uid != null && uid.trim().isNotEmpty) {
      await syncToUserProfile(
        uid: uid.trim(),
        isDriver: isDriver,
        firestore: firestore,
      );
    }

    return current.value;
  }

  /// Resolves pickup-pin country & currency (pickup location sets trip currency).
  SeseCurrencyInfo resolveForPickupCoordinates(double lat, double lng) {
    final code = CountryDetectionService.countryFromCoordinates(lat, lng);
    if (code != null) {
      return SeseCurrencyFormatter.forCountry(code);
    }
    return current.value;
  }

  /// Fetches the daily cached exchange rates from `system_config/exchange_rates`.
  Future<void> refreshCachedRates({FirebaseFirestore? firestore}) async {
    if (firestore == null) {
      try {
        if (FirebaseAuth.instance.currentUser == null) {
          // system_config/exchange_rates requires an authenticated session in
          // Firestore rules; skip pre-auth fetch to avoid PERMISSION_DENIED noise.
          return;
        }
      } catch (_) {
        // FirebaseAuth may be uninitialized in isolated tests; continue safely.
      }
    }
    try {
      final db = firestore ?? FirebaseFirestore.instance;
      final snap = await db.doc('system_config/exchange_rates').get();
      if (!snap.exists) return;
      final data = snap.data();
      final rawRates = data?['rates'] ?? data?['lastSuccessfulRates'];
      if (rawRates is Map) {
        final parsed = <String, double>{'USD': 1.0};
        rawRates.forEach((k, v) {
          final code = k.toString().trim().toUpperCase();
          final numVal = v is num ? v.toDouble() : double.tryParse(v.toString());
          if (code.length == 3 && numVal != null && numVal > 0) {
            parsed[code] = numVal;
          }
        });
        _usdRates = parsed;
      }
    } catch (e) {
      if (e is FirebaseException && e.code == 'permission-denied') {
        // Unauthenticated boot: silently swallow permission-denied until user signs in.
        return;
      }
      debugPrint('CountryCurrencyService refreshCachedRates warning: $e');
    }
  }

  /// Persists the user's detected country & currency onto `users/{uid}` (and `drivers/{uid}`).
  Future<void> syncToUserProfile({
    required String uid,
    bool isDriver = false,
    FirebaseFirestore? firestore,
  }) async {
    try {
      final db = firestore ?? FirebaseFirestore.instance;
      final meta = current.value;
      final payload = <String, dynamic>{
        'countryCode': meta.countryCode,
        'countryName': meta.countryName,
        'currencyCode': meta.currencyCode,
        'currencySymbol': meta.currencySymbol,
        'timezone': meta.timezone,
      };
      await db.collection('users').doc(uid).set(payload, SetOptions(merge: true));
      if (isDriver) {
        await db.collection('drivers').doc(uid).set(payload, SetOptions(merge: true));
      }
    } catch (e) {
      debugPrint('CountryCurrencyService syncToUserProfile warning: $e');
    }
  }
}
