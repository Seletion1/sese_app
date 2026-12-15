import 'package:flutter/foundation.dart';
import 'package:sese_core/sese_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../features/customer/services/location_service.dart';
import '../../features/driver/services/driver_presence_service.dart';
import '../../features/driver/services/driver_wake_service.dart';
import '../../features/settings/role_controller.dart';

/// User-scoped UI navigation & session state persistence for `sese_ride`.
///
/// Tracks the signed-in user's last active role/tab/sub-screen so app pauses,
/// background kills, and relaunches resume cleanly where the user left off,
/// while guaranteeing immediate full invalidation on sign-out or account switch
/// so another user never sees a previous user's state.
class UserSessionStateService {
  UserSessionStateService._();

  static final UserSessionStateService instance = UserSessionStateService._();

  static const String _activeUidKey = 'sese_uss_active_uid';
  static const String _prefix = 'sese_uss_';
  static const Duration _maxAge = Duration(hours: 12);

  /// Synchronous sign-out flag observed by [_AuthGate] to unmount all live
  /// authenticated Firestore StreamBuilders *before* `auth.signOut()` revokes
  /// credentials on the backend.
  final ValueNotifier<bool> isSigningOutNotifier = ValueNotifier<bool>(false);

  String? _inMemoryActiveUid;
  int _sessionEpoch = 0;

  void beginSignOutTransition() {
    isSigningOutNotifier.value = true;
    PushNotificationService.clearBoundUser();
  }

  void finishSignOutTransition() {
    if (isSigningOutNotifier.value) {
      isSigningOutNotifier.value = false;
    }
  }

  /// Unmounts all authenticated listeners/caches *before* revoking Firebase Auth
  /// so active Firestore streams never fail with `PERMISSION_DENIED` on logout.
  Future<void> performInteractiveSignOut({
    required String? userId,
    required Future<void> Function() authSignOut,
    VoidCallback? unmountAuthenticatedUi,
  }) async {
    beginSignOutTransition();
    try {
      await clearAllOnSignOut(userId: userId);
      unmountAuthenticatedUi?.call();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await authSignOut();
    } finally {
      finishSignOutTransition();
    }
  }

  String _tabKey(String uid, UserRole role) => '$_prefix${uid}_tab_${role.name}';
  String _routeKey(String uid) => '$_prefix${uid}_route';
  String _tripIdKey(String uid) => '$_prefix${uid}_trip_id';
  String _savedAtKey(String uid) => '$_prefix${uid}_saved_at_ms';

