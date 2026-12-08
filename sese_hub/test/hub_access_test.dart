import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_hub/features/staff/services/hub_access_service.dart';

void main() {
  group('Primary owner gate', () {
    test('returns false for non-owner emails and empty values', () {
      expect(isPrimaryOwnerEmail('owner@example.com'), isFalse);
      expect(isPrimaryOwnerEmail(''), isFalse);
      expect(isPrimaryOwnerEmail(null), isFalse);
    });

    test('recognizes configured primary owner email', () {
      expect(isPrimaryOwnerEmail('bamiduromichael2@gmail.com'), isTrue);
      expect(isPrimaryOwnerEmail('BAMIDUROmichael2@GMAIL.COM'), isTrue);
      expect(isPrimaryOwnerEmail('bamiduromichael1@gmail.com'), isTrue);
    });

    test('primary owner checkAccess succeeds immediately without Firestore', () async {
      final service = HubAccessService();
      final result = await service.checkAccess(
        email: 'bamiduromichael2@gmail.com',
      );
      expect(result.qualified, isTrue);
      expect(result.role, UserRole.superRole);
      expect(result.isOwner, isTrue);
    });

    test('unconfigured owner check falls through to registry without Firestore', () async {
      final service = HubAccessService();
      final result = await service.checkAccess(
        email: 'admin@example.com',
      );
      expect(result.qualified, isFalse);
      expect(result.status, HubAccessStatus.verificationError);
    });

    test('empty email fails closed without Firestore', () async {
      final service = HubAccessService();
      final result = await service.checkAccess(email: '   ');
      expect(result.qualified, isFalse);
      expect(result.status, HubAccessStatus.notRegistered);
    });

    test('Firestore being unavailable is a verification error, not "not registered"', () async {
      // Without an initialized Firebase app the registry read cannot run at
      // all. The service must report verificationError (session preserved,
      // retryable) — never notRegistered (which revokes the session).
      final service = HubAccessService();
      final result = await service.checkAccess(email: 'staff@example.com');
      expect(result.qualified, isFalse);
      expect(result.status, HubAccessStatus.verificationError);
      expect(result.error, isNotNull);
    });
  });

  group('hub_staff role parsing', () {
    test('maps Super/Admin/Agent case-insensitively', () {
      expect(parseHubStaffRole('Super'), UserRole.superRole);
      expect(parseHubStaffRole('ADMIN'), UserRole.admin);
      expect(parseHubStaffRole('agent'), UserRole.agent);
    });

    test('unknown roles fail closed', () {
      expect(parseHubStaffRole('Owner'), isNull);
      expect(parseHubStaffRole('customer'), isNull);
      expect(parseHubStaffRole(''), isNull);
      expect(parseHubStaffRole(null), isNull);
    });

    test('role names match the firestore.rules allow-list', () {
      expect(hubStaffRoleName(UserRole.superRole), 'Super');
      expect(hubStaffRoleName(UserRole.admin), 'Admin');
      expect(hubStaffRoleName(UserRole.agent), 'Agent');
    });
  });

  group('visibleTabs unified permissions', () {
    test('owner gets every tab (master control)', () {
      expect(
        visibleTabs(
            role: UserRole.superRole, isOwner: true, permissions: const []),
        [
          HubTab.activeRides,
          HubTab.fleet,
          HubTab.onboarding,
          HubTab.support,
          HubTab.broadcast,
          HubTab.config,
          HubTab.staff,
          HubTab.ratings,
          HubTab.profile,
        ],
      );
    });

    test('Super role keeps all module tabs without staff', () {
      expect(
        visibleTabs(
            role: UserRole.superRole, isOwner: false, permissions: const []),
        [
          HubTab.activeRides,
          HubTab.fleet,
          HubTab.onboarding,
          HubTab.support,
          HubTab.broadcast,
          HubTab.config,
          HubTab.ratings,
          HubTab.profile,
        ],
      );
    });

    test('staff render only explicitly granted tabs', () {
      expect(
        visibleTabs(
          role: UserRole.admin,
          isOwner: false,
          permissions: const [permFleetVerify, permSupportChat],
        ),
        [HubTab.fleet, HubTab.support, HubTab.profile],
      );
      expect(
        visibleTabs(
          role: UserRole.agent,
          isOwner: false,
          permissions: const [permDynamicConfig],
        ),
        [HubTab.config, HubTab.profile],
      );
      expect(
        visibleTabs(
            role: UserRole.admin, isOwner: false, permissions: const []),
        [HubTab.profile],
      );
    });
  });

  group('provisionStaff exclusive authority', () {
    test('non-owner provisioner is refused before any Firestore use',
        () async {
      final service = HubAccessService();
      expect(
        () => service.provisionStaff(
          provisionerEmail: 'super.staff@example.com',
          candidateEmail: 'new.agent@gmail.com',
          role: UserRole.agent,
          assignedPermissions: const [permSupportChat],
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('unauthorized provisioner is rejected', () async {
      final service = HubAccessService();
      expect(
        () => service.provisionStaff(
          provisionerEmail: 'admin@example.com',
          candidateEmail: 'not-an-email',
          role: UserRole.agent,
          assignedPermissions: const [],
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('permission filtering on write', () {
    test('staff_manage is stripped for non-Super roles', () {
      expect(
        filterPermissionsForRole(UserRole.admin,
            [permFleetVerify, permStaffManage, 'nope']),
        [permFleetVerify],
      );
      expect(
        filterPermissionsForRole(
            UserRole.agent, [permSupportChat, permStaffManage]),
        [permSupportChat],
      );
    });

    test('Super retains every known module', () {
      expect(
        filterPermissionsForRole(UserRole.superRole,
            [permStaffManage, permDynamicConfig, 'nope']),
        containsAll([permStaffManage, permDynamicConfig]),
      );
    });
  });

  group('no-role denial message', () {
    test('matches the Gmail-gate spec and reveals no role', () {
      expect(
        hubAccessDeniedMessage,
        'No role assigned at the moment. Please contact administration '
        'for full access.',
      );
      final lower = hubAccessDeniedMessage.toLowerCase();
      expect(lower, isNot(contains('agent')));
      expect(lower, isNot(contains('super')));
      expect(
          RegExp(r'\badmin\b').hasMatch(
              lower.replaceFirst('administration', '')),
          isFalse);
    });
  });

  group('Super-Admin staff mutation & self-protection guards', () {
    test('retains fine-grained sub-section codes in filterPermissionsForRole',
        () {
      expect(
        filterPermissionsForRole(UserRole.admin,
            [permDynamicConfig, secConfigPricing, permStaffManage, 'invalid']),
        unorderedEquals([permDynamicConfig, secConfigPricing]),
      );
    });

    test('parses revoked and suspended status on HubStaffRecord cleanly', () {
      final revoked = HubStaffRecord.fromMap({
        'email': 'ex@example.com',
        'role': 'revoked',
        'active': false,
        'status': 'revoked',
        'sequentialId': 'SH0003',
      });
      expect(revoked.active, isFalse);
      expect(revoked.isRevoked, isTrue);
      expect(revoked.sequentialId, 'SH0003');

      final suspended = HubStaffRecord.fromMap({
        'email': 'paused@example.com',
        'role': 'Admin',
        'active': false,
        'status': 'suspended',
      });
      expect(suspended.active, isFalse);
      expect(suspended.isSuspended, isTrue);
      expect(suspended.isRevoked, isFalse);
    });

    test('non-super actors and self-modification/self-revocation are rejected',
        () async {
      final service = HubAccessService();

      expect(
        () => service.updateStaffAccess(
          actorEmail: 'subadmin@example.com',
          callerIsSuperAdmin: false,
          targetEmail: 'other@example.com',
          role: UserRole.admin,
          assignedPermissions: const [permSupportChat],
        ),
        throwsA(isA<StateError>()),
      );

      expect(
        () => service.updateStaffAccess(
          actorEmail: 'bamiduromichael2@gmail.com',
          callerIsSuperAdmin: true,
          targetEmail: 'BAMIDUROmichael2@GMAIL.COM',
          role: UserRole.admin,
          assignedPermissions: const [permSupportChat],
        ),
        throwsA(isA<StateError>()),
      );

      expect(
        () => service.setStaffSuspended(
          actorEmail: 'super@example.com',
          callerIsSuperAdmin: true,
          targetEmail: 'super@example.com',
          suspended: true,
        ),
        throwsA(isA<StateError>()),
      );

      expect(
        () => service.revokeStaffAccess(
          actorEmail: 'super@example.com',
          callerIsSuperAdmin: true,
          targetEmail: 'SUPER@example.com',
        ),
        throwsA(isA<StateError>()),
      );
    });
  });
}
