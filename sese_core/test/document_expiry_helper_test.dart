import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';

void main() {
  group('DocumentComplianceSummary', () {
    final baseNow = DateTime.utc(2026, 6, 10, 12, 0, 0);

    test('formats circular countdown badge as 3 -> 2 -> 1 -> Xm -> 0', () {
      expect(
        DocumentComplianceSummary.formatCountdownBadge(
            const Duration(hours: 60)),
        '3',
      );
      expect(
        DocumentComplianceSummary.formatCountdownBadge(
            const Duration(hours: 36)),
        '2',
      );
      expect(
        DocumentComplianceSummary.formatCountdownBadge(
            const Duration(hours: 12)),
        '1',
      );
      expect(
        DocumentComplianceSummary.formatCountdownBadge(
            const Duration(minutes: 54)),
        '54m',
      );
      expect(
        DocumentComplianceSummary.formatCountdownBadge(Duration.zero),
        '0',
      );
      expect(
        DocumentComplianceSummary.formatCountdownBadge(
            const Duration(minutes: -5)),
        '0',
      );
    });

    test('pauses receiving orders when expired unless Hub admin override is active', () {
      final veh = VehicleModel(
        id: 'veh_1',
        driverId: 'drv_1',
        category: VehicleCategory.car,
        make: 'Toyota',
        model: 'Corolla',
        year: 2020,
        licensePlate: 'AGL874QM',
        color: 'Black',
        documentExpiries: {
          'vehicle_license': baseNow.subtract(const Duration(minutes: 10)),
        },
        createdAt: baseNow,
        updatedAt: baseNow,
      );

      final paused = DocumentComplianceSummary.evaluate(
        driverData: const <String, dynamic>{},
        vehicles: [veh],
        now: baseNow,
      );
      expect(paused.anyExpired, isTrue);
      expect(paused.isOrderReceivingPaused, isTrue);
      expect(paused.shouldShowCountdownBadge, isTrue);
      expect(paused.countdownBadgeLabel, '0');

      final overridden = DocumentComplianceSummary.evaluate(
        driverData: {
          'adminDocumentOverride': {
            'enabled': true,
            'reason': 'Temporary grace approved',
            'overriddenBySeqId': 'SH0001',
            'expiresAt': baseNow.add(const Duration(hours: 24)).toIso8601String(),
          },
        },
        vehicles: [veh],
        now: baseNow,
      );
      expect(overridden.isAdminOverrideActive, isTrue);
      expect(overridden.isOrderReceivingPaused, isFalse);
      expect(overridden.shouldShowCountdownBadge, isFalse);
    });
  });
}
