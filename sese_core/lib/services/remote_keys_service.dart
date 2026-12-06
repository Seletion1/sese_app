import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';

import '../maps/global_map_config.dart';

/// Dynamic Remote Keys & API Configuration stored in `/system_config/remote_keys`.
///
/// SECURITY: Only PUBLIC/publishable credentials belong here.
class RemoteKeysConfig {
  final String paystackPublicKey;
  final String opayMerchantId;
  final String opayPublicKey;
  final bool enablePaystack;
  final bool enableOpay;
  final bool opaySecretConfigured;
  final bool paystackSecretConfigured;
  final String paystackSecretMasked;
  final String opaySecretMasked;
  final String paystackPublicKeyMasked;
  final String opayPublicKeyMasked;
  final bool resendApiKeyConfigured;
  final String resendApiKeyMasked;
  final bool exchangeRateApiKeyConfigured;
  final String exchangeRateApiKeyMasked;
  final String googleMapsApiKey;

  /// Mapbox public access token (`pk.eyJ1…`). Empty when not configured.
  final String mapboxToken;

  /// Mapbox style id for the raster endpoint (`mapbox/light-v11` default).
  final String mapboxStyle;

  /// Per-feature provider pins, keyed by [MapFeature.code]
  /// (`'auto'`/absent follows the global chain).
  final Map<String, String> featureProviders;

  final String exchangeRateApiKey;
  final String resendApiKey;

  /// Active map provider: `'google'` or `'mapbox'`.
  final String activeMapProvider;

  final String osmTileServerUrl;

  /// Hub manual provider override. `'auto'` or empty = normal fallback logic.
  final String manualOverrideProvider;

  final double minimumWalletTopUp; // in Naira (default 1000.0)
  double get minimumCreditTopUp => minimumWalletTopUp;
  final bool appMaintenanceMode;
  final bool splitPaymentMasterEnabled;
  final bool forceDeliveryPinSystemWide;
  final double maxCashTripAmountNaira;
  final bool requireDriverCashVerification;
  final int driverBreakOption1Minutes;
  final int driverBreakOption2Minutes;
  final bool driverBreakEnabled;
  final bool enableQuickReturnBubble;
  final bool allowDriverDisableBubble;

  /// Maximum allowed driver drop-off completion radius in meters (default 500m).
  ///
  /// Outside this geofence, server-side completion requires remote customer
  /// out-of-range approval.
  final double dropoffCompletionRadiusMeters;

  /// Arrival proximity distance in km (0.05–1.0 km, default 0.2 km = 200m).
  final double arrivalProximityKm;

  /// Post-arrival wait duration in minutes before driver no-show cancel unlocks (default 10).
  final int noShowWaitMinutes;

  double get arrivalProximityMeters =>
      (arrivalProximityKm.clamp(0.05, 1.0)) * 1000.0;

  final int googleMonthlyCap;
  final int mapboxMonthlyCap;

  const RemoteKeysConfig({
    this.paystackPublicKey = '',
    this.opayMerchantId = '',
    this.opayPublicKey = '',
    this.enablePaystack = true,
    this.enableOpay = true,
    this.opaySecretConfigured = false,
    this.paystackSecretConfigured = false,
    this.paystackSecretMasked = '',
    this.opaySecretMasked = '',
    this.paystackPublicKeyMasked = '',
    this.opayPublicKeyMasked = '',
    this.resendApiKeyConfigured = false,
    this.resendApiKeyMasked = '',
    this.exchangeRateApiKeyConfigured = false,
    this.exchangeRateApiKeyMasked = '',
    this.googleMapsApiKey = GlobalMapConfig.defaultGoogleMapsApiKey,
    this.mapboxToken = '',
    this.mapboxStyle = GlobalMapConfig.defaultMapboxStyle,
    this.featureProviders = const {},
    this.exchangeRateApiKey = '',
    this.resendApiKey = '',
    this.activeMapProvider = 'google',
    this.osmTileServerUrl = '',
    this.manualOverrideProvider = '',
    this.minimumWalletTopUp = 1000.0,
    this.appMaintenanceMode = false,
    this.splitPaymentMasterEnabled = true,
    this.forceDeliveryPinSystemWide = false,
    this.maxCashTripAmountNaira = 50000.0,
    this.requireDriverCashVerification = true,
    this.driverBreakOption1Minutes = 30,
    this.driverBreakOption2Minutes = 60,
    this.driverBreakEnabled = true,
    this.enableQuickReturnBubble = true,
    this.allowDriverDisableBubble = true,
    this.dropoffCompletionRadiusMeters = 500.0,
    this.arrivalProximityKm = 0.2,
    this.noShowWaitMinutes = 10,
    this.googleMonthlyCap = 20000,
    this.mapboxMonthlyCap = 50000,
  });

