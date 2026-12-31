import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/features/driver/presentation/driver_onboarding_screen.dart';
import 'package:sese_ride/features/driver/presentation/widgets/driver_documents_submission_sheet.dart';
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

  group('DriverOnboardingScreen unified guided wizard', () {
    final testUser = AppUser(
      uid: 'u1',
      fullName: 'Test Driver',
      email: 'driver@example.com',
      phoneNumber: '+2348012345678',
      role: UserRole.driver,
      verificationStatus: DriverVerification.pendingOnboarding,
      createdAt: DateTime(2026, 1, 1),
    );

    testWidgets(
      'launches unified step-by-step Driver Profile wizard (no stacked Quick Driver Setup)',
      (tester) async {
        final stubAuth = StubAuthRepository();
        await tester.pumpWidget(
          MaterialApp(
            home: DriverOnboardingScreen(
              user: testUser,
              auth: stubAuth,
              onboardingConfig: DriverOnboardingConfig.defaults,
            ),
          ),
        );

        expect(find.text('Quick Driver Setup'), findsNothing);
        expect(find.text('Basic information'), findsOneWidget);
        expect(find.text('Step 1 of 7'), findsOneWidget);
        expect(find.byIcon(Icons.arrow_back), findsOneWidget);
        expect(find.text('Close'), findsOneWidget);
        expect(find.text('Plate Number'), findsNothing);
      },
    );

    testWidgets(
      'enables extra steps inline when Hub switches are ON without duplicating fields',
      (tester) async {
        final stubAuth = StubAuthRepository();
        await tester.pumpWidget(
          MaterialApp(
            home: DriverOnboardingScreen(
              user: testUser,
              auth: stubAuth,
              onboardingConfig: const DriverOnboardingConfig(
                requireIdBackPhoto: true,
                requireSeparateDriverLicense: true,
              ),
            ),
          ),
        );

        // 7 base steps + ID Back + Separate Driver's License = 9 steps (for default NIN)
        expect(find.text('Step 1 of 9'), findsOneWidget);
        expect(find.text('Basic information'), findsOneWidget);
      },
    );

    testWidgets(
      'Step 3 Live selfie ignores Google avatar photoUrl and shows portrait guide + Continue',
      (tester) async {
        await tester.pumpWidget(
          const MaterialApp(
            home: DriverDocumentsSubmissionSheet(
              driverId: 'u1',
              initialDriverData: {
                'firstName': 'Test',
                'lastName': 'Driver',
                'dateOfBirth': '1995-01-01',
                'phoneNumber': '+2348012345678',
                'email': 'driver@example.com',
                'homeAddress': '12 Adeola Odeku St, Lagos',
                'photoUrl': 'https://lh3.googleusercontent.com/a/test-avatar=s96-c',
              },
              onboardingConfig: DriverOnboardingConfig.defaults,
            ),
          ),
        );

        // Step 1 -> Step 2 -> Step 3 (Live selfie)
        await tester.tap(find.text('Continue'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Continue'));
        await tester.pumpAndSettle();

        expect(find.text('Step 3 of 7'), findsOneWidget);
        expect(find.text('Live selfie'), findsOneWidget);
        expect(find.text('Continue'), findsOneWidget);
        expect(find.text('Retake Photo'), findsNothing);
        expect(find.text('Use Photo'), findsNothing);
        expect(find.byIcon(Icons.check_circle_rounded), findsNothing);
      },
    );
  });
}
