import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/features/customer/services/location_service.dart';
import 'package:sese_ride/widgets/map_provider.dart';
import 'package:sese_ride/widgets/osm_map_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    LocationService.resetTestSeams();
    SeseUniversalMap.debugTileProviderOverride = null;
  });

  group('Road route resolution, caching, and fallback flags', () {
    test('fetchRoadRoute decodes OSRM road polyline and caches repeated requests',
        () async {
      MapConfigController.instance.updateConfig(
        const GlobalMapConfig(
          activeProvider: 'google',
          apiKey: '',
          mapboxToken: '',
        ),
      );

      var httpCalls = 0;
      // Encoded Google/OSRM polyline with 4 road points near Lagos:
      // [(6.5244, 3.3792), (6.5260, 3.3810), (6.5280, 3.3835), (6.5300, 3.3860)]
      LocationService.customHttpClient = MockClient((request) async {
        httpCalls++;
        expect(request.url.host, 'router.project-osrm.org');
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              {
                'geometry': 'sksf@a_jSwI}IeK{MqJgM',
                'distance': 1420.4,
                'duration': 210.2,
              }
            ],
          }),
          200,
        );
      });

      const pickup = LatLng(6.5244, 3.3792);
      const dropoff = LatLng(6.5300, 3.3860);

      final first = await LocationService.fetchRoadRoute(pickup, dropoff);
      expect(first.isFallback, isFalse);
      expect(first.points.length, greaterThanOrEqualTo(3));
      expect(first.distanceM, 1420);
      expect(first.durationS, 210);
      expect(httpCalls, 1);

      // Second fetch for identical origin/destination hits in-memory route cache.
      final second = await LocationService.fetchRoadRoute(pickup, dropoff);
      expect(second.isFallback, isFalse);
      expect(second.points.length, first.points.length);
      expect(httpCalls, 1);
    });

    test('fetchRoadRoute tags genuine routing failures as fallback without poisoning cache',
        () async {
      MapConfigController.instance.updateConfig(
        const GlobalMapConfig(
          activeProvider: 'google',
          apiKey: '',
          mapboxToken: '',
        ),
      );

      var attempt = 0;
      LocationService.customHttpClient = MockClient((request) async {
        attempt++;
        if (attempt <= 2) {
          return http.Response('error', 500);
        }
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              {
                'geometry': 'sksf@a_jSwI}IeK{MqJgM',
                'distance': 950,
                'duration': 140,
              }
            ],
          }),
          200,
        );
      });

      const pickup = LatLng(6.5244, 3.3792);
      const dropoff = LatLng(6.5300, 3.3860);

      final failed = await LocationService.fetchRoadRoute(pickup, dropoff);
      expect(failed.isFallback, isTrue);
      expect(failed.points, [pickup, dropoff]);
      // Initial request + 1 retry both hit HTTP 500 -> 2 calls.
      expect(attempt, 2);

      // Failed result was not cached, so the next call recovers cleanly.
      final recovered = await LocationService.fetchRoadRoute(pickup, dropoff);
      expect(recovered.isFallback, isFalse);
      expect(recovered.points.length, greaterThanOrEqualTo(3));
      expect(attempt, 3);
    });

    testWidgets('OsmMapView renders dashed vs solid MapRoute cleanly',
        (tester) async {
      SeseUniversalMap.debugTileProviderOverride = const BlankTileProvider();
      final mapController = SeSeMapController();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OsmMapView(
              mapController: mapController,
              initialCenter: const LatLng(6.5244, 3.3792),
              polylines: [
                OsmMapView.route(
                  points: const [
                    LatLng(6.5244, 3.3792),
                    LatLng(6.5260, 3.3810),
                    LatLng(6.5300, 3.3860),
                  ],
                  id: 'road',
                ),
                OsmMapView.route(
                  points: const [
                    LatLng(6.5244, 3.3792),
                    LatLng(6.5300, 3.3860),
                  ],
                  id: 'fallback',
                  isDashed: true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(OsmMapView), findsOneWidget);
    });
  });

  group('IncomingCallOverlay deduplication', () {
    testWidgets('does not show duplicate banner once call is marked dismissed',
        (tester) async {
      PushNotificationService.resetCallDeduplication();

      await tester.pumpWidget(
        const MaterialApp(
          home: IncomingCallOverlay(
            child: Scaffold(body: Text('Home')),
          ),
        ),
      );

      CallServiceManager.instance.presentIncomingCallHint(
        callId: 'call_hint_1',
        callerId: 'driver_1',
        callerName: 'Chidi',
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Chidi'), findsOneWidget);

      // Re-presenting the same active hint callId leaves exactly one banner.
      CallServiceManager.instance.presentIncomingCallHint(
        callId: 'call_hint_1',
        callerId: 'driver_1',
        callerName: 'Chidi',
      );
      await tester.pump();
      expect(find.text('Chidi'), findsOneWidget);

      // Declining/dismissing clears the banner cleanly.
      await tester.tap(find.byKey(const Key('incoming_call_decline_button')));
      await tester.pumpAndSettle();
      expect(find.text('Chidi'), findsNothing);
    });
  });
}