  factory RemoteKeysConfig.fromMap(Map<String, dynamic>? map) {
    if (map == null) return const RemoteKeysConfig();

    String pubKey = (map['paystackPublicKey'] ??
            map['paystack_public_key'] ??
            map['public_key'] ??
            '')
        .toString()
        .trim();
    if (!pubKey.startsWith('pk_test_') && !pubKey.startsWith('pk_live_')) {
      pubKey = '';
    }

    int intOf(dynamic v, int fallback) {
      if (v is num) return v.toInt();
      if (v is String) return int.tryParse(v) ?? fallback;
      return fallback;
    }

    final rawGoogleKey = (map['googleMapsApiKey'] ??
            map['google_maps_api_key'] ??
            map['mapApiKey'] ??
            map['apiKey'] ??
            map['api_key'] ??
            '')
        .toString()
        .trim();

    final rawMbToken = (map['mapboxToken'] ??
            map['mapbox_token'] ??
            map['mapboxApiKey'] ??
            map['mapbox_api_key'] ??
            '')
        .toString()
        .trim();

    final rawOverride = (map['manualOverrideProvider'] ??
            map['manual_override_provider'] ??
            map['providerOverride'] ??
            '')
        .toString()
        .trim();

    final rawStyle = (map['mapboxStyle'] ??
            map['mapbox_style'] ??
            map['mapboxStyleId'] ??
            '')
        .toString()
        .trim();

    final features = <String, String>{};
    final nested = map['featureProviders'];
    if (nested is Map) {
      for (final entry in nested.entries) {
        features[entry.key.toString()] = entry.value.toString();
      }
    }
    for (final f in MapFeature.values) {
      final flat = map['feature_${f.code}'];
      if (flat != null && flat.toString().trim().isNotEmpty) {
        features[f.code] = flat.toString();
      }
    }

    return RemoteKeysConfig(
      paystackPublicKey: pubKey,
      opayMerchantId: (map['opayMerchantId'] ??
              map['opay_merchant_id'] ??
              map['merchantId'] ??
              '')
          .toString()
          .trim(),
      opayPublicKey: (map['opayPublicKey'] ??
              map['opay_public_key'] ??
              '')
          .toString()
          .trim(),
      enablePaystack: map['enablePaystack'] is bool
          ? map['enablePaystack'] as bool
          : (map['enable_paystack'] is bool
              ? map['enable_paystack'] as bool
              : true),
      enableOpay: map['enableOpay'] is bool
          ? map['enableOpay'] as bool
          : (map['enable_opay'] is bool
              ? map['enable_opay'] as bool
              : true),
      opaySecretConfigured: map['opaySecretConfigured'] == true ||
          map['opay_secret_configured'] == true ||
          map['hasOpaySecret'] == true,
      paystackSecretConfigured: map['paystackSecretConfigured'] == true ||
          map['paystack_secret_configured'] == true ||
          map['hasPaystackSecret'] == true,
      paystackSecretMasked: maskFirst4Last4((map['paystackSecretMasked'] ??
              map['paystack_secret_masked'] ??
              '')
          .toString()
          .trim()),
      opaySecretMasked: maskFirst4Last4((map['opaySecretMasked'] ??
              map['opay_secret_masked'] ??
              '')
          .toString()
          .trim()),
      paystackPublicKeyMasked: maskFirst4Last4((map['paystackPublicKeyMasked'] ??
              map['paystack_public_key_masked'] ??
              pubKey)
          .toString()
          .trim()),
      opayPublicKeyMasked: maskFirst4Last4((map['opayPublicKeyMasked'] ??
              map['opay_public_key_masked'] ??
              map['opayPublicKey'] ??
              map['opay_public_key'] ??
              '')
          .toString()
          .trim()),
      resendApiKeyConfigured: map['resendApiKeyConfigured'] == true ||
          map['resend_api_key_configured'] == true ||
          (map['resendApiKeyMasked'] ?? '').toString().trim().isNotEmpty ||
          (map['resendApiKey'] ?? map['resend_api_key'] ?? map['resendKey'] ?? '')
              .toString()
              .trim()
              .isNotEmpty,
      resendApiKeyMasked: maskFirst4Last4((map['resendApiKeyMasked'] ??
              map['resend_api_key_masked'] ??
              map['resendApiKey'] ??
              map['resend_api_key'] ??
              map['resendKey'] ??
              '')
          .toString()
          .trim()),
      exchangeRateApiKeyConfigured: map['exchangeRateApiKeyConfigured'] == true ||
          map['exchange_rate_api_key_configured'] == true ||
          (map['exchangeRateApiKeyMasked'] ?? '').toString().trim().isNotEmpty ||
          (map['exchangeRateApiKey'] ?? map['exchange_rate_api_key'] ?? '')
              .toString()
              .trim()
              .isNotEmpty,
      exchangeRateApiKeyMasked: maskFirst4Last4((map['exchangeRateApiKeyMasked'] ??
              map['exchange_rate_api_key_masked'] ??
              map['exchangeRateApiKey'] ??
              map['exchange_rate_api_key'] ??
              '')
          .toString()
          .trim()),
      googleMapsApiKey: rawGoogleKey.isNotEmpty
          ? rawGoogleKey
          : GlobalMapConfig.defaultGoogleMapsApiKey,
      mapboxToken: rawMbToken,
      mapboxStyle: rawStyle.isNotEmpty
          ? rawStyle
          : GlobalMapConfig.defaultMapboxStyle,
      featureProviders: features,
      exchangeRateApiKey: (map['exchangeRateApiKey'] ??
              map['exchange_rate_api_key'] ??
              '')
          .toString()
          .trim(),
      resendApiKey: (map['resendApiKey'] ??
              map['resend_api_key'] ??
              map['resendKey'] ??
              '')
          .toString()
          .trim(),
      activeMapProvider: (map['activeMapProvider'] ??
              map['active_map_provider'] ??
              map['activeProvider'] ??
              map['mapProvider'] ??
              'google')
          .toString(),
      osmTileServerUrl: (map['osmTileServerUrl'] ??
              map['osm_tile_server_url'] ??
              map['tileUrlTemplate'] ??
              '')
          .toString()
          .trim(),
      manualOverrideProvider: rawOverride,
      minimumWalletTopUp: (map['minimumCreditTopUp'] is num)
          ? (map['minimumCreditTopUp'] as num).toDouble()
          : ((map['minimumWalletTopUp'] is num)
              ? (map['minimumWalletTopUp'] as num).toDouble()
              : 1000.0),
      appMaintenanceMode:
          map['appMaintenanceMode'] == true || map['app_maintenance_mode'] == true,
      splitPaymentMasterEnabled:
          map['splitPaymentMasterEnabled'] != false && map['split_payment_master_enabled'] != false,
      forceDeliveryPinSystemWide:
          map['forceDeliveryPinSystemWide'] == true || map['force_delivery_pin_system_wide'] == true,
      maxCashTripAmountNaira: (map['maxCashTripAmountNaira'] is num)
          ? (map['maxCashTripAmountNaira'] as num).toDouble()
          : 50000.0,
      requireDriverCashVerification:
          map['requireDriverCashVerification'] != false && map['require_driver_cash_verification'] != false,
      driverBreakOption1Minutes: intOf(
          map['driver_break_option_1_minutes'] ?? map['driverBreakOption1Minutes'],
          30),
      driverBreakOption2Minutes: intOf(
          map['driver_break_option_2_minutes'] ?? map['driverBreakOption2Minutes'],
          60),
      driverBreakEnabled: (map['driver_break_enabled'] ?? map['driverBreakEnabled']) != false,
      enableQuickReturnBubble:
          (map['enable_quick_return_bubble'] ?? map['enableQuickReturnBubble']) != false,
      allowDriverDisableBubble:
          (map['allow_driver_disable_bubble'] ?? map['allowDriverDisableBubble']) != false,
      dropoffCompletionRadiusMeters: (map['dropoffCompletionRadiusMeters'] is num)
          ? (map['dropoffCompletionRadiusMeters'] as num).toDouble()
          : ((map['dropoff_completion_radius_meters'] is num)
              ? (map['dropoff_completion_radius_meters'] as num).toDouble()
              : 500.0),
      arrivalProximityKm: ((map['arrivalProximityKm'] ?? map['arrival_proximity_km']) is num)
          ? ((map['arrivalProximityKm'] ?? map['arrival_proximity_km']) as num)
              .toDouble()
              .clamp(0.05, 1.0)
          : 0.2,
      noShowWaitMinutes: intOf(
              map['noShowWaitMinutes'] ?? map['no_show_wait_minutes'], 10)
          .clamp(1, 60),
      googleMonthlyCap: intOf(map['googleMonthlyCap'] ?? map['googleQuotaCap'], 20000),
      mapboxMonthlyCap: intOf(map['mapboxMonthlyCap'] ?? map['mapboxQuotaCap'], 50000),
    );
  }

