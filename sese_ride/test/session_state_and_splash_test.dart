import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';
import 'package:sese_ride/core/services/user_session_state_service.dart';
import 'package:sese_ride/features/settings/role_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('User-scoped session state persistence & sign-out/account-switch cleanup', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await LocalCacheService.instance.init();
      await UserSessionStateService.instance.clearAllOnSignOut(userId: 'user_a');
      await UserSessionStateService.instance.clearAllOnSignOut(userId: 'user_b');
    });

    test('persists active tab and route per userId and restores cleanly', () async {
      await UserSessionStateService.instance.bindActiveUser('user_a');
      await UserSessionStateService.instance.saveTab('user_a', UserRole.driver, 2);
      await UserSessionStateService.instance.saveRoute(
        'user_a',
        'live_trip',
        tripId: 'trip_789',
      );
      await RoleController.instance.activateMode('user_a', UserRole.driver);

      expect(
        UserSessionStateService.instance.getSavedTabSync(
          'user_a',
          UserRole.driver,
          maxIndex: 3,
        ),
        2,
      );
      final route = UserSessionStateService.instance.getPendingRestoreRouteSync('user_a');
      expect(route, isNotNull);
      expect(route!.route, 'live_trip');
      expect(route.tripId, 'trip_789');
      expect(
        RoleController.instance.getCachedRoleSync('user_a', UserRole.customer),
        UserRole.driver,
      );
    });

    test('account switch wipes previous user tab, route, draft, and role state', () async {
      await UserSessionStateService.instance.bindActiveUser('user_a');
      await UserSessionStateService.instance.saveTab('user_a', UserRole.customer, 2);
      await UserSessionStateService.instance.saveRoute('user_a', 'dispatch');
      await RoleController.instance.activateMode('user_a', UserRole.driver);
      await FormDraftManager.instance.setPendingRestoreRoute(
        'user_a',
        'customer_verification',
      );

      // Switch to user_b
      await UserSessionStateService.instance.bindActiveUser('user_b');

      expect(
        UserSessionStateService.instance.getSavedTabSync('user_a', UserRole.customer),
        1,
      );
      expect(
        UserSessionStateService.instance.getPendingRestoreRouteSync('user_a'),
        isNull,
      );
      expect(
        await FormDraftManager.instance.getPendingRestoreRoute('user_a'),
        isNull,
      );
      expect(
        RoleController.instance.getCachedRoleSync('user_b', UserRole.customer),
        UserRole.customer,
      );
      expect(RoleController.instance.currentRole, UserRole.customer);
    });

    test('clearAllOnSignOut clears driver session, drafts, tabs, routes, and role cache', () async {
      await UserSessionStateService.instance.bindActiveUser('user_a');
      await UserSessionStateService.instance.saveTab('user_a', UserRole.driver, 3);
      await UserSessionStateService.instance.saveRoute(
        'user_a',
        'live_trip',
        tripId: 'trip_456',
      );
      await DriverSessionCache.instance.init();
      DriverSessionCache.instance.saveSessionState(
        isOnline: true,
        driverUid: 'user_a',
        sessionId: 'sess_1',
        activeTripId: 'trip_456',
      );

      await UserSessionStateService.instance.clearAllOnSignOut(userId: 'user_a');

      expect(DriverSessionCache.instance.isOnline, isFalse);
      expect(DriverSessionCache.instance.driverUid, isEmpty);
      expect(
        UserSessionStateService.instance.getSavedTabSync('user_a', UserRole.driver),
        1,
      );
      expect(
        UserSessionStateService.instance.getPendingRestoreRouteSync('user_a'),
        isNull,
      );
      expect(RoleController.instance.currentRole, UserRole.customer);
    });
  });

  group('SeSeSplashScreen non-blocking first frame & readyFuture handoff', () {
    testWidgets('renders logo and subtitle immediately at full visibility then transitions when readyFuture completes',
        (tester) async {
      final completer = Completer<void>();

      await tester.pumpWidget(
        MaterialApp(
          home: SeSeSplashScreen(
            minDuration: const Duration(milliseconds: 50),
            readyFuture: completer.future,
            subtitle: 'Ride & Delivery in Motion',
            nextScreen: const Scaffold(body: Text('Restored Home')),
          ),
        ),
      );
      await tester.pump();

      // Immediate visibility on first frame (no 0-opacity blank white/dark wait).
      expect(find.byType(SeSeLogo), findsOneWidget);
      expect(find.text('Ride & Delivery in Motion'), findsOneWidget);
      expect(find.text('Restored Home'), findsNothing);

      await tester.pump(const Duration(milliseconds: 100));
      // Still waiting for bootstrap readyFuture.
      expect(find.text('Restored Home'), findsNothing);

      completer.complete();
      await tester.pumpAndSettle();

      expect(find.text('Restored Home'), findsOneWidget);
    });

    testWidgets('transitions to nextScreen after maxWait even if readyFuture never completes',
        (tester) async {
      final stalled = Completer<void>();

      await tester.pumpWidget(
        MaterialApp(
          home: SeSeSplashScreen(
            minDuration: const Duration(milliseconds: 50),
            maxWait: const Duration(milliseconds: 300),
            readyFuture: stalled.future,
            subtitle: 'Ride & Delivery in Motion',
            nextScreen: const Scaffold(body: Text('Fallback Home')),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Ride & Delivery in Motion'), findsOneWidget);
      expect(find.text('Fallback Home'), findsNothing);

      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();

      expect(find.text('Fallback Home'), findsOneWidget);
    });
  });
}
