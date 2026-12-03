import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sese_core/sese_core.dart';

void main() {
  group('ApiKeysConfig & MapConfigController cap-based fallback', () {
    test('defaults have zero hardcoded keys and standard monthly caps', () {
      const cfg = ApiKeysConfig();
      expect(cfg.googleAndroidKey, isEmpty);
      expect(cfg.googleIosKey, isEmpty);
      expect(cfg.googleWebKey, isEmpty);
      expect(cfg.mapboxAndroidToken, isEmpty);
      expect(cfg.autoFallback, isTrue);
      expect(cfg.googleMonthlyCap, 20000);
      expect(cfg.mapboxMonthlyCap, 50000);
      expect(cfg.effectiveProvider, 'google');
    });

    test('fromMap resolves platform-restricted keys and auto-switches to Mapbox when cap reached', () {
      final month = ApiKeysConfig.currentUtcMonthKey();
      final cfg = ApiKeysConfig.fromMap({
        'active_map_provider': 'google',
        'auto_fallback': true,
        'google_monthly_cap': 20000,
        'mapbox_monthly_cap': 50000,
        'google_calls': 20000,
        'mapbox_calls': 12,
        'last_synced_month': month,
        'google_maps': {
          'android_key': 'AIza_android',
          'ios_key': 'AIza_ios',
          'web_key': 'AIza_web',
        },
        'mapbox': {
          'android_token': 'pk.android',
          'ios_token': 'pk.ios',
          'web_token': 'pk.web',
        },
      });

      expect(cfg.googleKeyForPlatform(TargetPlatform.android, isWeb: false), 'AIza_android');
      expect(cfg.googleKeyForPlatform(TargetPlatform.iOS, isWeb: false), 'AIza_ios');
      expect(cfg.googleKeyForPlatform(TargetPlatform.android, isWeb: true), 'AIza_web');
      expect(cfg.mapboxTokenForPlatform(TargetPlatform.android, isWeb: false), 'pk.android');
      expect(cfg.isGoogleCapReached, isTrue);
      expect(cfg.effectiveProvider, 'mapbox');
    });

    test('counters roll over to 0 and revert to Google Maps on a new UTC month', () {
      final cfg = ApiKeysConfig.fromMap({
        'active_map_provider': 'google',
        'auto_fallback': true,
        'google_monthly_cap': 20000,
        'google_calls': 25000,
        'last_synced_month': '1999-01',
      });

      expect(cfg.effectiveGoogleCalls, 0);
      expect(cfg.isGoogleCapReached, isFalse);
      expect(cfg.effectiveProvider, 'google');
    });

    test('MapConfigController switches to Mapbox on cap and reverts on reset', () {
      final ctrl = MapConfigController.instance;
      ctrl.resetUsageCounters(persist: false);

      final month = ApiKeysConfig.currentUtcMonthKey();
      ctrl.applyApiKeysConfig(ApiKeysConfig(
        activeMapProvider: 'google',
        autoFallback: true,
        googleMonthlyCap: 2,
        mapboxMonthlyCap: 10,
        googleCalls: 1,
        lastSyncedMonth: month,
        googleAndroidKey: 'AIza_test',
        mapboxAndroidToken: 'pk.test',
        googleWebKey: 'AIza_test',
        mapboxWebToken: 'pk.test',
      ));

      expect(ctrl.effectiveProviderType, MapProviderType.google);

      ctrl.incrementUsage(MapProviderType.google, persist: false);
      expect(ctrl.googleUsageCount, 2);
      expect(ctrl.isGoogleQuotaExceeded, isTrue);
      expect(ctrl.effectiveProviderType, MapProviderType.mapbox);

      ctrl.resetUsageCounters(persist: false);
      expect(ctrl.googleUsageCount, 0);
      expect(ctrl.isGoogleQuotaExceeded, isFalse);
      expect(ctrl.effectiveProviderType, MapProviderType.google);
    });

    test('google_maps.rest_key takes precedence over web_key for HTTP calls and never leaks android_key', () {
      final cfg = ApiKeysConfig.fromMap({
        'active_map_provider': 'google',
        'google_maps': {
          'android_key': 'AIza_android_only',
          'web_key': 'AIza_browser_referer_key',
          'rest_key': 'AIza_unrestricted_rest_key',
        },
      });
      expect(cfg.googleRestKey, 'AIza_unrestricted_rest_key');
      expect((cfg.toMap()['google_maps'] as Map)['rest_key'], 'AIza_unrestricted_rest_key');

      final ctrl = MapConfigController.instance;
      ctrl.applyApiKeysConfig(cfg);
      expect(ctrl.currentConfig.resolvedGoogleHttpKey, 'AIza_unrestricted_rest_key');

      // Fallback to web_key when rest_key is empty.
      ctrl.applyApiKeysConfig(cfg.copyWith(googleRestKey: ''));
      expect(ctrl.currentConfig.resolvedGoogleHttpKey, 'AIza_browser_referer_key');

      // Never fall back to android_key when both rest_key and web_key are empty.
      ctrl.applyApiKeysConfig(cfg.copyWith(googleRestKey: '', googleWebKey: ''));
      expect(ctrl.currentConfig.resolvedGoogleHttpKey, isEmpty);
    });

    test('MapboxService.autocomplete preserves coordinates on PlacePrediction', () async {
      final mockClient = MockClient((req) async {
        return http.Response(
          json.encode({
            'features': [
              {
                'id': 'poi.12345',
                'text': 'Ikeja City Mall',
                'place_name': 'Ikeja City Mall, Alausa, Lagos, Nigeria',
                'center': [3.358, 6.614],
              },
            ],
          }),
          200,
        );
      });

      final service = MapboxService(mockClient);
      final preds = await service.autocomplete('Ikeja', token: 'pk.test_token');
      expect(preds, hasLength(1));
      expect(preds.first.placeId, 'poi.12345');
      expect(preds.first.lat, 6.614);
      expect(preds.first.lng, 3.358);
    });
  });
}