  /// Generates a strict First-4 / Last-4 masked preview of an API key or secret.
  ///
  /// Example: `OPAYPUB1234567890ABCD` -> `OPAY••••••••ABCD`,
  /// `re_LiveKey9876543210` -> `re_L••••••••3210`.
  /// Never exposes full credentials, even for short inputs.
  static String maskFirst4Last4(String key) {
    final trimmed = key.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.contains('•')) {
      // Normalize any legacy longer-prefix masked string (e.g. sk_live_••••1234)
      // down to strict First-4 / Last-4 so no more than 4 leading/trailing chars show.
      final cleaned = trimmed.replaceAll('•', '');
      if (trimmed == '••••••••••••' || cleaned.isEmpty) return '••••••••••••';
      final bulletIdx = trimmed.indexOf('•');
      final lastBulletIdx = trimmed.lastIndexOf('•');
      final lead = trimmed.substring(0, bulletIdx);
      final tail = trimmed.substring(lastBulletIdx + 1);
      if (lead.length <= 4 && tail.length <= 4 && lead.isNotEmpty && tail.isNotEmpty) {
        return '$lead••••••••$tail';
      }
      if (lead.length > 4 && tail.isNotEmpty) {
        final safeTail = tail.length > 4 ? tail.substring(tail.length - 4) : tail;
        return '${lead.substring(0, 4)}••••••••$safeTail';
      }
      return '••••••••••••';
    }

