import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sese_core/sese_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../widgets/map_provider.dart';
import '../customer/services/location_service.dart';
import '../driver/services/driver_wake_service.dart';
import 'permission_item_model.dart';

/// Result summary after executing permission bundle requests.
class PermissionBundleResult {
  final bool isAllMandatoryGranted;
  final Map<String, PermissionStatus> statuses;
  final List<PermissionItem> permanentlyDeniedItems;

  const PermissionBundleResult({
    required this.isAllMandatoryGranted,
    required this.statuses,
    required this.permanentlyDeniedItems,
  });
}

/// Centralized service handling permission status checks, request flows,
/// OS settings navigation, and local persistent bypass flags.
class PermissionOnboardingService {
  static const String _flagPrefix = 'permission_onboarding_completed_';
  static const String _contactsConsentKey = 'has_accepted_contacts_disclosure';
  static const String _bgLocationPromptedKey = 'bg_location_prompted_once';

  /// Live OS location permission notifier observed by Home/Driver map screens
  /// so `myLocationEnabled` and GPS camera centering fire the instant Precise
  /// Location transitions from denied -> granted without restarting the app.
  static final ValueNotifier<bool> locationGrantedNotifier =
      ValueNotifier<bool>(false);

  static final Set<String> _sessionSkippedKeys = <String>{};

  @visibleForTesting
  static Future<PermissionStatus> Function(PermissionItem item)?
      debugCheckStatusOverride;

  @visibleForTesting
  static Future<PermissionStatus> Function(PermissionItem item)?
      debugRequestOverride;

  @visibleForTesting
  static Future<bool> Function()? debugOpenSettingsOverride;

  @visibleForTesting
  static Future<bool> Function(PermissionItem item)?
      debugOpenSystemSettingsOverride;

  static String _flagKey(String userId, UserRole role) {
    final effectiveUserId = userId.isEmpty ? 'guest' : userId;
    return '$_flagPrefix${role.name}_$effectiveUserId';
  }

  /// Records that the user explicitly chose "Skip for now" / "Continue Anyway"
  /// in the current in-memory session.
  static void markSessionSkipped(String userId, UserRole role) {
    final key = _flagKey(userId, role);
    _sessionSkippedKeys.add(key);
  }

