import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/features/driver/presentation/widgets/document_compliance_countdown.dart';

void main() {
  group('DocumentCompliancePauseBanner & Badge', () {
    final now = DateTime.utc(2026, 6, 10, 12, 0, 0);

    testWidgets(
      'hides orange expiring-soon banner while keeping circular countdown badge',
      (tester) async {
        final summary = DocumentComplianceSummary(
          items: [
            TrackedDocumentExpiry(
              key: 'driver_license',
              label: "Driver's License",
              source: 'driver',
              expiresAt: now.add(const Duration(hours: 36)),
            ),
          ],
          adminOverrideEnabled: false,
          evaluatedAt: now,
        );

        expect(summary.within7DaysItems, isNotEmpty);
        expect(summary.anyExpired, isFalse);
        expect(summary.shouldShowCountdownBadge, isTrue);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  DocumentComplianceCountdownBadge(
                    driverId: 'drv_1',
                    summary: summary,
                  ),
                  DocumentCompliancePauseBanner(
                    driverId: 'drv_1',
                    summary: summary,
                  ),
                ],
              ),
            ),
          ),
        );

        expect(find.byKey(const Key('doc_expiry_warning_banner')), findsNothing);
        expect(find.textContaining('expires in'), findsNothing);
        expect(find.text('2'), findsOneWidget);
      },
    );

    testWidgets(
      'still shows paused banner when a document has expired',
      (tester) async {
        final summary = DocumentComplianceSummary(
          items: [
            TrackedDocumentExpiry(
              key: 'driver_license',
              label: "Driver's License",
              source: 'driver',
              expiresAt: now.subtract(const Duration(hours: 2)),
            ),
          ],
          adminOverrideEnabled: false,
          evaluatedAt: now,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DocumentCompliancePauseBanner(
                driverId: 'drv_1',
                summary: summary,
              ),
            ),
          ),
        );

        expect(find.byKey(const Key('doc_expiry_pause_banner')), findsOneWidget);
      },
    );
  });
}