    if (trimmed.length > 8) {
      final first4 = trimmed.substring(0, 4);
      final last4 = trimmed.substring(trimmed.length - 4);
      return '$first4••••••••$last4';
    }
    if (trimmed.length > 4) {
      final first2 = trimmed.substring(0, 2);
      final last2 = trimmed.substring(trimmed.length - 2);
      return '$first2••••••••$last2';
    }
    return '••••••••';
  }

  /// Alias to [maskFirst4Last4] enforcing strict First-4 / Last-4 credential masking.
  static String maskSecretKey(String key) => maskFirst4Last4(key);

  /// Converts this configuration to a [GlobalMapConfig] instance.
  GlobalMapConfig get globalMapConfig => GlobalMapConfig(
        activeProvider: activeMapProvider,
        apiKey: googleMapsApiKey.isNotEmpty ? googleMapsApiKey : null,
        mapboxToken: mapboxToken.isNotEmpty ? mapboxToken : null,
        mapboxStyle: mapboxStyle.isNotEmpty
            ? mapboxStyle
            : GlobalMapConfig.defaultMapboxStyle,
        manualOverrideProvider:
            manualOverrideProvider.isNotEmpty && manualOverrideProvider != 'auto'
                ? manualOverrideProvider
                : null,
        featureProviders: Map<String, String>.from(featureProviders),
        googleMonthlyCap: googleMonthlyCap,
        mapboxMonthlyCap: mapboxMonthlyCap,
      );

  Map<String, dynamic> toMap() {
    final mapCfg = globalMapConfig;
    return {
      'paystackPublicKey': paystackPublicKey.trim(),
      'paystack_public_key': paystackPublicKey.trim(),
      'opayMerchantId': opayMerchantId.trim(),
      'opay_merchant_id': opayMerchantId.trim(),
      'opayPublicKey': opayPublicKey.trim(),
      'opay_public_key': opayPublicKey.trim(),
      'enablePaystack': enablePaystack,
      'enable_paystack': enablePaystack,
      'enableOpay': enableOpay,
      'enable_opay': enableOpay,
      'opaySecretConfigured': opaySecretConfigured,
      'opay_secret_configured': opaySecretConfigured,
      'paystackSecretConfigured': paystackSecretConfigured,
      'paystack_secret_configured': paystackSecretConfigured,
      'paystackSecretMasked': maskFirst4Last4(paystackSecretMasked),
      'paystack_secret_masked': maskFirst4Last4(paystackSecretMasked),
      'opaySecretMasked': maskFirst4Last4(opaySecretMasked),
      'opay_secret_masked': maskFirst4Last4(opaySecretMasked),
      'paystackPublicKeyMasked': maskFirst4Last4(
        paystackPublicKeyMasked.isNotEmpty
            ? paystackPublicKeyMasked
            : paystackPublicKey,
      ),
      'paystack_public_key_masked': maskFirst4Last4(
        paystackPublicKeyMasked.isNotEmpty
            ? paystackPublicKeyMasked
            : paystackPublicKey,
      ),
      'opayPublicKeyMasked': maskFirst4Last4(
        opayPublicKeyMasked.isNotEmpty ? opayPublicKeyMasked : opayPublicKey,
      ),
      'opay_public_key_masked': maskFirst4Last4(
        opayPublicKeyMasked.isNotEmpty ? opayPublicKeyMasked : opayPublicKey,
      ),
      'resendApiKeyConfigured':
          resendApiKeyConfigured || resendApiKeyMasked.isNotEmpty || resendApiKey.trim().isNotEmpty,
      'resendApiKeyMasked': maskFirst4Last4(
        resendApiKeyMasked.isNotEmpty ? resendApiKeyMasked : resendApiKey,
      ),
      'exchangeRateApiKeyConfigured':
          exchangeRateApiKeyConfigured ||
          exchangeRateApiKeyMasked.isNotEmpty ||
          exchangeRateApiKey.trim().isNotEmpty,
      'exchangeRateApiKeyMasked': maskFirst4Last4(
        exchangeRateApiKeyMasked.isNotEmpty
            ? exchangeRateApiKeyMasked
            : exchangeRateApiKey,
      ),
      'googleMapsApiKey': googleMapsApiKey.trim(),
      'mapApiKey': googleMapsApiKey.trim(),
      'apiKey': googleMapsApiKey.trim(),
      'mapboxToken': mapboxToken.trim(),
      'mapbox_token': mapboxToken.trim(),
      'mapboxApiKey': mapboxToken.trim(),
      'mapboxStyle': mapboxStyle.trim(),
      'mapbox_style': mapboxStyle.trim(),
      'resendApiKey': resendApiKey.trim(),
      'resend_api_key': resendApiKey.trim(),
      'resendKey': resendApiKey.trim(),
      'exchangeRateApiKey': exchangeRateApiKey.trim(),
      'exchange_rate_api_key': exchangeRateApiKey.trim(),
      'featureProviders': Map<String, String>.from(featureProviders),
      'googleMonthlyCap': googleMonthlyCap,
      'mapboxMonthlyCap': mapboxMonthlyCap,
      for (final f in MapFeature.values)
        if ((featureProviders[f.code] ?? '').isNotEmpty)
          'feature_${f.code}': featureProviders[f.code],
      'activeMapProvider': activeMapProvider,
      'activeProvider': mapCfg.normalizedProvider,
      'osmTileServerUrl': osmTileServerUrl.trim(),
      'tileUrlTemplate': osmTileServerUrl.trim(),
      'manualOverrideProvider': manualOverrideProvider.trim(),
      'manual_override_provider': manualOverrideProvider.trim(),
      'minimumCreditTopUp': minimumWalletTopUp,
      'minimumWalletTopUp': minimumWalletTopUp,
      'appMaintenanceMode': appMaintenanceMode,
      'splitPaymentMasterEnabled': splitPaymentMasterEnabled,
      'forceDeliveryPinSystemWide': forceDeliveryPinSystemWide,
      'maxCashTripAmountNaira': maxCashTripAmountNaira,
      'requireDriverCashVerification': requireDriverCashVerification,
      'driver_break_option_1_minutes': driverBreakOption1Minutes,
      'driverBreakOption1Minutes': driverBreakOption1Minutes,
      'driver_break_option_2_minutes': driverBreakOption2Minutes,
      'driverBreakOption2Minutes': driverBreakOption2Minutes,
      'driver_break_enabled': driverBreakEnabled,
      'driverBreakEnabled': driverBreakEnabled,
      'enable_quick_return_bubble': enableQuickReturnBubble,
      'enableQuickReturnBubble': enableQuickReturnBubble,
      'allow_driver_disable_bubble': allowDriverDisableBubble,
      'allowDriverDisableBubble': allowDriverDisableBubble,
      'dropoffCompletionRadiusMeters': dropoffCompletionRadiusMeters,
      'dropoff_completion_radius_meters': dropoffCompletionRadiusMeters,
      'arrivalProximityKm': arrivalProximityKm.clamp(0.05, 1.0),
      'arrival_proximity_km': arrivalProximityKm.clamp(0.05, 1.0),
      'noShowWaitMinutes': noShowWaitMinutes.clamp(1, 60),
      'no_show_wait_minutes': noShowWaitMinutes.clamp(1, 60),
      'updatedAt': FieldValue.serverTimestamp(),
    };
  }
}

