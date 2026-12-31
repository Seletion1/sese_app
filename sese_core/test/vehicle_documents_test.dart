import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';

void main() {
  group('VehicleDocumentRequirements', () {
    test('bicycle skips plate/license/insurance, needs receipt + ID + 1 photo',
        () {
      final req =
          VehicleDocumentRequirements.forCategory(VehicleCategory.bicycle);
      expect(req.requiresLicensePlate, isFalse);
      expect(
          req.documents.map((s) => s.label),
          containsAll([
            'Purchase Receipt / Proof of Ownership',
            'Government ID',
          ]));
      expect(req.documents.map((s) => s.label),
          isNot(contains('Vehicle License')));
      expect(req.documents.map((s) => s.label),
          isNot(contains('Insurance Certificate')));
      expect(req.inspections, hasLength(1));
      expect(req.inspections.first.label, 'Full Frame Side Profile');
    });

    test('motorcycle/keke need plate docs + required inspection photos', () {
      final moto =
          VehicleDocumentRequirements.forCategory(VehicleCategory.motorcycle);
      expect(moto.requiresLicensePlate, isTrue);
      expect(moto.documents.map((s) => s.label),
          containsAll(['Vehicle License', 'Insurance / Roadworthiness']));
      expect(moto.inspections.map((s) => s.key), [
        'inspection_side_view',
        'inspection_rear_plate',
        'inspection_front_plate',
      ]);

      final keke =
          VehicleDocumentRequirements.forCategory(VehicleCategory.tricycle);
      expect(keke.requiresLicensePlate, isTrue);
      expect(keke.documents.map((s) => s.label),
          containsAll(['Vehicle License', 'Insurance / Roadworthiness']));
      expect(keke.inspections.map((s) => s.key), [
        'inspection_front_plate',
        'inspection_rear_plate',
      ]);
    });

    test('car/van/truck need plate docs + 5 photos', () {
      for (final cat in [
        VehicleCategory.car,
        VehicleCategory.van,
        VehicleCategory.truck
      ]) {
        final req = VehicleDocumentRequirements.forCategory(cat);
        expect(req.requiresLicensePlate, isTrue);
        expect(req.documents.map((s) => s.label),
            containsAll(['Vehicle License', 'Insurance Certificate']));
        expect(req.inspections, hasLength(5));
        expect(
            req.inspections.map((s) => s.label),
            containsAll([
              'Front View',
              'Rear View',
              'Driver Side',
              'Passenger Side',
              'Interior / Dashboard',
            ]));
      }
    });

    test('DriverOnboardingConfig defaults (all OFF) require minimal plate photos only', () {
      const cfg = DriverOnboardingConfig.defaults;
      expect(cfg.requireIdBackPhoto, isFalse);
      expect(cfg.requireSeparateDriverLicense, isFalse);
      expect(cfg.requireVehicleLicense, isFalse);
      expect(cfg.requireVehicleInsurance, isFalse);
      expect(cfg.requireRoadworthiness, isFalse);
      expect(cfg.requireFullInspectionPhotos, isFalse);

      // Motorcycle: Side View + Rear Plate photos, no extra docs
      final moto = VehicleDocumentRequirements.forCategory(
        VehicleCategory.motorcycle,
        onboardingConfig: cfg,
      );
      expect(moto.documents, isEmpty);
      expect(
        moto.inspections.map((s) => s.key),
        ['inspection_side_view', 'inspection_rear_plate'],
      );

      // Car: Front + Back Photos only, no extra docs
      final car = VehicleDocumentRequirements.forCategory(
        VehicleCategory.car,
        onboardingConfig: cfg,
      );
      expect(car.documents, isEmpty);
      expect(
        car.inspections.map((s) => s.key),
        ['inspection_front', 'inspection_rear'],
      );
    });

    test('toggling Hub switches ON immediately re-enables docs and full inspection photos', () {
      const full = DriverOnboardingConfig.fullCompliance;
      final car = VehicleDocumentRequirements.forCategory(
        VehicleCategory.car,
        onboardingConfig: full,
      );
      expect(
        car.documents.map((s) => s.key),
        ['vehicle_license', 'insurance_certificate', 'roadworthiness'],
      );
      expect(car.inspections, hasLength(5));

      final moto = VehicleDocumentRequirements.forCategory(
        VehicleCategory.motorcycle,
        onboardingConfig: full,
      );
      expect(
        moto.documents.map((s) => s.key),
        ['vehicle_license', 'insurance_certificate', 'roadworthiness'],
      );
      expect(moto.inspections, hasLength(3));

      // Duplicate Driver's License guard
      expect(full.shouldAskSeparateDriverLicense('NIN'), isTrue);
      expect(full.shouldAskSeparateDriverLicense("Driver's License"), isFalse);
      expect(DriverOnboardingConfig.defaults.shouldAskSeparateDriverLicense('NIN'), isFalse);
    });

    test('slot keys are stable identifiers shared with the hub desk', () {
      final car =
          VehicleDocumentRequirements.forCategory(VehicleCategory.car);
      expect(car.slots.map((s) => s.key),
          containsAll(['vehicle_license', 'inspection_front']));
      final bike =
          VehicleDocumentRequirements.forCategory(VehicleCategory.bicycle);
      expect(bike.slots.map((s) => s.key),
          containsAll(['purchase_receipt', 'government_id']));
    });
  });
}
