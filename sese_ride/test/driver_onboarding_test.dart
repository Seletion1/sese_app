import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/features/driver/presentation/driver_onboarding_screen.dart';
import 'package:sese_ride/features/trips/models/trip_models.dart';
import 'package:sese_ride/widgets/osm_map_view.dart';

void main() {
  // Onboarding embeds the address LocationPickerMap: placeholder seam so
  // widget tests never touch network tiles or a native platform view.
  setUp(() {
    OsmMapView.debugTileProviderOverride = const BlankTileProvider();
  });
  tearDown(() {
    OsmMapView.debugTileProviderOverride = null;
  });

  group('Verified customer ride tags', () {
    test('TripDraft carries isVerifiedCustomer (default false)', () {
      const draft = TripDraft(
        customerId: 'c1',
        pickupLat: 6.5,
        pickupLng: 3.3,
        pickupAddress: 'A',
        pickupPhone: '08161561592',
        dropoffLat: 6.6,
        dropoffLng: 3.4,
        dropoffAddress: 'B',
        dropoffPhone: '07080286030',
        serviceType: 'ride',
        selectedTiers: ['comfort'],
        fareToken: 'tok',
        distanceKm: 10,
        durationMins: 20,
      );
      expect(draft.toMap()['isVerifiedCustomer'], isFalse);
      const verified = TripDraft(
        customerId: 'c1',
        pickupLat: 6.5,
        pickupLng: 3.3,
        pickupAddress: 'A',
        pickupPhone: '08161561592',
        dropoffLat: 6.6,
        dropoffLng: 3.4,
        dropoffAddress: 'B',
        dropoffPhone: '07080286030',
        serviceType: 'ride',
        selectedTiers: ['comfort'],
        fareToken: 'tok',
        distanceKm: 10,
        durationMins: 20,
        isVerifiedCustomer: true,
      );
      expect(verified.toMap()['isVerifiedCustomer'], isTrue);
    });

    test('ActiveTrip.fromMap reads the verified flag', () {
      final trip = ActiveTrip.fromMap('t1', {
        'status': 'SEARCHING_DRIVER',
        'customerId': 'c1',
        'isVerifiedCustomer': true,
      });
      expect(trip.isVerifiedCustomer, isTrue);
      final plain = ActiveTrip.fromMap('t2', {
        'status': 'SEARCHING_DRIVER',
        'customerId': 'c1',
      });
      expect(plain.isVerifiedCustomer, isFalse);
    });
  });

  group('DriverOnboardingScreen navigation and exit controls', () {
    final testUser = AppUser(
      uid: 'u1',
      fullName: 'Test Driver',
      email: 'driver@example.com',
      phoneNumber: '+2348012345678',
      role: UserRole.driver,
      verificationStatus: DriverVerification.pendingOnboarding,
      createdAt: DateTime(2026, 1, 1),
    );

    testWidgets('renders SeseAppBar back arrow and Cancel action button', (tester) async {
      final stubAuth = StubAuthRepository();
      await tester.pumpWidget(
        MaterialApp(
          home: DriverOnboardingScreen(
            user: testUser,
            auth: stubAuth,
          ),
        ),
      );

      expect(find.text('Step 2: Personal Information'), findsOneWidget);
      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Cancel'), findsOneWidget);
    });

    testWidgets('tapping Cancel opens Exit Registration dialog', (tester) async {
      final stubAuth = StubAuthRepository();
      await tester.pumpWidget(
        MaterialApp(
          home: DriverOnboardingScreen(
            user: testUser,
            auth: stubAuth,
          ),
        ),
      );

      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();

      expect(find.text('Exit Registration?'), findsOneWidget);
      expect(find.text('Switch to Customer Mode'), findsOneWidget);
      expect(find.text('Sign Out'), findsOneWidget);
      expect(find.text('Continue Registration'), findsOneWidget);
    });
  });
}
