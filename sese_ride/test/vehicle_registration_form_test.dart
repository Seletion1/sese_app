import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/features/driver/presentation/widgets/photo_guide_modal.dart';
import 'package:sese_ride/features/driver/presentation/widgets/vehicle_registration_form.dart';
import 'package:sese_ride/features/driver/services/driver_fleet_service.dart';

Future<XFile?> _fakePick({required ImageSource source}) async =>
    XFile('/tmp/fake_upload.jpg');

Future<String> _fakeUpload(
        {required String docType, required String localPath}) async =>
    'https://example.com/$docType.jpg';

Future<DateTime?> _fakePickExpiry(VehicleDocSlot slot) async =>
    DateTime.now().add(const Duration(days: 365));

Future<void> _pumpForm(
  WidgetTester tester, {
  void Function(VehicleModel)? onRegistered,
  DriverOnboardingConfig? onboardingConfig,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: VehicleRegistrationForm(
            fleetService: DriverFleetService(),
            driverId: 'test_driver',
            pickImage: _fakePick,
            uploadDocument: _fakeUpload,
            pickExpiryDate: _fakePickExpiry,
            onRegistered: onRegistered,
            onboardingConfig: onboardingConfig,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _selectDropdown(
    WidgetTester tester, String fieldLabel, String option) async {
  final field = find.widgetWithText(
      DropdownButtonFormField<String>, fieldLabel);
  await tester.ensureVisible(field);
  await tester.tap(field);
  await tester.pumpAndSettle();
  await tester.tap(find.text(option).last);
  await tester.pumpAndSettle();
}

Future<void> _selectCategory(
    WidgetTester tester, String option) async {
  final field = find.widgetWithText(
      DropdownButtonFormField<VehicleCategory>, 'Vehicle Scope Category');
  await tester.ensureVisible(field);
  await tester.tap(field);
  await tester.pumpAndSettle();
  await tester.tap(find.text(option).last);
  await tester.pumpAndSettle();
}

Future<void> _uploadChip(WidgetTester tester, String chipLabel) async {
  final chip =
      find.widgetWithText(ActionChip, 'Upload $chipLabel');
  await tester.ensureVisible(chip);
  await tester.tap(chip);
  await tester.pumpAndSettle();
  final cameraOption = find.text('Take Photo (Camera)');
  if (cameraOption.evaluate().isNotEmpty) {
    await tester.tap(cameraOption);
    await tester.pumpAndSettle();
  }
}

void main() {
  group('VehicleRegistrationForm validation', () {
    testWidgets('register stays disabled until everything completes',
        (tester) async {
      await _pumpForm(tester);

      FilledButton btn() => tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Register Vehicle to Fleet'));
      expect(btn().enabled, isFalse);

      // Fill fields only — still disabled without uploads.
      await _selectDropdown(tester, 'Vehicle Make', 'Toyota');
      await _selectDropdown(tester, 'Vehicle Model', 'Corolla');
      await _selectDropdown(
          tester, 'Year', '${catalogYears().first}');
      await _selectDropdown(tester, 'Color', 'Silver');
      await tester.enterText(
          find.widgetWithText(TextField, 'License Plate Number'),
          'LAG-734-XY');
      await tester.pumpAndSettle();
      expect(btn().enabled, isFalse);
    });

    testWidgets('Other make expands a custom text field', (tester) async {
      await _pumpForm(tester);

      await _selectDropdown(tester, 'Vehicle Make', 'Other');
      expect(find.widgetWithText(TextField, 'Custom Make'), findsOneWidget);
      // Custom make → model becomes free text.
      expect(find.widgetWithText(TextField, 'Vehicle Model'), findsOneWidget);
    });

    testWidgets('bicycle hides plate/license/insurance, shows 1 photo slot',
        (tester) async {
      await _pumpForm(tester);
      await _selectCategory(tester, 'Bicycle');

      expect(find.widgetWithText(TextField, 'License Plate Number'),
          findsNothing);
      expect(find.text('Upload Vehicle License'), findsNothing);
      expect(find.text('Upload Full Frame Side Profile'), findsOneWidget);
      expect(find.textContaining('1 angle required'), findsOneWidget);
    });

    testWidgets('motorcycle defaults to Back Photo only when Hub switches are OFF',
        (tester) async {
      await _pumpForm(tester);
      await _selectCategory(tester, 'Motorcycle');

      expect(find.widgetWithText(TextField, 'License Plate Number'),
          findsOneWidget);
      expect(find.text('Upload Vehicle License'), findsNothing);
      expect(find.text('Upload Front View (Plate Visible)'), findsNothing);
      expect(find.text('Upload Back Photo (Plate Visible)'), findsOneWidget);
    });

    testWidgets('photo guide modal lists minimal car plate angles by default',
        (tester) async {
      await _pumpForm(tester);

      final guideBtn = find.text('View Photo Guide');
      await tester.ensureVisible(guideBtn);
      await tester.pumpAndSettle();
      await tester.tap(guideBtn);
      await tester.pumpAndSettle();
      expect(find.text('Photo Guide — Car / Sedan'), findsOneWidget);
      expect(find.text('Front Photo (Plate Visible)'), findsOneWidget);
      expect(find.text('Back Photo (Plate Visible)'), findsOneWidget);
      await tester.tap(find.text('Got It'));
      await tester.pumpAndSettle();
      expect(find.text('Photo Guide — Car / Sedan'), findsNothing);
    });

    testWidgets('default car flow enables and submits with Front + Back plate photos only',
        (tester) async {
      VehicleModel? registered;
      await _pumpForm(tester, onRegistered: (v) => registered = v);

      await _selectDropdown(tester, 'Vehicle Make', 'Toyota');
      await _selectDropdown(tester, 'Vehicle Model', 'Corolla');
      await _selectDropdown(tester, 'Year', '${catalogYears().first}');
      await _selectDropdown(tester, 'Color', 'Silver');
      await tester.enterText(
          find.widgetWithText(TextField, 'License Plate Number'),
          'LAG-734-XY');
      await tester.pumpAndSettle();

      for (final label in [
        'Front Photo (Plate Visible)',
        'Back Photo (Plate Visible)',
      ]) {
        await _uploadChip(tester, label);
        expect(find.text('$label (Attached)'), findsOneWidget);
      }

      final registerFinder =
          find.widgetWithText(FilledButton, 'Register Vehicle to Fleet');
      expect(tester.widget<FilledButton>(registerFinder).enabled, isTrue);
      await tester.ensureVisible(registerFinder);
      await tester.pumpAndSettle();
      await tester.tap(registerFinder);
      await tester.pumpAndSettle();

      expect(registered, isNotNull);
      expect(registered!.licensePlate, 'LAG-734-XY');
      expect(registered!.make, 'Toyota');
      expect(registered!.documents, hasLength(2));
    });

    testWidgets('toggling Hub switches ON re-enables full car compliance docs and 5 angles',
        (tester) async {
      VehicleModel? registered;
      await _pumpForm(
        tester,
        onRegistered: (v) => registered = v,
        onboardingConfig: DriverOnboardingConfig.fullCompliance,
      );

      await _selectDropdown(tester, 'Vehicle Make', 'Toyota');
      await _selectDropdown(tester, 'Vehicle Model', 'Corolla');
      await _selectDropdown(
          tester, 'Year', '${catalogYears().first}');
      await _selectDropdown(tester, 'Color', 'Silver');
      await tester.enterText(
          find.widgetWithText(TextField, 'License Plate Number'),
          'LAG-734-XY');
      await tester.pumpAndSettle();

      for (final label in [
        'Vehicle License',
        'Insurance Certificate',
        'Roadworthiness Certificate',
        'Front Photo (Plate Visible)',
        'Back Photo (Plate Visible)',
        'Driver Side',
        'Passenger Side',
        'Interior / Dashboard',
      ]) {
        await _uploadChip(tester, label);
        expect(find.text('$label (Attached)'), findsOneWidget);
      }

      // Required document expiry dates keep submit disabled until selected.
      expect(
        tester
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Register Vehicle to Fleet'))
            .enabled,
        isFalse,
      );

      for (final key in [
        'vehicle_license',
        'insurance_certificate',
        'roadworthiness',
      ]) {
        final chip = find.byKey(Key('expiry_chip_$key'));
        await tester.ensureVisible(chip);
        await tester.tap(chip);
        await tester.pumpAndSettle();
      }

      final btn = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, 'Register Vehicle to Fleet'));
      expect(btn.enabled, isTrue);

      final registerFinder =
          find.widgetWithText(FilledButton, 'Register Vehicle to Fleet');
      await tester.ensureVisible(registerFinder);
      await tester.pumpAndSettle();
      await tester.tap(registerFinder);
      await tester.pumpAndSettle();

      expect(registered, isNotNull);
      expect(registered!.licensePlate, 'LAG-734-XY');
      expect(registered!.make, 'Toyota');
      expect(registered!.documents, hasLength(8));
      expect(registered!.documentExpiries, hasLength(3));
    });
  });

  group('showVehiclePhotoGuide', () {
    testWidgets('bicycle guide shows its single slot', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => FilledButton(
              onPressed: () => showVehiclePhotoGuide(
                  ctx, VehicleCategory.bicycle),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Full Frame Side Profile'), findsOneWidget);
    });
  });
}