/// Service that streams, fetches, and saves `/system_config/remote_keys`.
class RemoteKeysService {
  final FirebaseFirestore? firestore;

  const RemoteKeysService([this.firestore]);

  FirebaseFirestore? get _db {
    try {
      if (firestore != null) return firestore;
      if (Firebase.apps.isEmpty) return null;
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  static RemoteKeysConfig _cachedConfig = const RemoteKeysConfig();
  RemoteKeysConfig get cachedConfig => _cachedConfig;

  Stream<RemoteKeysConfig> streamRemoteKeys() {
    final db = _db;
    if (db == null) {
      return Stream<RemoteKeysConfig>.value(_cachedConfig).asBroadcastStream();
    }
    return db
        .collection('system_configs')
        .doc('global_default')
        .snapshots()
        .map((snap) {
      final cfg = RemoteKeysConfig.fromMap(snap.data());
      _cachedConfig = cfg;
      return cfg;
    }).handleError((Object error) {
      debugPrint('RemoteKeysService.streamRemoteKeys fallback warning: $error');
      return _cachedConfig;
    });
  }

  Stream<GlobalMapConfig> streamGlobalMapConfig() {
    return streamRemoteKeys().map((cfg) => cfg.globalMapConfig);
  }

  Future<RemoteKeysConfig> fetchRemoteKeys() async {
    try {
      final db = _db;
      if (db == null) return _cachedConfig;
      // Read the public mirror first so standard riders/drivers do not trigger
      // a PERMISSION_DENIED log on the admin-only `system_config/remote_keys` doc.
      final altSnap = await db.collection('system_configs').doc('global_default').get();
      if (altSnap.exists && altSnap.data() != null) {
        final cfg = RemoteKeysConfig.fromMap(altSnap.data());
        _cachedConfig = cfg;
        return cfg;
      }
      try {
        final snap = await db.collection('system_config').doc('remote_keys').get();
        if (snap.exists && snap.data() != null) {
          final cfg = RemoteKeysConfig.fromMap(snap.data());
          _cachedConfig = cfg;
          return cfg;
        }
      } catch (_) {
        // Non-admin clients cannot read system_config/remote_keys.
      }
      final globalSnap = await db.collection('system_config').doc('global_default').get();
      if (globalSnap.exists && globalSnap.data() != null) {
        final cfg = RemoteKeysConfig.fromMap(globalSnap.data());
        _cachedConfig = cfg;
        return cfg;
      }
      return _cachedConfig;
    } catch (e) {
      debugPrint('RemoteKeysService.fetchRemoteKeys error: $e');
      return _cachedConfig;
    }
  }

  Future<GlobalMapConfig> fetchGlobalMapConfig() async {
    final cfg = await fetchRemoteKeys();
    return cfg.globalMapConfig;
  }

  Future<void> saveRemoteKeys(RemoteKeysConfig config) async {
    final db = _db;
    if (db == null) return;
    final data = Map<String, dynamic>.from(config.toMap())
      // Scrub cleartext API keys from /system_config/remote_keys; raw secrets
      // live exclusively in write-only vaults (`secure_secrets/*`, `*_secrets`).
      ..['paystackPublicKey'] = FieldValue.delete()
      ..['paystack_public_key'] = FieldValue.delete()
      ..['opayPublicKey'] = FieldValue.delete()
      ..['opay_public_key'] = FieldValue.delete()
      ..['resendApiKey'] = FieldValue.delete()
      ..['resend_api_key'] = FieldValue.delete()
      ..['resendKey'] = FieldValue.delete()
      ..['exchangeRateApiKey'] = FieldValue.delete()
      ..['exchange_rate_api_key'] = FieldValue.delete();

    await db
        .collection('system_config')
        .doc('remote_keys')
        .set(data, SetOptions(merge: true));

    // Never mirror server-only API secrets into public config docs.
    final publicData = Map<String, dynamic>.from(config.toMap())
      ..remove('paystackPublicKey')
      ..remove('paystack_public_key')
      ..remove('opayPublicKey')
      ..remove('opay_public_key')
      ..remove('resendApiKey')
      ..remove('resend_api_key')
      ..remove('resendKey')
      ..remove('exchangeRateApiKey')
      ..remove('exchange_rate_api_key');

    try {
      await db
          .collection('system_config')
          .doc('global_default')
          .set(publicData, SetOptions(merge: true));
    } catch (e) {
      debugPrint('RemoteKeysService.saveRemoteKeys system_config mirror warning: $e');
    }
    try {
      await db
          .collection('system_configs')
          .doc('global_default')
          .set(publicData, SetOptions(merge: true));
    } catch (e) {
      debugPrint('RemoteKeysService.saveRemoteKeys system_configs mirror warning: $e');
    }
  }
}
