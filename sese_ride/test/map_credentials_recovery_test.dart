import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/widgets/map_provider.dart';
import 'package:sese_ride/widgets/osm_map_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    MapConfigController.instance.resetSnapshotStateForTest();
    SeseUniversalMap.onRefreshCredentials = null;
    SeseUniversalMap.debugTileProviderOverride = null;
    OsmMapView.debugTileProviderOverride = null;
    GmsAvailability.debugOverride = true;
  });

  tearDown(() {
    MapConfigController.instance.resetSnapshotStateForTest();
    SeseUniversalMap.onRefreshCredentials = null;
    SeseUniversalMap.debugTileProviderOverride = null;
    OsmMapView.debugTileProviderOverride = null;
    GmsAvailability.debugOverride = null;
  });

  test('empty pre-auth fallback snapshots do not poison hasReceivedSnapshot', () {
    final ctrl = MapConfigController.instance;
    expect(ctrl.hasReceivedSnapshot, isFalse);

    ctrl.applyApiKeysConfig(const ApiKeysConfig());
    ctrl.applyRemoteKeysConfig(const RemoteKeysConfig());
    expect(ctrl.hasReceivedSnapshot, isFalse);

    // Valid snapshot resolves hasReceivedSnapshot and active config.
    ctrl.applyApiKeysConfig(
      const ApiKeysConfig(
        activeMapProvider: 'google',
        googleAndroidKey: 'AIzaSyValidKey123',
      ),
    );
    expect(ctrl.hasReceivedSnapshot, isTrue);
    expect(ctrl.currentConfig.hasAnyValidProvider, isTrue);
  });

  testWidgets(
      'SeseUniversalMap shows initializing while fetching, then recovers seamlessly when keys arrive without restart',
      (tester) async {
    final ctrl = MapConfigController.instance;
    ctrl.isRefreshingCredentialsNotifier.value = true;

    var refreshCalls = 0;
    SeseUniversalMap.onRefreshCredentials = ({bool force = false}) async {
      refreshCalls++;
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SeseUniversalMap(
            mapContext: MapContext.idlePositioning,
            mapController: SeSeMapController(),
            initialCenter: const LatLng(6.5244, 3.3792),
          ),
        ),
      ),
    );
    await tester.pump();

    // Still initializing -> no false "Map Temporarily Unavailable" error screen.
    expect(find.byKey(const Key('map_initializing_state')), findsOneWidget);
    expect(find.byKey(const Key('map_unconfigured_state')), findsNothing);
    expect(refreshCalls, greaterThanOrEqualTo(1));

    // Simulate post-login/permissions credential arrival (using OsmMapView test seam
    // so GoogleMap platform view isn't created in headless widget test).
    OsmMapView.debugTileProviderOverride = const BlankTileProvider();
    ctrl.applyApiKeysConfig(
      const ApiKeysConfig(
        activeMapProvider: 'mapbox',
        mapboxAndroidToken: 'pk.eyJ1IjoidGVzdCJ9.valid',
      ),
    );
    ctrl.isRefreshingCredentialsNotifier.value = false;
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('map_initializing_state')), findsNothing);
    expect(find.byKey(const Key('map_unconfigured_state')), findsNothing);
  });

  testWidgets(
      'Genuine credential fetch failure shows Retry button that recovers map when tapped',
      (tester) async {
    final ctrl = MapConfigController.instance;
    var attempt = 0;

    SeseUniversalMap.onRefreshCredentials = ({bool force = false}) async {
      attempt++;
      ctrl.isRefreshingCredentialsNotifier.value = true;
      if (attempt == 1) {
        ctrl.markCredentialsFetchOutcome(failed: true);
        ctrl.isRefreshingCredentialsNotifier.value = false;
      } else {
        OsmMapView.debugTileProviderOverride = const BlankTileProvider();
        ctrl.applyApiKeysConfig(
          const ApiKeysConfig(
            activeMapProvider: 'mapbox',
            mapboxAndroidToken: 'pk.eyJ1IjoidGVzdCJ9.recovered',
          ),
        );
        ctrl.isRefreshingCredentialsNotifier.value = false;
      }
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SeseUniversalMap(
            mapContext: MapContext.idlePositioning,
            mapController: SeSeMapController(),
            initialCenter: const LatLng(6.5244, 3.3792),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('map_unconfigured_state')), findsOneWidget);
    expect(find.byKey(const Key('map_retry_button')), findsOneWidget);

    await tester.tap(find.byKey(const Key('map_retry_button')));
    await tester.pumpAndSettle();

    expect(attempt, greaterThanOrEqualTo(2));
    expect(find.byKey(const Key('map_unconfigured_state')), findsNothing);
  });
}