  /// Returns true once the in-app Background Location prompt has been shown
  /// at least once, so subsequent taps route straight to System Settings
  /// instead of looping the disclosure/request dialog.
  static Future<bool> hasPromptedBackgroundLocationOnce() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_bgLocationPromptedKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> markBackgroundLocationPrompted() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_bgLocationPromptedKey, true);
    } catch (_) {}
  }

  @visibleForTesting
  static void resetForTesting() {
    _sessionSkippedKeys.clear();
    locationGrantedNotifier.value = false;
    debugCheckStatusOverride = null;
    debugRequestOverride = null;
    debugOpenSettingsOverride = null;
    debugOpenSystemSettingsOverride = null;
  }

  /// Queries real OS location permission and updates [locationGrantedNotifier].
  static Future<bool> refreshLocationStatus() async {
    try {
      if (SeseUniversalMap.debugTileProviderOverride != null) {
        return locationGrantedNotifier.value;
      }
      final status = await Permission.locationWhenInUse.status;
      final granted = isGrantedStatus(status);
      if (locationGrantedNotifier.value != granted) {
        locationGrantedNotifier.value = granted;
      }
      if (granted) {
        // Ensure renderer warmup and fast position + reverse geocode run
        // immediately on permission grant so maps render live without restart.
        unawaited(GoogleMapsRendererWarmup.ensureInitialized());
        final lastPos = LocationService.lastKnownPosition;
        if (lastPos == null ||
            LocationService.peekCachedAddress(lastPos.latitude, lastPos.longitude) ==
                null) {
          unawaited(LocationService.primeFastLocation(reverseGeocodeInitial: true));
        }
      }
      return granted;
    } catch (_) {
      return locationGrantedNotifier.value;
    }
  }

  /// Checks if Precise Location & baseline mandatory permissions are currently
  /// granted at the OS level for [role].
  static Future<bool> isCompleted({
    required String userId,
    required UserRole role,
  }) async {
    try {
      final key = _flagKey(userId, role);
      if (_sessionSkippedKeys.contains(key)) {
        return true;
      }

      // In the Flutter test environment the platform permission channel is
      // unavailable unless overridden. Fall back to SharedPreferences.
      if (SeseUniversalMap.debugTileProviderOverride != null &&
          debugCheckStatusOverride == null) {
        final prefs = await SharedPreferences.getInstance();
        return prefs.getBool(key) ?? false;
      }

      final locationGranted = await refreshLocationStatus();

      if (!locationGranted) {
        return false;
      }

      final items = PermissionItem.bundleForRole(role);
      final statuses = await checkStatuses(items);

      final allMandatoryGranted = items
          .where((item) => item.isMandatory)
          .every((item) => isGrantedStatus(statuses[item.id]));

      if (!allMandatoryGranted) {
        return false;
      }

      final allItemsGranted =
          items.every((item) => isGrantedStatus(statuses[item.id]));
      if (allItemsGranted) {
        await setCompleted(userId: userId, role: role);
        return true;
      }

      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(key) ?? false;
    } catch (e) {
      debugPrint('PermissionOnboardingService.isCompleted check error: $e');
      return false;
    }
  }

  /// Saves persistent flag indicating onboarding was completed for [role].
  static Future<void> setCompleted({
    required String userId,
    required UserRole role,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_flagKey(userId, role), true);
    } catch (e) {
      debugPrint('PermissionOnboardingService.setCompleted error: $e');
    }
  }

  /// Clears persistent completion flag (useful for testing or full sign-out reset).
  static Future<void> resetCompletionFlag({
    required String userId,
    required UserRole role,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_flagKey(userId, role));
    } catch (e) {
      debugPrint('PermissionOnboardingService.resetCompletionFlag error: $e');
    }
  }

  /// Returns current OS [PermissionStatus] for each item in [items].
  static Future<Map<String, PermissionStatus>> checkStatuses(
    List<PermissionItem> items,
  ) async {
    final Map<String, PermissionStatus> result = {};
    for (final item in items) {
      try {
        result[item.id] = await checkSinglePermission(item);
      } catch (e) {
        debugPrint(
            'PermissionOnboardingService.checkStatuses failed for ${item.id}: $e');
        result[item.id] = PermissionStatus.denied;
      }
    }
    return result;
  }

  /// Checks the live status of a single [PermissionItem].
  static Future<PermissionStatus> checkSinglePermission(
    PermissionItem item,
  ) async {
    if (debugCheckStatusOverride != null) {
      return debugCheckStatusOverride!(item);
    }
    if (SeseUniversalMap.debugTileProviderOverride != null) {
      return PermissionStatus.denied;
    }
    try {
      if (item.id == 'foreground_location_service') {
        if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        final locStatus = await Permission.locationWhenInUse.status;
        final notifStatus = await Permission.notification.status;
        return _combineStatuses(locStatus, notifStatus);
      }

      if (item.id == 'background_popups') {
        if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        return (await DriverWakeService.instance.canDisplayBackgroundPopups())
            ? PermissionStatus.granted
            : PermissionStatus.denied;
      }

      if (item.permission == Permission.systemAlertWindow) {
        if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        return (await DriverWakeService.instance.canDrawOverlays())
            ? PermissionStatus.granted
            : PermissionStatus.denied;
      }

      if (item.id == 'photos_storage') {
        if (defaultTargetPlatform == TargetPlatform.android || kIsWeb) {
          // Android uses the system Photo Picker (no storage/media permission);
          // Camera permission gates live verification and inspection photos.
          return await Permission.camera.status;
        }
        final cameraStatus = await Permission.camera.status;
        final photosStatus = await Permission.photos.status;
        return _combineStatuses(cameraStatus, photosStatus);
      }

      if (item.permission == Permission.locationAlways) {
        final fgStatus = await Permission.locationWhenInUse.status;
        if (!isGrantedStatus(fgStatus)) {
          return fgStatus.isPermanentlyDenied
              ? PermissionStatus.permanentlyDenied
              : PermissionStatus.denied;
        }
        return await Permission.locationAlways.status;
      }

      if (item.permission == Permission.photos) {
        if (defaultTargetPlatform == TargetPlatform.android || kIsWeb) {
          return await Permission.camera.status;
        }
        return await Permission.photos.status;
      }

      if (item.id == 'physical_activity') {
        if (kIsWeb || defaultTargetPlatform == TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        return await Permission.sensors.status;
      }

      return await item.permission.status;
    } catch (_) {
      return PermissionStatus.denied;
    }
  }

  /// Triggers the appropriate action when a user taps an individual permission
  /// card on the **Permissions Required** board:
  /// - System-settings permissions (`Display Over Other Apps`, `Background Pop-ups`)
  ///   open their dedicated OS settings screen directly.
  /// - Permanently denied or restricted permissions open App Settings cleanly.
  /// - Otherwise triggers the OS runtime permission request (with prominent
  ///   disclosure first where required by Google Play policy), falling back to
  ///   App Settings if the prompt resolves to permanently denied.
  static Future<PermissionStatus> requestOrOpenSettings(
    PermissionItem item, {
    Future<bool> Function(PermissionItem item)? confirmDisclosure,
  }) async {
    final current = await checkSinglePermission(item);
    if (isGrantedStatus(current)) {
      return current;
    }

    if (item.kind == PermissionKind.systemSettings) {
      return requestSinglePermission(
        item,
        confirmDisclosure: confirmDisclosure,
      );
    }

    if (current.isPermanentlyDenied || current.isRestricted) {
      await openSettings();
      return checkSinglePermission(item);
    }

    var updated = await requestSinglePermission(
      item,
      confirmDisclosure: confirmDisclosure,
    );
    if (updated.isPermanentlyDenied || updated.isRestricted) {
      await openSettings();
      updated = await checkSinglePermission(item);
    }
    return updated;
  }

  /// Requests a single permission with OS-specific fallbacks and ordering.
  static Future<PermissionStatus> requestSinglePermission(
    PermissionItem item, {
    Future<bool> Function(PermissionItem item)? confirmDisclosure,
  }) async {
    if (debugRequestOverride != null) {
      return debugRequestOverride!(item);
    }
    if (SeseUniversalMap.debugTileProviderOverride != null) {
      return PermissionStatus.granted;
    }
    try {
      if (item.id == 'foreground_location_service') {
        if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        var locStatus = await Permission.locationWhenInUse.status;
        if (!isGrantedStatus(locStatus) && !locStatus.isPermanentlyDenied) {
          locStatus = await Permission.locationWhenInUse.request();
          unawaited(refreshLocationStatus());
        }
        var notifStatus = await Permission.notification.status;
        if (!isGrantedStatus(notifStatus) && !notifStatus.isPermanentlyDenied) {
          await PushNotificationService.requestNotificationPermission();
          notifStatus = await Permission.notification.status;
          if (!isGrantedStatus(notifStatus) &&
              !notifStatus.isPermanentlyDenied) {
            notifStatus = await Permission.notification.request();
          }
        }
        return _combineStatuses(locStatus, notifStatus);
      }

      if (item.id == 'background_popups') {
        if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        if (await DriverWakeService.instance.canDisplayBackgroundPopups()) {
          return PermissionStatus.granted;
        }
        if (debugOpenSystemSettingsOverride != null) {
          await debugOpenSystemSettingsOverride!(item);
        } else {
          await DriverWakeService.instance.openBackgroundPopupSettings();
        }
        return (await DriverWakeService.instance.canDisplayBackgroundPopups())
            ? PermissionStatus.granted
            : PermissionStatus.denied;
      }

      if (item.permission == Permission.systemAlertWindow) {
        if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        if (await DriverWakeService.instance.canDrawOverlays()) {
          return PermissionStatus.granted;
        }
        if (debugOpenSystemSettingsOverride != null) {
          await debugOpenSystemSettingsOverride!(item);
        } else {
          await DriverWakeService.instance.openOverlaySettings();
        }
        return (await DriverWakeService.instance.canDrawOverlays())
            ? PermissionStatus.granted
            : PermissionStatus.denied;
      }

      if (item.permission == Permission.locationAlways) {
        var fgStatus = await Permission.locationWhenInUse.status;
        if (!isGrantedStatus(fgStatus)) {
          if (fgStatus.isPermanentlyDenied) {
            return fgStatus;
          }
          fgStatus = await Permission.locationWhenInUse.request();
          unawaited(refreshLocationStatus());
          if (!isGrantedStatus(fgStatus)) {
            return fgStatus;
          }
        }

        final currentBg = await Permission.locationAlways.status;
        if (isGrantedStatus(currentBg) || currentBg.isPermanentlyDenied) {
          return currentBg;
        }

        final alreadyPrompted = await hasPromptedBackgroundLocationOnce();
        if (alreadyPrompted) {
          return PermissionStatus.permanentlyDenied;
        }

        if (confirmDisclosure != null) {
          final prefs = await SharedPreferences.getInstance();
          final consented =
              prefs.getBool(ProminentLocationDisclosureDialog.consentKey) ??
                  false;
          if (!consented) {
            final agreed = await confirmDisclosure(item);
            if (!agreed) {
              return PermissionStatus.denied;
            }
          }
        }

        await markBackgroundLocationPrompted();
        return await Permission.locationAlways.request();
      }

      if (item.permission == Permission.notification) {
        final current = await Permission.notification.status;
        if (isGrantedStatus(current) || current.isPermanentlyDenied) {
          return current;
        }
        await PushNotificationService.requestNotificationPermission();
        var updated = await Permission.notification.status;
        if (!isGrantedStatus(updated) && !updated.isPermanentlyDenied) {
          updated = await Permission.notification.request();
        }
        return updated;
      }

      if (item.id == 'photos_storage') {
        if (defaultTargetPlatform == TargetPlatform.android || kIsWeb) {
          return await Permission.camera.request();
        }
        var camStatus = await Permission.camera.status;
        if (!isGrantedStatus(camStatus) && !camStatus.isPermanentlyDenied) {
          camStatus = await Permission.camera.request();
        }
        var photosStatus = await Permission.photos.status;
        if (!isGrantedStatus(photosStatus) &&
            !photosStatus.isPermanentlyDenied) {
          photosStatus = await Permission.photos.request();
        }
        return _combineStatuses(camStatus, photosStatus);
      }

      if (item.permission == Permission.contacts) {
        final current = await Permission.contacts.status;
        if (isGrantedStatus(current) || current.isPermanentlyDenied) {
          return current;
        }
        if (confirmDisclosure != null) {
          final prefs = await SharedPreferences.getInstance();
          final hasAccepted = prefs.getBool(_contactsConsentKey) ?? false;
          if (!hasAccepted) {
            final agreed = await confirmDisclosure(item);
            if (!agreed) {
              return PermissionStatus.denied;
            }
            await prefs.setBool(_contactsConsentKey, true);
          }
        }
        return await Permission.contacts.request();
      }

      if (item.permission == Permission.photos) {
        if (defaultTargetPlatform == TargetPlatform.android || kIsWeb) {
          return await Permission.camera.request();
        }
        return await Permission.photos.request();
      }

      if (item.id == 'physical_activity') {
        if (kIsWeb || defaultTargetPlatform == TargetPlatform.android) {
          return PermissionStatus.granted;
        }
        return await Permission.sensors.request();
      }

      final status = await item.permission.request();
      if (item.permission == Permission.location ||
          item.permission == Permission.locationWhenInUse) {
        unawaited(refreshLocationStatus());
      }
      return status;
    } catch (e) {
      debugPrint(
          'PermissionOnboardingService.requestSinglePermission error for ${item.id}: $e');
      return PermissionStatus.denied;
    }
  }

  /// Sequentially requests all missing permissions in [items] and returns summary.
  ///
  /// Requests in-app runtime prompts first so multiple OS dialogs stack cleanly,
  /// then launches at most one external OS settings flow (prioritizing mandatory
  /// overlay settings before optional settings) so competing settings intents
  /// do not overwrite one another while the app is backgrounded.
  static Future<PermissionBundleResult> requestAllPermissions(
    List<PermissionItem> items, {
    Future<bool> Function(PermissionItem item)? confirmDisclosure,
  }) async {
    final Map<String, PermissionStatus> statuses = {};
    final List<PermissionItem> permanentlyDenied = [];
    final List<PermissionItem> deferredSettingsItems = [];

    final runtimeItems = items.where((i) => i.kind == PermissionKind.runtime);
    final settingsItems = items.where((i) => i.kind != PermissionKind.runtime);

    for (final item in runtimeItems) {
      final current = await checkSinglePermission(item);
      if (isGrantedStatus(current)) {
        statuses[item.id] = current;
      } else if (current.isPermanentlyDenied || current.isRestricted) {
        statuses[item.id] = current;
        permanentlyDenied.add(item);
      } else {
        final requested = await requestSinglePermission(
          item,
          confirmDisclosure: confirmDisclosure,
        );
        statuses[item.id] = requested;
        if (requested == PermissionStatus.permanentlyDenied) {
          permanentlyDenied.add(item);
        }
      }
    }

    for (final item in settingsItems) {
      final current = await checkSinglePermission(item);
      if (isGrantedStatus(current)) {
        statuses[item.id] = current;
      } else {
        statuses[item.id] = current;
        deferredSettingsItems.add(item);
      }
    }

    final isTestDoubleActive =
        SeseUniversalMap.debugTileProviderOverride != null ||
            debugRequestOverride != null;

    if (isTestDoubleActive) {
      for (final item in deferredSettingsItems) {
        final requested = await requestSinglePermission(
          item,
          confirmDisclosure: confirmDisclosure,
        );
        statuses[item.id] = requested;
        if (requested == PermissionStatus.permanentlyDenied) {
          permanentlyDenied.add(item);
        }
      }
    } else if (deferredSettingsItems.isNotEmpty) {
      // Prioritize mandatory OS settings item first; leave secondary settings
      // cards for the user to tap individually after returning via onResume.
      deferredSettingsItems.sort((a, b) {
        if (a.isMandatory != b.isMandatory) {
          return a.isMandatory ? -1 : 1;
        }
        return 0;
      });
      final primary = deferredSettingsItems.first;
      final requested = await requestSinglePermission(
        primary,
        confirmDisclosure: confirmDisclosure,
      );
      statuses[primary.id] = requested;
      if (requested == PermissionStatus.permanentlyDenied) {
        permanentlyDenied.add(primary);
      }
    }

    final isAllMandatoryGranted = items
        .where((item) => item.isMandatory)
        .every((item) => isGrantedStatus(statuses[item.id]));

    return PermissionBundleResult(
      isAllMandatoryGranted: isAllMandatoryGranted,
      statuses: statuses,
      permanentlyDeniedItems: permanentlyDenied,
    );
  }

  /// Opens native OS app settings page.
  static Future<bool> openSettings() async {
    if (debugOpenSettingsOverride != null) {
      return debugOpenSettingsOverride!();
    }
    try {
      return await openAppSettings();
    } catch (e) {
      debugPrint('PermissionOnboardingService.openSettings error: $e');
      return false;
    }
  }

  static PermissionStatus _combineStatuses(
    PermissionStatus first,
    PermissionStatus second,
  ) {
    if (isGrantedStatus(first) && isGrantedStatus(second)) {
      return PermissionStatus.granted;
    }
    if (first.isPermanentlyDenied || second.isPermanentlyDenied) {
      return PermissionStatus.permanentlyDenied;
    }
    if (first.isRestricted || second.isRestricted) {
      return PermissionStatus.restricted;
    }
    return PermissionStatus.denied;
  }

  static bool isGrantedStatus(PermissionStatus? status) {
    return status == PermissionStatus.granted ||
        status == PermissionStatus.limited;
  }
}