  /// Binds [userId] as the current active session owner.
  ///
  /// If a different user previously owned local session state on this device,
  /// wipes that previous user's cached routes, drafts, role, and driver cache
  /// immediately before proceeding.
  Future<void> bindActiveUser(String userId) async {
    if (userId.isEmpty) return;
    finishSignOutTransition();
    final epoch = ++_sessionEpoch;
    final previousUid = _inMemoryActiveUid ??
        LocalCacheService.instance.getString(_activeUidKey) ??
        await _readPrefString(_activeUidKey);

    if (previousUid != null &&
        previousUid.isNotEmpty &&
        previousUid != userId) {
      debugPrint(
        'UserSessionStateService: account switched ($previousUid -> $userId); clearing prior session state.',
      );
      await _clearSessionInternal(
        userId: previousUid,
        stopServices: true,
        epoch: epoch,
      );
    }

    if (_sessionEpoch != epoch) return;
    _inMemoryActiveUid = userId;
    await LocalCacheService.instance.setString(_activeUidKey, userId);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_activeUidKey, userId);
    } catch (_) {}
  }

  /// Synchronously reads the last persisted bottom-nav tab index for [userId]
  /// and [role], returning [defaultIndex] if missing, expired, or belonging to
  /// a different user.
  int getSavedTabSync(
    String userId,
    UserRole role, {
    int defaultIndex = 1,
    int maxIndex = 3,
  }) {
    if (userId.isEmpty) return defaultIndex;
    final owner = LocalCacheService.instance.getString(_activeUidKey);
    if (owner != null && owner.isNotEmpty && owner != userId) {
      return defaultIndex;
    }
    final savedAt = LocalCacheService.instance.getInt(_savedAtKey(userId)) ?? 0;
    if (savedAt > 0 &&
        DateTime.now().millisecondsSinceEpoch - savedAt > _maxAge.inMilliseconds) {
      return defaultIndex;
    }
    final savedTab = LocalCacheService.instance.getInt(_tabKey(userId, role));
    if (savedTab == null || savedTab < 0 || savedTab > maxIndex) {
      return defaultIndex;
    }
    return savedTab;
  }

  /// Persists the active bottom-navigation tab for [userId] & [role].
  Future<void> saveTab(String userId, UserRole role, int tabIndex) async {
    if (userId.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await LocalCacheService.instance.setString(_activeUidKey, userId);
    await LocalCacheService.instance.setInt(_tabKey(userId, role), tabIndex);
    await LocalCacheService.instance.setInt(_savedAtKey(userId), now);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_activeUidKey, userId);
      await prefs.setInt(_tabKey(userId, role), tabIndex);
      await prefs.setInt(_savedAtKey(userId), now);
    } catch (_) {}
  }

  /// Persists the active high-level route (`'dispatch'`, `'live_trip'`, etc.)
  /// for [userId] so background OS kills return smoothly to that workflow.
  Future<void> saveRoute(
    String userId,
    String route, {
    String? tripId,
  }) async {
    if (userId.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await LocalCacheService.instance.setString(_activeUidKey, userId);
    await LocalCacheService.instance.setString(_routeKey(userId), route);
    await LocalCacheService.instance.setInt(_savedAtKey(userId), now);
    if (tripId != null && tripId.isNotEmpty) {
      await LocalCacheService.instance.setString(_tripIdKey(userId), tripId);
    } else {
      await LocalCacheService.instance.remove(_tripIdKey(userId));
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_activeUidKey, userId);
      await prefs.setString(_routeKey(userId), route);
      await prefs.setInt(_savedAtKey(userId), now);
      if (tripId != null && tripId.isNotEmpty) {
        await prefs.setString(_tripIdKey(userId), tripId);
      } else {
        await prefs.remove(_tripIdKey(userId));
      }
    } catch (_) {}
  }

  /// Clears any pending sub-route marker (e.g. when returning back to Home).
  Future<void> clearRoute(String userId) async {
    if (userId.isEmpty) return;
    await LocalCacheService.instance.remove(_routeKey(userId));
    await LocalCacheService.instance.remove(_tripIdKey(userId));
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_routeKey(userId));
      await prefs.remove(_tripIdKey(userId));
    } catch (_) {}
  }

  /// Returns a valid saved sub-route (`route`, optional `tripId`) for [userId]
  /// if within [_maxAge], or `null` otherwise.
  ({String route, String? tripId})? getPendingRestoreRouteSync(String userId) {
    if (userId.isEmpty) return null;
    final owner = LocalCacheService.instance.getString(_activeUidKey);
    if (owner != null && owner.isNotEmpty && owner != userId) {
      return null;
    }
    final savedAt = LocalCacheService.instance.getInt(_savedAtKey(userId)) ?? 0;
    if (savedAt > 0 &&
        DateTime.now().millisecondsSinceEpoch - savedAt > _maxAge.inMilliseconds) {
      return null;
    }
    final route = LocalCacheService.instance.getString(_routeKey(userId));
    if (route == null || route.isEmpty || route == 'home') return null;
    final tripId = LocalCacheService.instance.getString(_tripIdKey(userId));
    return (route: route, tripId: (tripId != null && tripId.isNotEmpty) ? tripId : null);
  }

  /// Clears all saved navigation/tab/route/draft/driver/role caches on logout.
  Future<void> clearAllOnSignOut({String? userId}) async {
    final epoch = ++_sessionEpoch;
    final targetUid = (userId != null && userId.isNotEmpty)
        ? userId
        : (_inMemoryActiveUid ??
            LocalCacheService.instance.getString(_activeUidKey) ??
            await _readPrefString(_activeUidKey));
    _inMemoryActiveUid = null;
    await _clearSessionInternal(
      userId: targetUid,
      stopServices: true,
      epoch: epoch,
    );
  }

  Future<void> _clearSessionInternal({
    String? userId,
    required bool stopServices,
    required int epoch,
  }) async {
    if (stopServices) {
      try {
        await DriverPresenceService.instance.onDriverSignOut(userId: userId);
      } catch (_) {}
      try {
        await DriverWakeService.instance.clearSession();
      } catch (_) {}
      // Only tear down the call session if no newer sign-in/bindActiveUser
      // has already taken ownership during the awaits above.
      if (_sessionEpoch == epoch) {
        try {
          await CallServiceManager.instance.clearUserSession();
        } catch (_) {}
      }
      AwarenessTooltipService.instance.resetSession();
      SosService.instance.stopGpsStreaming();
      PushNotificationService.clearBoundUser();
      PushNotificationService.incomingOfferNotifier.value = null;
      LocationService.clearRouteCache();
    }

    await RoleController.instance.clearSession(userId: userId);
    await DriverSessionCache.instance.clear();
    await FormDraftManager.instance.clearAllForUser(userId);

    await LocalCacheService.instance.remove(_activeUidKey);
    if (userId != null && userId.isNotEmpty) {
      for (final role in UserRole.values) {
        await LocalCacheService.instance.remove(_tabKey(userId, role));
      }
      await LocalCacheService.instance.remove(_routeKey(userId));
      await LocalCacheService.instance.remove(_tripIdKey(userId));
      await LocalCacheService.instance.remove(_savedAtKey(userId));
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_activeUidKey);
      await prefs.remove('driver_active_vehicle');
      await prefs.remove('driver_online_session');
      await prefs.remove('driver_is_online');
      await prefs.remove('active_trip_id');
      await prefs.remove('pending_offer_payload');
      await prefs.remove('native_handled_order_id');
      await prefs.remove('native_handled_order_ts');
      if (userId != null && userId.isNotEmpty) {
        for (final role in UserRole.values) {
          await prefs.remove(_tabKey(userId, role));
        }
        await prefs.remove(_routeKey(userId));
        await prefs.remove(_tripIdKey(userId));
        await prefs.remove(_savedAtKey(userId));
      }
    } catch (e) {
      debugPrint('UserSessionStateService._clearSessionInternal error: $e');
    }
  }

  Future<String?> _readPrefString(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(key);
    } catch (_) {
      return null;
    }
  }
}
