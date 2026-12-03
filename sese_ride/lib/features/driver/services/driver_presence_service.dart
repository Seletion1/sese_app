import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../settings/role_controller.dart';
import 'driver_wake_service.dart';

/// Cross-Platform Driver Background Presence and Quick-Return Abstraction Service.
///
/// Bound directly to the driver's Online / Offline and Active Trip lifecycle:
/// - **Android (`Platform.isAndroid`)**: When the driver is Online (or on an active
///   trip) and the app goes to the background or external navigation, the native
///   `FloatingBubbleService` (`SYSTEM_ALERT_WINDOW`) is shown automatically whenever
///   overlay permission is granted. When the driver goes Offline or logs out, the
///   bubble and ongoing online alert are dismissed immediately.
/// - **iOS (`Platform.isIOS`)**: Window/overlay alert APIs are NEVER invoked;
///   background presence uses high-priority push notifications and Live Activity hooks.
class DriverPresenceService {
  DriverPresenceService._();

  static final DriverPresenceService instance = DriverPresenceService._();

  /// Whether the driver is actively online.
  bool isOnline = false;

  /// Whether an active trip is currently in progress.
  bool hasActiveTrip = false;

  /// Test hook to bypass platform channels.
  @visibleForTesting
  bool forceUnsupported = false;

  /// True on Android when the native `FloatingBubbleService` (`SYSTEM_ALERT_WINDOW`)
  /// is supported. Never invoked on iOS or Web.
  bool get isAndroidOverlaySupported =>
      !forceUnsupported && !kIsWeb && Platform.isAndroid;

  bool get isIos => !forceUnsupported && !kIsWeb && Platform.isIOS;

  /// Returns whether the quick-return bubble feature is enabled globally by SeseHub.
  bool isHubBubbleEnabled() {
    return RemoteKeysService().cachedConfig.enableQuickReturnBubble;
  }

  /// Safely checks `Settings.canDrawOverlays` on Android.
  Future<bool> hasOverlayPermission() async {
    if (!isAndroidOverlaySupported) return false;
    return DriverWakeService.instance.canDrawOverlays();
  }

  /// Shows the prominent disclosure dialog first, then opens Android's
  /// `ACTION_MANAGE_OVERLAY_PERMISSION` settings if accepted.
  Future<bool> requestOverlayPermissionWithDisclosure(
      BuildContext context) async {
    if (!isAndroidOverlaySupported) return false;
    final alreadyGranted = await hasOverlayPermission();
    if (alreadyGranted) return true;
    if (!context.mounted) return false;

    final agreed = await DriverOverlayDisclosureDialog.show(context);
    if (!agreed) return false;

    await DriverWakeService.instance.openOverlaySettings();
    return hasOverlayPermission();
  }

  /// Handles app transition to background (`paused`, `hidden`, or `detached`).
  Future<void> onAppBackgrounded() async {
    if (!isOnline && !hasActiveTrip) {
      await hideBubble();
      return;
    }
    if (isAndroidOverlaySupported &&
        isHubBubbleEnabled() &&
        await hasOverlayPermission()) {
      await showBubble();
    }
  }

  /// Handles app return to foreground (`resumed`).
  Future<void> onAppForegrounded() async {
    await hideBubble();
  }

  /// Shows the native floating SeSe bubble if online/active-trip, permitted,
  /// and enabled by Hub.
  Future<void> showBubble() async {
    if (!isAndroidOverlaySupported) return;
    if ((!isOnline && !hasActiveTrip) || !isHubBubbleEnabled()) {
      await hideBubble();
      return;
    }
    await DriverWakeService.instance.showFloatingBubble();
  }

  /// Hides the native floating SeSe bubble immediately.
  Future<void> hideBubble() async {
    if (!isAndroidOverlaySupported) return;
    await DriverWakeService.instance.hideFloatingBubble();
  }

  /// Called when the driver goes online (manual, Auto Online Schedule, or session restore).
  Future<void> onDriverOnline({required String driverId}) async {
    isOnline = true;
    if (driverId.isNotEmpty) {
      unawaited(RoleController.instance.activateMode(driverId, UserRole.driver));
    }
    // Show the continuous foreground service status notification
    await PushNotificationService.showOngoingOnlineAlert();
  }

  /// Called when the driver goes offline (manual, Auto Online Schedule, or remote revocation).
  Future<void> onDriverOffline() async {
    isOnline = false;
    hasActiveTrip = false;
    // Dismiss overlay and cancel online notification immediately
    await hideBubble();
    await PushNotificationService.cancelOnlineAlert();
  }

  /// Called when the driver signs out or switches away from Driver mode.
  Future<void> onDriverSignOut() async {
    await onDriverOffline();
  }

  /// Updates active trip status for background awareness.
  void setActiveTrip(bool active) {
    hasActiveTrip = active;
  }
}
