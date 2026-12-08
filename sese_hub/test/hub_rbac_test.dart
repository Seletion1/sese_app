import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_hub/features/config/services/system_config_service.dart';
import 'package:sese_hub/features/dashboard/presentation/hub_dashboard_screen.dart';
import 'package:sese_hub/features/settings/hub_settings_screen.dart';
import 'package:sese_hub/features/staff/presentation/staff_management_screen.dart';
import 'package:sese_hub/features/staff/services/hub_access_service.dart';

void main() {
  group('AddStaffDialog Gmail + module provisioning', () {
    Future<void> pumpDialog(WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AddStaffDialog(
              provisionerEmail: 'admin@sese.app',
              accessService: HubAccessService(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('offers email field and module tier selection',
        (tester) async {
      await pumpDialog(tester);

      expect(find.text("Admin's Email address"), findsOneWidget);
      expect(find.text('Super Admin'), findsOneWidget);
      expect(find.text('Scoped Sub-Admin'), findsOneWidget);
      expect(find.text('Scoped Permissions Checklist'), findsOneWidget);
    });

    testWidgets('switching to Super Admin displays auto-grant message',
        (tester) async {
      await pumpDialog(tester);

      await tester.tap(find.text('Super Admin'));
      await tester.pumpAndSettle();

      expect(find.text('Super Admin tier automatically grants full system permissions across all modules.'), findsOneWidget);
    });

    testWidgets('switching back to Scoped Sub-Admin restores permissions checklist',
        (tester) async {
      await pumpDialog(tester);

      await tester.tap(find.text('Super Admin'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Scoped Sub-Admin'));
      await tester.pumpAndSettle();

      expect(find.text('Scoped Permissions Checklist'), findsOneWidget);
    });
  });

  group('HubDashboardScreen unified tabs (3-slot + More)', () {
    Future<void> pumpShell(
      WidgetTester tester, {
      required UserRole role,
      bool isOwner = false,
      List<String> permissions = const [],
    }) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        MaterialApp(
          home: HubDashboardScreen(
            configService: SystemConfigService(),
            staffRole: role,
            isOwner: isOwner,
            permissions: permissions,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('fleet + support grants render exactly those tabs in bottom bar',
        (tester) async {
      await pumpShell(tester,
          role: UserRole.admin,
          permissions: const [permFleetVerify, permSupportChat]);

      // Both granted module tabs appear in the 3-slot bottom bar.
      expect(find.text('Fleet & Security'), findsOneWidget);
      expect(find.text('Support Inbox'), findsOneWidget);
      // Un-granted tabs are absent entirely — not in bar, not in More.
      expect(find.text('Dynamic Config'), findsNothing);
      expect(find.text('Staff'), findsNothing);
      expect(find.text('Agent Console'), findsNothing);
      expect(find.text('Logout'), findsNothing);
    });

    testWidgets('dynamic_config grant renders the config tab in bottom bar',
        (tester) async {
      await pumpShell(tester,
          role: UserRole.agent, permissions: const [permDynamicConfig]);

      expect(find.text('Dynamic Config'), findsOneWidget);
      expect(find.text('Fleet & Security'), findsNothing);
      expect(find.text('Support Inbox'), findsNothing);
    });

    testWidgets(
        'owner sees section buttons in scrollable bar and pinned Profile button',
        (tester) async {
      await pumpShell(tester, role: UserRole.superRole, isOwner: true);

      // Owner sees module tabs in the horizontally scrollable bottom bar.
      expect(find.text('Active Rides'), findsOneWidget);
      expect(find.text('Fleet & Security'), findsOneWidget);
      expect(find.text('User Onboarding'), findsOneWidget);
      expect(find.text('Dynamic Config'), findsOneWidget);

      // Stationary pinned Profile button is present.
      expect(find.text('Profile'), findsOneWidget);
      expect(find.byKey(const Key('hub_nav_more')), findsOneWidget);

      // Verify no top-left hamburger menu icon is in the app bar.
      expect(find.byIcon(Icons.menu), findsNothing);

      // Open the Profile drawer and verify shortcuts and settings are accessible.
      await tester.tap(find.byKey(const Key('hub_nav_more')));
      await tester.pumpAndSettle();

      expect(find.text('App Settings'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(Drawer), matching: find.text('Staff')),
          findsOneWidget);
      expect(find.text('Theme / Appearance'), findsOneWidget);
      expect(find.text('Sign Out'), findsOneWidget);
    });

    testWidgets('permission-less staffer collapses to profile, logout in profile',
        (tester) async {
      await pumpShell(tester, role: UserRole.admin);

      expect(find.text('Fleet & Security'), findsNothing);
      expect(find.text('Support Inbox'), findsNothing);
      expect(find.text('Dynamic Config'), findsNothing);
      // No Logout destination in the bar...
      expect(find.text('Logout'), findsNothing);
      // ...Profile renders directly (bar-less single tab) hosting Sign Out.
      expect(find.text('Sign Out'), findsWidgets);
    });

    testWidgets('tapping pinned Profile button opens section sub-list and avatar opens Settings',
        (tester) async {
      // Owner with Fleet permission:
      await pumpShell(tester, role: UserRole.superRole, isOwner: true);

      // Switch to Fleet & Security section
      await tester.tap(find.text('Fleet & Security'));
      await tester.pumpAndSettle();

      // Top-left hamburger icon must NOT be present
      expect(find.byIcon(Icons.menu), findsNothing);

      // Tap pinned Profile button to open Profile & Section sub-list panel
      await tester.tap(find.byKey(const Key('hub_nav_more')));
      await tester.pumpAndSettle();

      // The drawer shows the sub-sections for Fleet Verification
      expect(
          find.descendant(
              of: find.byType(Drawer),
              matching: find.text('Fleet Verification & Security Pipeline Desk')),
          findsOneWidget);
      expect(find.text('Pending Vehicle Registrations'), findsOneWidget);
      expect(find.text('Driver KYC Approvals'), findsOneWidget);

      // Tapping the avatar inside the drawer opens Profile Settings
      expect(find.byKey(const Key('hub_profile_avatar_tap')), findsOneWidget);
      await tester.tap(find.byKey(const Key('hub_profile_avatar_tap')));
      await tester.pumpAndSettle();

      // Settings screen should now be pushed on top
      expect(find.byType(HubSettingsScreen), findsOneWidget);
    });

    testWidgets('User Onboarding tab fits inside 360px phone nav bar without clipping',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await pumpShell(tester, role: UserRole.superRole, isOwner: true);

      final onboardingFinder = find.text('User Onboarding');
      expect(onboardingFinder, findsOneWidget);

      // The entire User Onboarding button rect must stay strictly within the
      // visible nav bar (left of the pinned Profile divider).
      final buttonRect = tester.getRect(
        find.byKey(const Key('hub_nav_onboarding')),
      );
      final moreRect = tester.getRect(find.byKey(const Key('hub_nav_more')));
      expect(buttonRect.right, lessThanOrEqualTo(moreRect.left));
    });
  });

  group('Super-Admin Staff Management card & EditStaffAccessSheet', () {
    testWidgets('self staff card displays You (Protected) and is non-tappable',
        (tester) async {
      var tapped = false;
      const selfRecord = HubStaffRecord(
        email: 'owner@sesetech.com',
        roleRaw: 'Super',
        sequentialId: 'SH0001',
        assignedPermissions: [permStaffManage, permActiveRides],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StaffRecordCard(
              record: selfRecord,
              isSelf: true,
              canManage: false,
              onTap: () => tapped = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('You (Protected)'), findsOneWidget);
      expect(find.text('Manage'), findsNothing);
      expect(tapped, isFalse);
    });

    testWidgets('other staff card displays Manage indicator and status badge',
        (tester) async {
      var tapped = false;
      const otherRecord = HubStaffRecord(
        email: 'bossoulouis2@gmail.com',
        roleRaw: 'Admin',
        sequentialId: 'SH0003',
        status: 'suspended',
        active: false,
        assignedPermissions: [permSupportChat, permActiveRides],
        assignedBy: 'bamiduromichael2@gmail.com',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StaffRecordCard(
              record: otherRecord,
              isSelf: false,
              canManage: true,
              onTap: () => tapped = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Manage'), findsOneWidget);
      expect(find.text('SUSPENDED'), findsOneWidget);
      await tester.tap(find.text('bossoulouis2@gmail.com'));
      expect(tapped, isTrue);
    });

    testWidgets('EditStaffAccessSheet prompts confirmation on Super Admin promotion & permanent revoke',
        (tester) async {
      const record = HubStaffRecord(
        email: 'bossoulouis2@gmail.com',
        roleRaw: 'Admin',
        sequentialId: 'SH0003',
        assignedPermissions: [permSupportChat],
        assignedBy: 'bamiduromichael2@gmail.com',
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EditStaffAccessSheet(
              actorEmail: 'bamiduromichael2@gmail.com',
              isSuperAdmin: true,
              record: record,
              accessService: HubAccessService(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Edit Staff Access & Permissions'), findsOneWidget);
      expect(find.text('SH0003'), findsOneWidget);
      expect(find.text('Save Updated Access'), findsOneWidget);
      expect(find.text('Suspend Access'), findsOneWidget);
      expect(find.text('Revoke Admin Access Permanently'), findsOneWidget);

      // Promoting from Scoped Sub-Admin -> Super Admin triggers confirmation dialog.
      await tester.tap(find.text('Super Admin'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Save Updated Access'));
      await tester.tap(find.text('Save Updated Access'));
      await tester.pumpAndSettle();

      expect(find.text('Promote to Super Admin?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      // Tapping Revoke Admin Access Permanently triggers confirmation dialog.
      await tester.ensureVisible(find.text('Revoke Admin Access Permanently'));
      await tester.tap(find.text('Revoke Admin Access Permanently'));
      await tester.pumpAndSettle();

      expect(find.text('Revoke Admin Access Permanently?'), findsOneWidget);
      expect(find.text('Confirm Revoke'), findsOneWidget);
    });
  });
}
