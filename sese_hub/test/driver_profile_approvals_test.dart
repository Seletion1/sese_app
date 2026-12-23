import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_hub/features/verification/presentation/driver_profile_approvals_tab.dart';

void main() {
  testWidgets(
      'DriverProfileApprovalsTab renders Human Review Desk filters and switches cleanly',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: DriverProfileApprovalsTab(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('filter_human_review_desk')), findsOneWidget);
    expect(find.byKey(const Key('filter_under_review_grace')), findsOneWidget);
    expect(find.byKey(const Key('filter_unverified_grace')), findsOneWidget);

    await tester.tap(find.byKey(const Key('filter_under_review_grace')));
    await tester.pumpAndSettle();
  });

  test('DriverVerification separates pending_onboarding from submitted KYC', () {
    expect(
      DriverVerification.isPendingDriverKycDoc({
        'verificationStatus': 'pending_onboarding',
      }),
      isFalse,
    );
    expect(
      DriverVerification.isIncompleteOnboardingDoc({
        'verificationStatus': 'pending_onboarding',
      }),
      isTrue,
    );
    expect(
      DriverVerification.isPendingDriverKycDoc({
        'verificationStatus': 'pending',
        'profileStatus': 'pending_verification',
        'isPendingReview': true,
      }),
      isTrue,
    );
  });
}
