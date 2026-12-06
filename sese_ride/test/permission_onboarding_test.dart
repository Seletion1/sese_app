import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/features/permissions/permission_item_model.dart';
import 'package:sese_ride/features/permissions/permission_onboarding_gate.dart';
import 'package:sese_ride/features/permissions/permission_onboarding_screen.dart';
import 'package:sese_ride/features/permissions/permission_onboarding_service.dart';
import 'package:sese_ride/features/settings/screens/settings_screen.dart';
import 'package:sese_ride/widgets/map_provider.dart';
import 'package:sese_ride/widgets/osm_map_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();
    SeseUniversalMap.debugTileProviderOverride = BlankTileProvider();
    PermissionOnboardingService.resetForTesting();
  });

  group('PermissionItem Bundles', () {
    test('bundleForCustomer includes Location, Notifications, Camera, Microphone, and Contacts', () {
      final customerBundle = PermissionItem.bundleForCustomer();
      expect(customerBundle.map((e) => e.id).toList(), [
        'location',
        'notifications',
        'photos_storage',
        'microphone',
        'contacts',
      ]);
      expect(customerBundle[0].title, 'Location Access');
      expect(customerBundle[0].isMandatory, isTrue);
      expect(customerBundle[1].title, 'Notifications');
      expect(customerBundle[1].isMandatory, isTrue);
      expect(customerBundle[2].title, 'Camera & Photos');
      expect(customerBundle[2].isMandatory, isFalse);
      expect(customerBundle[3].title, 'Microphone (Calls & Voice)');
      expect(customerBundle[3].isMandatory, isFalse);
      expect(customerBundle[4].title, 'Contacts');
      expect(customerBundle[4].isMandatory, isFalse);
    });

    test('bundleForDriver includes Precise & Background Location, Foreground Location Service, Notifications, Camera, Microphone, Overlay, and Background Pop-ups', () {
      final driverBundle = PermissionItem.bundleForDriver();
      expect(driverBundle.map((e) => e.id).toList(), [
        'precise_location',
        'background_location',
        'foreground_location_service',
        'notifications',
        'photos_storage',
        'microphone',
        'overlay_bubble',
        'background_popups',
      ]);
      expect(driverBundle[0].title, 'Precise Location');
      expect(driverBundle[0].isMandatory, isTrue);
      expect(driverBundle[1].title, 'Background Location');
      expect(driverBundle[1].kind, PermissionKind.backgroundLocation);
      expect(driverBundle[1].isMandatory, isFalse);
      expect(driverBundle[2].title, 'Foreground Location Service');
      expect(driverBundle[2].isMandatory, isTrue);
      expect(driverBundle[3].title, 'Notifications');
      expect(driverBundle[4].title, 'Camera & Documents');
      expect(driverBundle[5].title, 'Microphone (Calls & Voice)');
      expect(driverBundle[6].title, 'Display Over Other Apps');
      expect(driverBundle[6].kind, PermissionKind.systemSettings);
      expect(driverBundle[6].isMandatory, isTrue);
      expect(driverBundle[7].title, 'Background Pop-ups & Full-Screen Alerts');
      expect(driverBundle[7].kind, PermissionKind.systemSettings);
      expect(driverBundle[7].isMandatory, isFalse);
    });

    test('bundleForRole routes correct bundle for UserRole', () {
      expect(PermissionItem.bundleForRole(UserRole.customer).length, 5);
      expect(PermissionItem.bundleForRole(UserRole.driver).length, 8);
    });
  });

  group('PermissionOnboardingService Persistence', () {
    test('isCompleted returns false initially for fresh user', () async {
      final isDone = await PermissionOnboardingService.isCompleted(
        userId: 'user-123',
        role: UserRole.customer,
      );
      expect(isDone, isFalse);
    });

    test('setCompleted sets flag and makes isCompleted return true', () async {
      await PermissionOnboardingService.setCompleted(
        userId: 'user-123',
        role: UserRole.customer,
      );
      final isDone = await PermissionOnboardingService.isCompleted(
        userId: 'user-123',
        role: UserRole.customer,
      );
      expect(isDone, isTrue);
    });

    test('requestOrOpenSettings routes runtime, permanentlyDenied, and systemSettings appropriately', () async {
      final statusMap = <String, PermissionStatus>{
        'microphone': PermissionStatus.denied,
        'contacts': PermissionStatus.permanentlyDenied,
        'overlay_bubble': PermissionStatus.denied,
      };
      final requestedIds = <String>[];
      final openedSystemSettingsIds = <String>[];
      var openedAppSettingsCount = 0;

      PermissionOnboardingService.debugCheckStatusOverride =
          (item) async => statusMap[item.id] ?? PermissionStatus.denied;
      PermissionOnboardingService.debugRequestOverride = (item) async {
        requestedIds.add(item.id);
        if (item.kind == PermissionKind.systemSettings) {
          openedSystemSettingsIds.add(item.id);
        }
        statusMap[item.id] = PermissionStatus.granted;
        return PermissionStatus.granted;
      };
      PermissionOnboardingService.debugOpenSettingsOverride = () async {
        openedAppSettingsCount += 1;
        statusMap['contacts'] = PermissionStatus.granted;
        return true;
      };

      final customerItems = PermissionItem.bundleForCustomer();
      final micItem = customerItems.firstWhere((e) => e.id == 'microphone');
      final contactsItem = customerItems.firstWhere((e) => e.id == 'contacts');
      final overlayItem = PermissionItem.bundleForDriver()
          .firstWhere((e) => e.id == 'overlay_bubble');

      // 1. Denied runtime permission -> triggers runtime request directly
      final micResult =
          await PermissionOnboardingService.requestOrOpenSettings(micItem);
      expect(micResult, PermissionStatus.granted);
      expect(requestedIds, ['microphone']);
      expect(openedAppSettingsCount, 0);

      // 2. Permanently denied runtime permission -> opens OS App Settings directly
      final contactsResult =
          await PermissionOnboardingService.requestOrOpenSettings(contactsItem);
      expect(contactsResult, PermissionStatus.granted);
      expect(openedAppSettingsCount, 1);
      expect(requestedIds, ['microphone']);

      // 3. System settings item -> routes to dedicated OS settings handler
      final overlayResult =
          await PermissionOnboardingService.requestOrOpenSettings(overlayItem);
      expect(overlayResult, PermissionStatus.granted);
      expect(openedSystemSettingsIds, ['overlay_bubble']);
    });
  });

  group('PermissionOnboardingScreen UI Widget Tests', () {
    final testUser = AppUser(
      uid: 'test-user-1',
      fullName: 'Test User',
      email: 'test@example.com',
      phoneNumber: '08000000000',
      role: UserRole.customer,
      createdAt: DateTime.now(),
    );

    testWidgets('Renders Customer role permission cards and skip button correctly',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingScreen(
            user: testUser,
            role: UserRole.customer,
            onCompleted: () {},
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('Permissions Required'), findsOneWidget);
      expect(find.text('Location Access'), findsOneWidget);
      expect(find.text('Notifications'), findsOneWidget);
      expect(find.text('Camera & Photos'), findsOneWidget);
      expect(find.text('Microphone (Calls & Voice)'), findsOneWidget);
      expect(find.text('Contacts'), findsOneWidget);
      expect(
          find.textContaining('Required to find nearby rides'), findsOneWidget);
      expect(find.byKey(const Key('grant_permissions_button')), findsOneWidget);
      expect(find.byKey(const Key('skip_permissions_button')), findsOneWidget);
      expect(find.byKey(const Key('proceed_without_all_button')), findsOneWidget);
    });

    testWidgets('Renders Driver role permission cards correctly',
        (WidgetTester tester) async {
      final driverUser = AppUser(
        uid: 'test-driver-1',
        fullName: 'Test Driver',
        email: 'driver@example.com',
        phoneNumber: '08000000001',
        role: UserRole.driver,
        createdAt: DateTime.now(),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingScreen(
            user: driverUser,
            role: UserRole.driver,
            onCompleted: () {},
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('Permissions Required'), findsOneWidget);
      expect(find.text('Precise Location'), findsOneWidget);
      expect(find.text('Background Location'), findsOneWidget);
      expect(find.text('Foreground Location Service'), findsOneWidget);
      expect(find.text('Notifications'), findsOneWidget);
      expect(find.text('Camera & Documents'), findsOneWidget);
      expect(find.text('Microphone (Calls & Voice)'), findsOneWidget);
      expect(find.text('Display Over Other Apps'), findsOneWidget);
      expect(find.text('Background Pop-ups & Full-Screen Alerts'), findsOneWidget);
    });

    testWidgets('Tapping individual cards triggers runtime request or OS settings and refreshes on resume',
        (WidgetTester tester) async {
      final statusMap = <String, PermissionStatus>{
        'location': PermissionStatus.denied,
        'notifications': PermissionStatus.denied,
        'photos_storage': PermissionStatus.denied,
        'microphone': PermissionStatus.denied,
        'contacts': PermissionStatus.permanentlyDenied,
      };
      final requestedIds = <String>[];
      var openedAppSettings = 0;

      PermissionOnboardingService.debugCheckStatusOverride =
          (item) async => statusMap[item.id] ?? PermissionStatus.denied;
      PermissionOnboardingService.debugRequestOverride = (item) async {
        requestedIds.add(item.id);
        statusMap[item.id] = PermissionStatus.granted;
        return PermissionStatus.granted;
      };
      PermissionOnboardingService.debugOpenSettingsOverride = () async {
        openedAppSettings += 1;
        return true;
      };

      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingScreen(
            user: testUser,
            role: UserRole.customer,
            onCompleted: () {},
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Permanently denied card shows "Settings" badge and opens OS App Settings on tap
      expect(find.text('Settings'), findsOneWidget);
      expect(find.text('Grant Permissions (0/5)'), findsOneWidget);

      final micCard = find.byKey(const Key('permission_card_microphone'));
      await tester.ensureVisible(micCard);
      await tester.tap(micCard);
      await tester.pumpAndSettle();

      expect(requestedIds, ['microphone']);
      expect(find.text('Granted'), findsOneWidget);
      expect(find.text('Grant Permissions (1/5)'), findsOneWidget);

      final contactsCard = find.byKey(const Key('permission_card_contacts'));
      await tester.ensureVisible(contactsCard);
      await tester.tap(contactsCard);
      await tester.pumpAndSettle();

      expect(openedAppSettings, 1);

      // Simulate user granting Contacts in OS settings and returning to the app
      statusMap['contacts'] = PermissionStatus.granted;
      tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      expect(find.text('Granted'), findsNWidgets(2));
      expect(find.text('Settings'), findsNothing);
      expect(find.text('Grant Permissions (2/5)'), findsOneWidget);
    });

    testWidgets('Granting Precise Location or mandatory items alone does not auto-navigate while other items remain ungranted',
        (WidgetTester tester) async {
      final driverUser = AppUser(
        uid: 'test-driver-partial',
        fullName: 'Driver Partial',
        email: 'driver-partial@example.com',
        phoneNumber: '08000000009',
        role: UserRole.driver,
        createdAt: DateTime.now(),
      );
      final statusMap = <String, PermissionStatus>{
        'precise_location': PermissionStatus.denied,
        'background_location': PermissionStatus.denied,
        'notifications': PermissionStatus.granted,
        'photos_storage': PermissionStatus.denied,
        'microphone': PermissionStatus.denied,
        'overlay_bubble': PermissionStatus.granted,
        'background_popups': PermissionStatus.denied,
      };
      var completedCalled = false;

      PermissionOnboardingService.debugCheckStatusOverride =
          (item) async => statusMap[item.id] ?? PermissionStatus.denied;
      PermissionOnboardingService.debugRequestOverride = (item) async {
        statusMap[item.id] = PermissionStatus.granted;
        return PermissionStatus.granted;
      };

      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingScreen(
            user: driverUser,
            role: UserRole.driver,
            onCompleted: () => completedCalled = true,
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('Grant Permissions (2/8)'), findsOneWidget);
      expect(completedCalled, isFalse);

      // Grant Precise Location (making all mandatory items granted: 3/8)
      final preciseLocCard =
          find.byKey(const Key('permission_card_precise_location'));
      await tester.ensureVisible(preciseLocCard);
      await tester.tap(preciseLocCard);
      await tester.pumpAndSettle();

      // Must NOT kick user out early while 5 permissions remain ungranted
      expect(completedCalled, isFalse);
      expect(find.text('Permissions Required'), findsOneWidget);
      expect(find.text('Grant Permissions (3/8)'), findsOneWidget);

      // Grant remaining permissions via bulk Grant Permissions button -> 8/8 completes
      await tester.tap(find.byKey(const Key('grant_permissions_button')));
      await tester.pumpAndSettle();

      expect(completedCalled, isTrue);
      expect(find.text('Continue (8/8)'), findsOneWidget);
    });

    testWidgets('Skip for now opens confirmation sheet and allows continuing anyway',
        (WidgetTester tester) async {
      bool completedCalled = false;

      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingScreen(
            user: testUser,
            role: UserRole.customer,
            onCompleted: () {
              completedCalled = true;
            },
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Tap "Skip for now"
      await tester.tap(find.byKey(const Key('skip_permissions_button')));
      await tester.pumpAndSettle();

      // Confirmation sheet should be visible
      expect(find.text('Proceed with Limited Features?'), findsOneWidget);
      expect(find.byKey(const Key('stay_and_grant_button')), findsOneWidget);
      expect(find.byKey(const Key('confirm_proceed_without_permissions')), findsOneWidget);

      // Tap "Continue Anyway"
      await tester.tap(find.byKey(const Key('confirm_proceed_without_permissions')));
      await tester.pumpAndSettle();

      expect(completedCalled, isTrue);

      // Verify persistence was saved
      final isDone = await PermissionOnboardingService.isCompleted(
        userId: testUser.uid,
        role: UserRole.customer,
      );
      expect(isDone, isTrue);
    });

    testWidgets('Proceed with limited features allows user to Stay & Grant',
        (WidgetTester tester) async {
      bool completedCalled = false;

      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingScreen(
            user: testUser,
            role: UserRole.customer,
            onCompleted: () {
              completedCalled = true;
            },
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Tap "Proceed with limited features"
      await tester.tap(find.byKey(const Key('proceed_without_all_button')));
      await tester.pumpAndSettle();

      expect(find.text('Proceed with Limited Features?'), findsOneWidget);

      // Tap "Stay & Grant"
      await tester.tap(find.byKey(const Key('stay_and_grant_button')));
      await tester.pumpAndSettle();

      // Sheet dismissed, onCompleted not called, remains on onboarding screen
      expect(completedCalled, isFalse);
      expect(find.text('Proceed with Limited Features?'), findsNothing);
      expect(find.text('Permissions Required'), findsOneWidget);
    });
  });

  group('PermissionOnboardingGate Routing Tests', () {
    final testUser = AppUser(
      uid: 'gate-user-1',
      fullName: 'Gate User',
      email: 'gate@example.com',
      phoneNumber: '08000000002',
      role: UserRole.customer,
      createdAt: DateTime.now(),
    );

    testWidgets('Displays PermissionOnboardingScreen when onboarding not completed',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingGate(
            user: testUser,
            role: UserRole.customer,
            child: const Text('CUSTOMER HOME SHELL CONTENT'),
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('CUSTOMER HOME SHELL CONTENT'), findsNothing);
      expect(find.text('Permissions Required'), findsOneWidget);
    });

    testWidgets('Renders child content directly when onboarding is completed',
        (WidgetTester tester) async {
      await PermissionOnboardingService.setCompleted(
        userId: testUser.uid,
        role: UserRole.customer,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PermissionOnboardingGate(
            user: testUser,
            role: UserRole.customer,
            child: const Text('CUSTOMER HOME SHELL CONTENT'),
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('CUSTOMER HOME SHELL CONTENT'), findsOneWidget);
      expect(find.text('Permissions Required'), findsNothing);
    });
  });

  group('SettingsScreen App Permissions Integration', () {
    final testUser = AppUser(
      uid: 'settings-user-1',
      fullName: 'Settings User',
      email: 'settings@example.com',
      phoneNumber: '08000000003',
      role: UserRole.customer,
      createdAt: DateTime.now(),
    );

    testWidgets('SettingsScreen App Permissions row opens Permissions Required board without auto-closing',
        (WidgetTester tester) async {
      PermissionOnboardingService.debugCheckStatusOverride = (item) async {
        return item.isMandatory
            ? PermissionStatus.granted
            : PermissionStatus.denied;
      };

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            user: testUser,
            auth: StubAuthRepository(),
            isDriver: false,
          ),
        ),
      );

      await tester.pumpAndSettle();

      final appPermissionsTile =
          find.byKey(const Key('settings_app_permissions_tile'));
      await tester.scrollUntilVisible(
        appPermissionsTile,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('App Permissions'), findsOneWidget);

      await tester.tap(appPermissionsTile);
      await tester.pumpAndSettle();

      expect(find.text('Permissions Required'), findsOneWidget);
      expect(find.byKey(const Key('close_permissions_button')), findsOneWidget);
      expect(find.byKey(const Key('skip_permissions_button')), findsNothing);
      expect(find.text('Microphone (Calls & Voice)'), findsOneWidget);

      await tester.tap(find.byKey(const Key('close_permissions_button')));
      await tester.pumpAndSettle();

      expect(find.text('Permissions Required'), findsNothing);
      expect(find.text('App Permissions'), findsOneWidget);
    });

    testWidgets('Driver SettingsScreen removes Floating Quick-Return Bubble toggle and keeps App Permissions',
        (WidgetTester tester) async {
      final driverUser = AppUser(
        uid: 'settings-driver-1',
        fullName: 'Settings Driver',
        email: 'driver-settings@example.com',
        phoneNumber: '08000000004',
        role: UserRole.driver,
        createdAt: DateTime.now(),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            user: driverUser,
            auth: StubAuthRepository(),
            isDriver: true,
          ),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('Navigation & Quick-Return'), findsNothing);
      expect(find.text('Floating Quick-Return Bubble'), findsNothing);
      expect(
        find.byKey(const Key('settings_quick_return_bubble_switch')),
        findsNothing,
      );
      expect(find.text('Auto Online Schedule'), findsWidgets);

      final appPermissionsTile =
          find.byKey(const Key('settings_app_permissions_tile'));
      await tester.scrollUntilVisible(
        appPermissionsTile,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('App Permissions'), findsOneWidget);
    });
  });
}
