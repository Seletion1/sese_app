import 'dart:async';

import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../driver/presentation/driver_fleet_screen.dart';
import '../driver/presentation/driver_onboarding_screen.dart';
import '../driver/services/driver_fleet_service.dart';
import '../driver/services/driver_wake_service.dart';
import '../home/customer_home_shell.dart';
import '../home/driver_home_shell.dart';
import '../permissions/permission_onboarding_gate.dart';
import '../permissions/permission_onboarding_service.dart';
import '../trips/presentation/live_trip_screen.dart';
import 'role_controller.dart';

/// Dual-role mode switching, launched from Settings ("App Mode").
///
/// Both flows lived on the Home/Menu surfaces before; they are centralized
/// here so customer and driver settings share one implementation. Navigation
/// uses a [NavigatorState] captured up-front so async gaps (eligibility
/// checks, countdown expiry) can never touch a dead context.
abstract final class ModeSwitcher {
  /// Driver → Customer (Module 2 double-confirmation + active-trip guard).
  ///
  /// With an active trip, the 10-minute protection countdown auto-switches
  /// back to Driver Mode on expiry; otherwise any pending countdown is
  /// cancelled.
  static Future<void> switchToCustomer(
    BuildContext context, {
    required AppUser user,
    required AuthRepository auth,
  }) async {
    final rootNavigator = Navigator.of(context, rootNavigator: true);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Confirm Switch'),
        content: const Text(
          'Are you sure you want to switch to Customer Mode?\n\n'
          'You will stop receiving dispatch offers while in Customer Mode.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    final hasActiveTrip =
        await RoleController.instance.checkDriverHasActiveTrip(user.uid);

    await RoleController.instance.activateMode(user.uid, UserRole.customer);
    LiveTripScreen.activeTripIdNotifier.value = null;

    if (hasActiveTrip) {
      RoleController.instance.startActiveTripCountdown(
        userId: user.uid,
        onExpired: () {
          debugPrint(
              'Active trip protection timer expired: auto-switching to Driver Mode');
          rootNavigator.pushAndRemoveUntil(
            MaterialPageRoute(
              builder: (_) => PermissionOnboardingGate.wrap(
                user: user,
                role: UserRole.driver,
                auth: auth,
                child: DriverHomeShell(user: user, auth: auth),
              ),
            ),
            (route) => false,
          );
        },
      );
    } else {
      RoleController.instance.cancelActiveTripCountdown(userId: user.uid);
      // Cleanly clear native/cached driver-online state and driver dispatch topic
      // when switching to Customer Mode without an active trip so background
      // driver wake pushes do not conflict with Customer Mode.
      DriverSessionCache.instance.saveSessionState(
        isOnline: false,
        driverUid: user.uid,
        sessionId: '',
        activeTripId: '',
      );
      unawaited(
        DriverWakeService.instance.syncForegroundServiceState(
          isOnline: false,
          hasActiveTrip: false,
          driverUid: user.uid,
        ),
      );
      unawaited(
        PushNotificationService.unsubscribe('driver_${user.uid}'),
      );
    }

    rootNavigator.pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => PermissionOnboardingGate.wrap(
          user: user,
          role: UserRole.customer,
          auth: auth,
          child: CustomerHomeShell(user: user, auth: auth),
        ),
      ),
      (route) => false,
    );
  }

  /// Customer → Driver, gated by driver-eligibility evaluation:
  /// - A (onboarded): straight into Driver Home.
  /// - B (no vehicle): nudge to Fleet, then stop.
  /// - C (new): "Complete Driver Profile" prompt → Step 2 onboarding.
  static Future<void> switchToDriver(
    BuildContext context, {
    required AppUser user,
    required AuthRepository auth,
  }) async {
    final rootNavigator = Navigator.of(context, rootNavigator: true);
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Confirm Switch'),
        content: const Text(
          'Are you sure you want to switch to Driver Mode?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    // Eligibility check with optimistic zero-blocking transition.
    final scenario =
        await RoleController.instance.evaluateDriverEligibility(user.uid);
    if (!rootNavigator.mounted) return;

    switch (scenario) {
      case DriverOnboardingScenario.scenarioA:
        await RoleController.instance.activateMode(user.uid, UserRole.driver);
        // Reset cached flag so PermissionOnboardingGate dynamically validates
        // that all driver-specific permissions (Background Location, Storage)
        // are granted at the OS level. If missing, the permission board displays.
        // Reset Customer-mode active trip tracker before entering Driver Mode.
        LiveTripScreen.activeTripIdNotifier.value = null;
        await PermissionOnboardingService.resetCompletionFlag(
          userId: user.uid,
          role: UserRole.driver,
        );
        rootNavigator.pushAndRemoveUntil(
          MaterialPageRoute(
            builder: (_) => PermissionOnboardingGate.wrap(
              user: user,
              role: UserRole.driver,
              auth: auth,
              child: DriverHomeShell(user: user, auth: auth),
            ),
          ),
          (route) => false,
        );
        break;

      case DriverOnboardingScenario.scenarioB:
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              'Please add and verify a vehicle before going online as a driver.',
            ),
            backgroundColor: AppColors.seseGold,
          ),
        );
        rootNavigator.push(
          MaterialPageRoute(
            builder: (_) => DriverFleetScreen(
              fleetService: DriverFleetService(),
              driverId: user.uid,
            ),
          ),
        );
        break;

      case DriverOnboardingScenario.scenarioC:
        await showDialog<void>(
          // ignore: use_build_context_synchronously
          context: rootNavigator.context,
          builder: (ctx) => AlertDialog(
            title: const Text('Complete Driver Profile'),
            content: const Text(
              'Complete Driver Profile to start earning. Submit your personal information and identity verification.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Later'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                ),
                onPressed: () {
                  Navigator.of(ctx).pop();
                  rootNavigator.push(
                    MaterialPageRoute(
                      builder: (_) => DriverOnboardingScreen(
                        user: user,
                        auth: auth,
                      ),
                    ),
                  );
                },
                child: const Text('Get Started'),
              ),
            ],
          ),
        );
        break;
    }
  }
}
