import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_hub/features/onboarding/presentation/widgets/onboarding_wizard_dialog.dart';
import 'package:sese_hub/features/onboarding/services/hub_onboarding_service.dart';

class _FakeHubOnboardingService implements HubOnboardingService {
  @override
  Future<OnboardingLookupResult> lookupAccount(String identifier) async =>
      const OnboardingLookupResult(exists: false);

  @override
  Future<Map<String, dynamic>> registerUser(
    AdminRegistrationPayload payload,
  ) async =>
      {'success': true};

  @override
  Future<OnboardingOtpResponse> sendOtp(String identifier) async =>
      OnboardingOtpResponse(
        success: true,
        identifier: identifier,
        message: 'OTP sent',
      );

  @override
  Future<String> uploadVerificationPhoto({
    required String path,
    required Uint8List bytes,
  }) async =>
      'https://example.com/$path';

  @override
  Future<bool> verifyOtp(String identifier, String code) async => true;
}

void main() {
  group('OnboardingWizardDialog 4-step flow', () {
    testWidgets('shows 4 steps without separate Live Photo step', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: OnboardingWizardDialog(
              service: _FakeHubOnboardingService(),
            ),
          ),
        ),
      );

      expect(find.text('1. Lookup & OTP'), findsOneWidget);
      expect(find.text('2. Profile'), findsOneWidget);
      expect(find.text('3. Vehicle'), findsOneWidget);
      expect(find.text('4. Review'), findsOneWidget);
      expect(find.text('4. Live Photo'), findsNothing);
      expect(find.text('5. Review'), findsNothing);
    });

    testWidgets(
      'Step 2 Profile mirrors Driver and Customer self-registration including Live Selfie',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OnboardingWizardDialog(
                service: _FakeHubOnboardingService(),
                initialStep: 1,
              ),
            ),
          ),
        );

        // Default role = Driver
        expect(find.text('Step 2: Personal Information'), findsOneWidget);
        expect(find.text('1 · Personal information'), findsOneWidget);
        expect(find.text('2 · Home address'), findsOneWidget);
        expect(
          find.text('3 · Government ID & photo verification'),
          findsOneWidget,
        );
        expect(find.text('4 · Next of Kin / Guarantor'), findsOneWidget);
        expect(find.text('Live Selfie Verification *'), findsOneWidget);
        expect(find.text('Government ID (Front) *'), findsOneWidget);

        // Switch role to Customer
        await tester.tap(find.text('Customer'));
        await tester.pump();

        expect(find.text('Step 2: Identity Verification'), findsOneWidget);
        expect(find.text('3 · Employment / Organisation'), findsOneWidget);
        expect(
          find.text('4 · Government ID & biometric selfie'),
          findsOneWidget,
        );
        expect(find.text('Proof of Address (optional)'), findsOneWidget);
        expect(find.text('4 · Next of Kin / Guarantor'), findsNothing);
        expect(find.text('Live Selfie Verification *'), findsOneWidget);
      },
    );

    testWidgets(
      'Step 3 Vehicle mirrors VehicleRegistrationForm including dynamic category docs',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: OnboardingWizardDialog(
                service: _FakeHubOnboardingService(),
                initialStep: 2,
              ),
            ),
          ),
        );

        expect(find.text('Register New Vehicle to Fleet'), findsOneWidget);
        expect(find.text('Vehicle Scope Category'), findsOneWidget);
        expect(find.text('License Plate Number'), findsOneWidget);
        expect(find.text('Required Documentation Upload:'), findsOneWidget);
        expect(find.text('Inspection Photos:'), findsOneWidget);
        expect(find.text('View Photo Guide'), findsOneWidget);
        expect(
          find.text('5 angles required for Car / Sedan.'),
          findsOneWidget,
        );

        // Switch category to Bicycle -> no plate & 1 angle required
        await tester.tap(find.byType(DropdownButtonFormField<VehicleCategory>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Bicycle').last);
        await tester.pumpAndSettle();

        expect(find.text('License Plate Number'), findsNothing);
        expect(find.text('1 angle required for Bicycle.'), findsOneWidget);
      },
    );
  });
}
