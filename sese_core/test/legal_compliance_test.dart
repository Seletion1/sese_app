import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';

/// Comprehensive legal compliance tests verifying all official SeseRide legal
/// documents, URLs, guardrails (no internal/secret leakage), and viewer UI.
void main() {
  group('LegalTermsConfig & URLs', () {
    test('default config points to all 3 official sesetech.com URLs', () {
      final config = LegalTermsConfig.defaultConfig();
      expect(config.termsUrl, 'https://sesetech.com/terms');
      expect(config.privacyUrl, 'https://sesetech.com/PrivacyPolicy');
      expect(config.accountDeletionUrl, 'https://sesetech.com/delete');
      expect(config.termsVersion, '2026.11.20');
      expect(config.forceReaccept, isFalse);
    });

    test('toMap and fromMap round-trip preserves all 3 URLs', () {
      const config = LegalTermsConfig(
        termsVersion: '2026.11.20',
        termsUrl: 'https://sesetech.com/terms',
        privacyUrl: 'https://sesetech.com/PrivacyPolicy',
        accountDeletionUrl: 'https://sesetech.com/delete',
        forceReaccept: true,
      );
      final map = config.toMap();
      final parsed = LegalTermsConfig.fromMap(map);

      expect(parsed.termsUrl, 'https://sesetech.com/terms');
      expect(parsed.privacyUrl, 'https://sesetech.com/PrivacyPolicy');
      expect(parsed.accountDeletionUrl, 'https://sesetech.com/delete');
      expect(parsed.forceReaccept, isTrue);
    });

    test('fromMap uses correct defaults for all 3 URLs when data is null', () {
      final config = LegalTermsConfig.fromMap(null);
      expect(config.termsUrl, 'https://sesetech.com/terms');
      expect(config.privacyUrl, 'https://sesetech.com/PrivacyPolicy');
      expect(config.accountDeletionUrl, 'https://sesetech.com/delete');
    });
  });

  group('LegalDocumentContent — Guardrails (Zero Internal Leakage)', () {
    test('no legal document leaks internal systems, secrets, or admin portals', () {
      final allDocs = [
        LegalDocumentContent.termsOfServiceText,
        LegalDocumentContent.rulesAndRegulationsText,
        LegalDocumentContent.privacyPolicyText,
        LegalDocumentContent.accountDeletionText,
      ].join('\n');

      for (final forbidden in [
        'sese_hub',
        'SESE Hub',
        'Hub Admin',
        'SHA-256',
        'HMAC',
        'WebRTC',
        'Agora',
        'Firebase',
        'FCM',
        'Resend',
        'IN_PROGRESS',
        'pending_customer_approval',
        'SYSTEM_ALERT_WINDOW',
        'ACCESS_FINE_LOCATION',
        'ACCESS_BACKGROUND_LOCATION',
      ]) {
        expect(
          allDocs,
          isNot(contains(forbidden)),
          reason: 'Public legal text must not leak internal term: $forbidden',
        );
      }
    });
  });

  group('LegalDocumentContent — Terms & Conditions', () {
    test('contains all 3 official URLs and December 2026 effective date', () {
      final terms = LegalDocumentContent.termsOfServiceText;
      expect(terms, contains('December 23, 2026'));
      expect(terms, contains('https://sesetech.com/terms'));
      expect(terms, contains('https://sesetech.com/PrivacyPolicy'));
      expect(terms, contains('https://sesetech.com/delete'));
    });

    test('contains required business, liability, and safety clauses', () {
      final terms = LegalDocumentContent.termsOfServiceText;
      expect(terms, contains('SESE TECHNOLOGY LTD'));
      expect(terms, contains('₦50,000'));
      expect(terms, contains('local currency'));
      expect(terms, contains('forty-eight (48) hours'));
      expect(terms, contains('Support Chat'));
      expect(terms, contains('NEVER argue, fight'));
      expect(terms, contains('do NOT replace official emergency services'));
      expect(terms, contains('Federal Republic of Nigeria'));
    });

    test('title is correct', () {
      expect(
        LegalDocumentContent.titleFor(LegalDocType.terms),
        'Terms & Conditions',
      );
    });
  });

  group('LegalDocumentContent — Rules & Regulations', () {
    test('covers prohibited items, ₦50,000 cap, conduct rules, and appeals', () {
      final rules = LegalDocumentContent.rulesAndRegulationsText;
      expect(rules, contains('PROHIBITED & RESTRICTED ITEMS'));
      expect(rules, contains('Weapons & Harmful Equipment'));
      expect(rules, contains('Hard Drugs & Illicit Substances'));
      expect(rules, contains('Hazardous & Dangerous Materials'));
      expect(rules, contains('₦50,000'));
      expect(rules, contains('local currency'));
      expect(rules, contains('Fight or Confront Over Payment'));
      expect(rules, contains('Support Chat'));
      expect(rules, contains('CUSTOMER CODE OF CONDUCT'));
      expect(rules, contains('Fair Appeal & Review Process'));
    });

    test('title is correct', () {
      expect(
        LegalDocumentContent.titleFor(LegalDocType.rules),
        'Rules & Regulations',
      );
    });
  });

  group('LegalDocumentContent — Privacy Policy', () {
    test('contains all 3 official URLs and NDPA 2023 + store disclosures', () {
      final privacy = LegalDocumentContent.privacyPolicyText;
      expect(privacy, contains('December 23, 2026'));
      expect(privacy, contains('https://sesetech.com/PrivacyPolicy'));
      expect(privacy, contains('https://sesetech.com/delete'));
      expect(privacy, contains('https://sesetech.com/terms'));
      expect(privacy, contains('Nigeria Data Protection Act, 2023'));
      expect(privacy, contains('Nigeria Data Protection Commission (NDPC)'));
      expect(privacy, contains('Background Location'));
      expect(privacy, contains('does NOT sell'));
      expect(privacy, contains('does NOT store raw full payment card numbers'));
      expect(privacy, contains('privacy@sesetech.com'));
    });

    test('title is correct', () {
      expect(
        LegalDocumentContent.titleFor(LegalDocType.privacy),
        'Privacy Policy',
      );
    });
  });

  group('LegalDocumentContent — Account Deletion Policy', () {
    test('covers NDPA rights, prerequisites, and 30-day retention', () {
      final deletion = LegalDocumentContent.accountDeletionText;
      expect(deletion, contains('ACCOUNT & DATA DELETION POLICY'));
      expect(deletion, contains('Nigeria Data Protection Act, 2023'));
      expect(deletion, contains('thirty (30) days'));
      expect(deletion, contains('₦0.00'));
      expect(deletion, contains('support@sesetech.com'));
      expect(deletion, contains('privacy@sesetech.com'));
    });

    test('title is correct', () {
      expect(
        LegalDocumentContent.titleFor(LegalDocType.accountDeletion),
        'Account & Data Deletion',
      );
    });
  });

  group('LegalDocumentViewer Widget', () {
    testWidgets('renders Terms & Conditions title cleanly', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LegalDocumentViewer(type: LegalDocType.terms)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Terms & Conditions'), findsOneWidget);
      expect(
        find.text('Official SESE Technology LTD Compliance Document'),
        findsOneWidget,
      );
      expect(find.byType(SelectableText), findsOneWidget);
    });

    testWidgets('renders Rules & Regulations title and icon cleanly', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LegalDocumentViewer(type: LegalDocType.rules)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Rules & Regulations'), findsOneWidget);
      expect(find.byIcon(Icons.gavel_outlined), findsOneWidget);
    });

    testWidgets('renders Privacy Policy title and icon cleanly', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LegalDocumentViewer(type: LegalDocType.privacy)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Privacy Policy'), findsOneWidget);
      expect(find.byIcon(Icons.privacy_tip_outlined), findsOneWidget);
    });

    testWidgets('renders Account Deletion title and icon cleanly', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: LegalDocumentViewer(type: LegalDocType.accountDeletion),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Account & Data Deletion'), findsOneWidget);
      expect(find.byIcon(Icons.person_remove_outlined), findsOneWidget);
    });
  });
}
