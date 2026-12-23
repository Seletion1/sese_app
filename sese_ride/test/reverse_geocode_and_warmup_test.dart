import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/features/customer/presentation/customer_dispatch_screen.dart';
import 'package:sese_ride/features/customer/services/location_service.dart';
import 'package:sese_ride/widgets/osm_map_view.dart';

class _FakeHttpClient extends http.BaseClient {
  final Future<http.Response> Function(http.BaseRequest request) handler;

  _FakeHttpClient(this.handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await handler(request);
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(res.body)),
      res.statusCode,
      headers: res.headers,
      request: request,
    );
  }
}

void main() {
  setUp(() {
    LocationService.resetTestSeams();
    GoogleMapsService.callableOverride = null;
    OsmMapView.debugTileProviderOverride = null;
  });

  tearDown(() {
    LocationService.resetTestSeams();
    GoogleMapsService.callableOverride = null;
    OsmMapView.debugTileProviderOverride = null;
    MapConfigController.instance.updateConfig(const GlobalMapConfig());
  });

  group('GoogleMapsService address formatting', () {
    test('cleanReadableAddress strips Plus Codes and duplicate segments', () {
      expect(
        GoogleMapsService.cleanReadableAddress(
          'MFMJ+VM7, Ikorodu, Ikorodu, Lagos, Nigeria',
        ),
        'Ikorodu, Lagos, Nigeria',
      );
      expect(
        GoogleMapsService.cleanReadableAddress('6.65716, 3.48165'),
        '6.65716, 3.48165',
      );
      expect(
        GoogleMapsService.isRawCoordinateString('6.65716, 3.48165'),
        isTrue,
      );
      expect(
        GoogleMapsService.isRawCoordinateString('Bayo Akoleiyan Rd, Ikorodu'),
        isFalse,
      );
    });

    test('pickBestReverseGeocodeAddress skips plus_code and ranks street above neighborhood', () {
      final chosen = GoogleMapsService.pickBestReverseGeocodeAddress([
        {
          'types': ['plus_code'],
          'formatted_address': 'MFMJ+VM7, Ikorodu 104101, Lagos, Nigeria',
        },
        {
          'types': ['neighborhood'],
          'formatted_address': 'Agbede, Lagos, Nigeria',
        },
        {
          'types': ['street_address'],
          'formatted_address': '14 Olafiranye St, Ikorodu, 104101, Lagos',
        },
      ]);
      expect(chosen, '14 Olafiranye St, Ikorodu, 104101, Lagos');
    });

    test('formatNominatimAddress and formatPhotonProperties include postcode and state', () {
      expect(
        LocationService.formatNominatimAddress({
          'address': {
            'house_number': '14',
            'road': 'Olafiranye St',
            'city': 'Ikorodu',
            'postcode': '104101',
            'state': 'Lagos State',
          },
        }),
        '14 Olafiranye St, Ikorodu, 104101, Lagos',
      );
      expect(
        LocationService.formatNominatimAddress({
          'address': {
            'village': 'Agbede',
            'city': 'Ikorodu',
            'postcode': '104101',
            'state': 'Lagos State',
          },
        }),
        'Agbede, Ikorodu, 104101, Lagos',
      );
      expect(
        LocationService.formatPhotonProperties({
          'housenumber': '14',
          'street': 'Olafiranye St',
          'city': 'Ikorodu',
          'postcode': '104101',
          'state': 'Lagos',
        }),
        '14 Olafiranye St, Ikorodu, 104101, Lagos',
      );
    });
  });

  group('LocationService reverseGeocode fallback & rounding cache', () {
    test('falls back cleanly to Nominatim when Google web_key is missing', () async {
      MapConfigController.instance.updateConfig(const GlobalMapConfig(
        activeProvider: 'google',
        apiKey: 'AIzaTestAndroidSdkKeyOnly',
        googleWebKey: '',
        mapboxToken: '',
      ));

      var calls = 0;
      LocationService.customHttpClient = _FakeHttpClient((req) async {
        calls++;
        expect(req.url.host, 'nominatim.openstreetmap.org');
        return http.Response(
          json.encode({
            'address': {
              'road': 'Bayo Akoleiyan Road',
              'suburb': 'Ikorodu',
              'city': 'Lagos',
            },
          }),
          200,
        );
      });

      final first = await LocationService.reverseGeocode(6.65712, 3.48162);
      expect(first, 'Bayo Akoleiyan Road, Ikorodu, Lagos');
      expect(calls, 1);

      // Nearby coordinate within ~4 decimal rounding grid hits cache.
      final second = await LocationService.reverseGeocode(6.65714, 3.48164);
      expect(second, 'Bayo Akoleiyan Road, Ikorodu, Lagos');
      expect(calls, 1);

      // Distant coordinate misses cache and performs a fresh lookup.
      final third = await LocationService.reverseGeocode(6.60180, 3.38500);
      expect(third, 'Bayo Akoleiyan Road, Ikorodu, Lagos');
      expect(calls, 2);
    });

    test('does not cache raw coordinate fallback so retries succeed later', () async {
      MapConfigController.instance.updateConfig(const GlobalMapConfig(
        activeProvider: 'google',
        apiKey: 'AIzaTestAndroidSdkKeyOnly',
        googleWebKey: '',
      ));

      var attempt = 0;
      LocationService.customHttpClient = _FakeHttpClient((req) async {
        attempt++;
        if (attempt == 1) {
          return http.Response('error', 503);
        }
        return http.Response(
          json.encode({
            'address': {
              'road': 'Olafiranye Street',
              'neighbourhood': 'Agbede',
              'city': 'Ikorodu',
            },
          }),
          200,
        );
      });

      final failedFirst = await LocationService.reverseGeocode(6.65716, 3.48165);
      expect(failedFirst, '6.65716, 3.48165');

      final retried = await LocationService.reverseGeocode(6.65716, 3.48165);
      expect(retried, 'Olafiranye Street, Agbede, Ikorodu');
      expect(attempt, 2);
    });
  });

  group('CustomerDispatchScreen stale geocode guard & raw coord indicator', () {
    testWidgets('stale reverse-geocode does not overwrite newer GPS fix', (tester) async {
      OsmMapView.debugTileProviderOverride = BlankTileProvider();
      final firstCallCompleter = Completer<String>();
      var fixCount = 0;

      LocationService.customPositionProvider = () async {
        fixCount++;
        return fixCount == 1
            ? const LatLng(6.65716, 3.48165)
            : const LatLng(6.60180, 3.38500);
      };
      LocationService.customReverseGeocodeProvider = (lat, lng) async {
        if (lat < 6.62) {
          return 'Ikosi Road, Ketu, Lagos';
        }
        return firstCallCompleter.future;
      };

      await tester.pumpWidget(
        const MaterialApp(
          home: CustomerDispatchScreen(
            focusedTitle: 'Sending Package',
          ),
        ),
      );
      await tester.pump();

      // Tap GPS recenter button to start a second newer lookup before the first resolves.
      await tester.tap(find.byIcon(Icons.my_location).first);
      await tester.pump();
      await tester.pump();

      // Newer coordinate address should populate the field.
      expect(find.text('Ikosi Road, Ketu, Lagos'), findsOneWidget);

      // Now complete the older slower request; it must NOT overwrite the newer address.
      firstCallCompleter.complete('Stale Old Street, Ikorodu');
      await tester.pumpAndSettle();

      expect(find.text('Ikosi Road, Ketu, Lagos'), findsOneWidget);
      expect(find.text('Stale Old Street, Ikorodu'), findsNothing);
    });
  });

  group('LocationService.resolvePrediction fallback', () {
    test('falls back when Google Place Details is denied and skips Details for Mapbox IDs', () async {
      MapConfigController.instance.updateConfig(const GlobalMapConfig(
        activeProvider: 'google',
        apiKey: 'AIzaTestAndroid',
        googleRestKey: 'AIzaTestRest',
      ));

      var detailsCalls = 0;
      var geocodeCalls = 0;
      GoogleMapsService.callableOverride = (action, params) async {
        if (action == 'details') {
          detailsCalls++;
          throw const GoogleMapsException(
            'denied',
            'Location search is temporarily unavailable. Please try again.',
          );
        }
        if (action == 'geocode') {
          geocodeCalls++;
          return {
            'address': {
              'placeId': 'ChIJFallback',
              'name': 'Allen Avenue, Ikeja, Lagos',
              'formattedAddress': 'Allen Avenue, Ikeja, Lagos',
              'lat': 6.6018,
              'lng': 3.3515,
            },
          };
        }
        return {};
      };

      final resolvedAfterDenied = await LocationService.resolvePrediction(
        PlaceSuggestion(
          description: 'Allen Avenue, Ikeja, Lagos',
          mainText: 'Allen Avenue',
          secondaryText: 'Ikeja, Lagos',
          lat: 0,
          lng: 0,
          placeId: 'ChIJGooglePlaceId',
        ),
      );
      expect(detailsCalls, 1);
      expect(geocodeCalls, 1);
      expect(resolvedAfterDenied, isNotNull);
      expect(resolvedAfterDenied!.lat, 6.6018);
      expect(resolvedAfterDenied.lng, 3.3515);

      // Mapbox-style placeId (`poi.123`) must skip Google Place Details completely.
      final resolvedMapboxId = await LocationService.resolvePrediction(
        PlaceSuggestion(
          description: 'Allen Avenue, Ikeja, Lagos',
          mainText: 'Allen Avenue',
          lat: 0,
          lng: 0,
          placeId: 'poi.123456',
        ),
      );
      expect(detailsCalls, 1);
      expect(geocodeCalls, 2);
      expect(resolvedMapboxId, isNotNull);
      expect(resolvedMapboxId!.lat, 6.6018);
    });
  });
}
