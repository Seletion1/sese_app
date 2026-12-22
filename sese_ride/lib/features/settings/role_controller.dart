import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/sese_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../driver/services/driver_wake_service.dart';

/// Driver onboarding status scenarios when a Customer attempts to switch to Driver Mode.
enum DriverOnboardingScenario {
  /// Scenario A: Fully Onboarded.
  /// User has submitted personal verification documents and vehicle details.
  /// Allowed to switch directly to Driver View.
  scenarioA,

  /// Scenario B: Missing Vehicle Only.
  /// Personal ID details are verified or submitted, but vehicle details are missing.
  /// Direct user to Add Vehicle / Manage Fleet before unlocking active driver status.
  scenarioB,

  /// Scenario C: Unverified / New.
  /// Has not completed Step 2 personal information and verification form.
  /// Prompts dialog: "Complete Driver Profile to start earning" and routes to Step 2.
  scenarioC,
}

/// Global controller managing Dual Role Switching, Cross-Onboarding, and
/// the 10-Minute Active Trip Protection Countdown.
class RoleController extends ChangeNotifier {
  static final RoleController instance = RoleController._();

  RoleController._();

  UserRole _currentRole = UserRole.customer;
  UserRole get currentRole => _currentRole;

  bool _hasActiveTripProtection = false;
  bool get hasActiveTripProtection => _hasActiveTripProtection;

  int _remainingCountdownSeconds = 600; // 10 minutes (600 seconds)
  int get remainingCountdownSeconds => _remainingCountdownSeconds;

  Timer? _countdownTimer;
  VoidCallback? _onCountdownExpired;
  String? _countdownUserId;
  int? _countdownExpiresAtMs;

  static const String _sessionStateField = 'sessionState';
  static const String _activeModeField = 'activeMode';
  static const String _activeModeUpdatedAtField = 'activeModeUpdatedAtMs';
  static const String _activeTripProtectionExpiryField =
      'activeTripProtectionExpiresAtMs';

  /// Human-readable countdown display (e.g., "09:59").
  String get countdownDisplay {
    final minutes = (_remainingCountdownSeconds ~/ 60).toString().padLeft(2, '0');
    final seconds = (_remainingCountdownSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  void setCurrentRole(UserRole role) {
    if (_currentRole != role) {
      _currentRole = role;
      notifyListeners();
    }
  }

  static UserRole _normalizeAppMode(UserRole role) =>
      role == UserRole.driver ? UserRole.driver : UserRole.customer;

  /// Synchronous cache lookup for instantaneous 0ms frame-1 UI rendering.
  UserRole getCachedRoleSync(String userId, UserRole fallbackRole) {
    final normalizedFallback = _normalizeAppMode(fallbackRole);
    final isOnlineDriver = DriverSessionCache.instance.isOnline &&
        (DriverSessionCache.instance.driverUid.isEmpty ||
            DriverSessionCache.instance.driverUid == userId);
    final hasPendingDriverOffer =
        PushNotificationService.incomingOfferNotifier.value != null;
    if (isOnlineDriver || hasPendingDriverOffer) {
      _currentRole = UserRole.driver;
      return UserRole.driver;
    }

    final fallbackOwner =
        LocalCacheService.instance.getString(_fallbackLastUidKey);
    final cachedStr = LocalCacheService.instance.getString(_localModeKey(userId)) ??
        ((fallbackOwner == null || fallbackOwner == userId)
            ? LocalCacheService.instance.getString(_fallbackLocalModeKey)
            : null);
    final role = _modeFromString(cachedStr);
    if (role != null) {
      _currentRole = role;
      return role;
    }
    _currentRole = normalizedFallback;
    return normalizedFallback;
  }

  /// Clears active in-memory role state and persisted mode caches on sign-out
  /// or account switch so the next account starts cleanly on its own role.
  Future<void> clearSession({String? userId}) async {
    _cancelCountdownTimer();
    _hasActiveTripProtection = false;
    _remainingCountdownSeconds = 600;
    _countdownUserId = null;
    _countdownExpiresAtMs = null;
    _onCountdownExpired = null;
    _currentRole = UserRole.customer;
    notifyListeners();

    await LocalCacheService.instance.remove(_fallbackLocalModeKey);
    await LocalCacheService.instance.remove(_fallbackLocalModeUpdatedAtKey);
    await LocalCacheService.instance.remove(_fallbackLastUidKey);
    if (userId != null && userId.isNotEmpty) {
      await LocalCacheService.instance.remove(_localModeKey(userId));
      await LocalCacheService.instance.remove(_localModeUpdatedAtKey(userId));
      await LocalCacheService.instance.remove(_localProtectionExpiryKey(userId));
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_fallbackLocalModeKey);
      await prefs.remove(_fallbackLocalModeUpdatedAtKey);
      await prefs.remove(_fallbackLastUidKey);
      if (userId != null && userId.isNotEmpty) {
        await prefs.remove(_localModeKey(userId));
        await prefs.remove(_localModeUpdatedAtKey(userId));
        await prefs.remove(_localProtectionExpiryKey(userId));
      }
    } catch (e) {
      debugPrint('RoleController.clearSession error: $e');
    }
  }

  /// Restores the last user-selected ride mode, choosing the newest local or
  /// server snapshot so offline mode changes survive relaunch and later sync.
  Future<UserRole> restoreSession({
    required String userId,
    required UserRole fallbackRole,
    required VoidCallback onProtectionExpired,
  }) async {
    if (userId.isEmpty) return fallbackRole;

    String? localMode;
    var localUpdatedAtMs = 0;
    int? localProtectionExpiryMs;
    try {
      final prefs = await SharedPreferences.getInstance();
      final fallbackOwner = prefs.getString(_fallbackLastUidKey);
      final allowFallback = fallbackOwner == null || fallbackOwner == userId;
      localMode = prefs.getString(_localModeKey(userId)) ??
          (allowFallback ? prefs.getString(_fallbackLocalModeKey) : null);
      localUpdatedAtMs = prefs.getInt(_localModeUpdatedAtKey(userId)) ??
          (allowFallback ? prefs.getInt(_fallbackLocalModeUpdatedAtKey) : null) ??
          0;
      localProtectionExpiryMs =
          prefs.getInt(_localProtectionExpiryKey(userId));
    } catch (e) {
      debugPrint('RoleController.restoreSession local state failed: $e');
    }

    // Instantly apply locally cached mode if available so UI restores immediately
    final initialLocalRole = _modeFromString(localMode);
    if (initialLocalRole != null) {
      setCurrentRole(initialLocalRole);
    }

    String? serverMode;
    var serverUpdatedAtMs = 0;
    int? serverProtectionExpiryMs;
    try {
      final snapshot = await FirebaseFirestore.instance
          .collection('users')
          .doc(userId)
          .get()
          .timeout(const Duration(seconds: 4));
      final state = snapshot.data()?[_sessionStateField];
      if (state is Map) {
        serverMode = state[_activeModeField]?.toString();
        serverUpdatedAtMs = _asMillis(state[_activeModeUpdatedAtField]) ?? 0;
        serverProtectionExpiryMs =
            _asMillis(state[_activeTripProtectionExpiryField]);
      }
    } catch (e) {
      debugPrint('RoleController.restoreSession server state unavailable: $e');
    }

    final normalizedFallback = _normalizeAppMode(fallbackRole);
    final parsedServerMode = _modeFromString(serverMode);
    // Allow server mode to override local mode only if the server update was
    // recorded distinctly after the local change (5s clock-skew tolerance)
    // or if no local preference existed.
    final useServer = parsedServerMode != null &&
        (serverUpdatedAtMs > (localUpdatedAtMs + 5000) || initialLocalRole == null);
    final restoredRole =
        useServer ? parsedServerMode : (initialLocalRole ?? normalizedFallback);

    // Check Android native foreground-service/bubble online state and any
    // pending wake intent so cold wakes (or sessions older than the 8h cache
    // TTL) always preserve Driver Mode.
    var isNativeOnlineDriver = false;
    var hasNativePendingOrder = false;
    final nativeWake = await DriverWakeService.instance.getNativeDriverWakeState();
    if (nativeWake != null) {
      final nativeUid = (nativeWake['driverUid'] ?? '').toString().trim();
      final uidMatches = nativeUid.isEmpty || nativeUid == userId;
      final nativeOnline = nativeWake['isOnline'] == true ||
          nativeWake['hasActiveTrip'] == true;
      final pendingOrderId =
          (nativeWake['pendingOrderId'] ?? '').toString().trim();
      final pendingOrderType =
          (nativeWake['pendingOrderType'] ?? 'incoming_order').toString().trim();
      isNativeOnlineDriver = uidMatches && nativeOnline;
      hasNativePendingOrder = uidMatches && pendingOrderId.isNotEmpty;
      if (hasNativePendingOrder &&
          PushNotificationService.incomingOfferNotifier.value == null) {
        PushNotificationService.incomingOfferNotifier.value = <String, String>{
          'tripId': pendingOrderId,
          'type': pendingOrderType.isEmpty ? 'incoming_order' : pendingOrderType,
        };
      }
    }

    // If driver is actively online or receiving an incoming driver offer,
    // enforce Driver Mode so the app restores directly into Driver View.
    final isOnlineDriver = DriverSessionCache.instance.isOnline &&
        (DriverSessionCache.instance.driverUid.isEmpty ||
            DriverSessionCache.instance.driverUid == userId);
    final hasPendingDriverOffer =
        PushNotificationService.incomingOfferNotifier.value != null;

    final effectiveRole = (isOnlineDriver ||
            isNativeOnlineDriver ||
            hasPendingDriverOffer ||
            hasNativePendingOrder)
        ? UserRole.driver
        : restoredRole;

    debugPrint(
      'RoleController.restoreSession(uid=$userId): '
      'local=$initialLocalRole server=$parsedServerMode fallback=$normalizedFallback '
      'onlineCache=$isOnlineDriver nativeOnline=$isNativeOnlineDriver '
      'pendingOffer=$hasPendingDriverOffer nativeWakeOrder=$hasNativePendingOrder '
      '-> effective=$effectiveRole',
    );

    setCurrentRole(effectiveRole);

    if (effectiveRole == UserRole.driver && restoredRole != UserRole.driver) {
      unawaited(activateMode(userId, UserRole.driver));
    }

    if (effectiveRole == UserRole.customer) {
      final expiry = (useServer
              ? serverProtectionExpiryMs
              : localProtectionExpiryMs) ??
          (useServer ? localProtectionExpiryMs : serverProtectionExpiryMs);
      if (expiry != null) {
        final remainingMs = expiry - DateTime.now().millisecondsSinceEpoch;
        if (remainingMs > 0) {
          startActiveTripCountdown(
            userId: userId,
            expiresAtMs: expiry,
            duration: Duration(milliseconds: remainingMs),
            onExpired: onProtectionExpired,
          );
        } else {
          await activateMode(userId, UserRole.driver);
          await _clearActiveTripProtection(userId);
          return UserRole.driver;
        }
      }
    }

    return effectiveRole;
  }

  /// Updates the active mode in memory and writes it to both local storage
  /// and the user's server session snapshot.
  Future<void> activateMode(String userId, UserRole role) async {
    final normalizedRole = _normalizeAppMode(role);
    setCurrentRole(normalizedRole);
    if (userId.isEmpty) return;

    if (normalizedRole == UserRole.driver) {
      _cancelCountdownTimer();
      _hasActiveTripProtection = false;
      _remainingCountdownSeconds = 600;
      _countdownUserId = null;
      _countdownExpiresAtMs = null;
      _onCountdownExpired = null;
      notifyListeners();
    }

    final updatedAtMs = DateTime.now().millisecondsSinceEpoch;
    LocalCacheService.instance.setString(_localModeKey(userId), normalizedRole.name);
    LocalCacheService.instance.setString(_fallbackLocalModeKey, normalizedRole.name);
    LocalCacheService.instance.setString(_fallbackLastUidKey, userId);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_localModeKey(userId), normalizedRole.name);
      await prefs.setInt(_localModeUpdatedAtKey(userId), updatedAtMs);
      await prefs.setString(_fallbackLocalModeKey, normalizedRole.name);
      await prefs.setInt(_fallbackLocalModeUpdatedAtKey, updatedAtMs);
      await prefs.setString(_fallbackLastUidKey, userId);
      if (normalizedRole == UserRole.driver) {
        await prefs.remove(_localProtectionExpiryKey(userId));
      }
    } catch (e) {
      debugPrint('RoleController.activateMode local write failed: $e');
    }

    final sessionState = <String, dynamic>{
      _activeModeField: normalizedRole.name,
      _activeModeUpdatedAtField: updatedAtMs,
      if (normalizedRole == UserRole.driver) _activeTripProtectionExpiryField: null,
    };
    try {
      await FirebaseFirestore.instance
          .collection('users')
          .doc(userId)
          .set({_sessionStateField: sessionState}, SetOptions(merge: true))
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      debugPrint('RoleController.activateMode server write failed: $e');
    }
  }

  /// Checks user profile state in Firestore to determine cross-onboarding scenario
  /// when switching from Customer to Driver.
  Future<DriverOnboardingScenario> evaluateDriverEligibility(
    String uid, {
    FirebaseFirestore? firestore,
  }) async {
    if (uid.isEmpty) return DriverOnboardingScenario.scenarioC;
    final db = firestore ?? FirebaseFirestore.instance;

    try {
      final doc = await db.collection('drivers').doc(uid).get();
      if (!doc.exists || doc.data() == null) {
        return DriverOnboardingScenario.scenarioC;
      }

      final data = doc.data()!;
      final status = (data[DriverVerification.fieldStatus] ?? '').toString().toLowerCase();
      final isProfileVerified = data[DriverVerification.fieldProfileVerified] == true;
      final isVehicleVerified = data[DriverVerification.fieldVehicleVerified] == true;
      final step2Done = data['onboardingStep2CompletedAt'] != null ||
          data['roadsideOnboardingCompleted'] == true ||
          status == DriverVerification.unverifiedGrace ||
          status == DriverVerification.underReviewGrace ||
          status == DriverVerification.humanReviewPending ||
          status == DriverVerification.rejectedAwaitingApproval ||
          status == DriverVerification.verified ||
          status == DriverVerification.pending ||
          status == DriverVerification.pendingReview ||
          status == DriverVerification.pendingHumanReview ||
          status == DriverVerification.approved;

      if (!step2Done || status == DriverVerification.pendingOnboarding) {
        return DriverOnboardingScenario.scenarioC;
      }

      // Check vehicles
      bool hasVehicles = isVehicleVerified;
      if (!hasVehicles) {
        try {
          final vehiclesSnap = await db
              .collection('drivers')
              .doc(uid)
              .collection('vehicles')
              .limit(1)
              .get();
          hasVehicles = vehiclesSnap.docs.isNotEmpty;
        } catch (_) {}
      }

      if (isProfileVerified && hasVehicles) {
        return DriverOnboardingScenario.scenarioA;
      }

      if (isProfileVerified || step2Done) {
        if (!hasVehicles) {
          return DriverOnboardingScenario.scenarioB;
        }
        return DriverOnboardingScenario.scenarioA;
      }

      return DriverOnboardingScenario.scenarioC;
    } catch (e) {
      debugPrint('RoleController.evaluateDriverEligibility error: $e');
      return DriverOnboardingScenario.scenarioC;
    }
  }

  /// Active Trip Protection Rule:
  /// Check if driver has an active order status (`accepted`, `arrived`, `in_transit`).
  ///
  /// Trips carry the assignee nested at `driver.driverId` (see
  /// `DriverDispatchService.activeTripStream` and the `trips` rules) — the
  /// query must use the nested path or it never matches.
  Future<bool> checkDriverHasActiveTrip(
    String driverId, {
    FirebaseFirestore? firestore,
  }) async {
    if (driverId.isEmpty) return false;
    final db = firestore ?? FirebaseFirestore.instance;

    const activeStatuses = [
      'DRIVER_ACCEPTED',
      'DRIVER_ARRIVING',
      'DRIVER_ARRIVED',
      'IN_PROGRESS',
      'accepted',
      'arrived',
      'in_transit',
    ];

    try {
      final snap = await db
          .collection('trips')
          .where('driver.driverId', isEqualTo: driverId)
          .where('status', whereIn: activeStatuses)
          .limit(10)
          .get();

      for (final doc in snap.docs) {
        final data = doc.data();
        final customerId =
            (data['customerId'] ?? data['userId'] ?? '').toString();
        // Exclude self-booked customer orders
        if (customerId != driverId) {
          return true;
        }
      }
      return false;
    } catch (e) {
      debugPrint('RoleController.checkDriverHasActiveTrip error: $e');
      return false;
    }
  }

  /// Starts or resumes the active-trip protection timer against an absolute
  /// expiry so backgrounding or process recreation does not restart 10 minutes.
  void startActiveTripCountdown({
    required VoidCallback onExpired,
    String? userId,
    int? expiresAtMs,
    Duration duration = const Duration(minutes: 10),
  }) {
    _cancelCountdownTimer();
    _hasActiveTripProtection = true;
    _countdownUserId = userId;
    _countdownExpiresAtMs = expiresAtMs ??
        DateTime.now().add(duration).millisecondsSinceEpoch;
    _remainingCountdownSeconds = math
        .max(
          0,
          ((_countdownExpiresAtMs! - DateTime.now().millisecondsSinceEpoch) /
                  1000)
              .ceil(),
        )
        .toInt();
    _onCountdownExpired = onExpired;
    notifyListeners();

    if (userId != null) {
      unawaited(_persistActiveTripProtection(userId, _countdownExpiresAtMs!));
    }
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final expiresAt = _countdownExpiresAtMs;
      if (expiresAt == null) return;
      _remainingCountdownSeconds = math
          .max(
            0,
            ((expiresAt - DateTime.now().millisecondsSinceEpoch) / 1000).ceil(),
          )
          .toInt();
      if (_remainingCountdownSeconds == 0) {
        final expiredUserId = _countdownUserId;
        final onExpired = _onCountdownExpired;
        cancelActiveTripCountdown();
        if (expiredUserId != null) {
          unawaited(activateMode(expiredUserId, UserRole.driver));
        } else {
          setCurrentRole(UserRole.driver);
        }
        onExpired?.call();
      } else {
        notifyListeners();
      }
    });
  }

  /// Cancels any active countdown timer.
  void cancelActiveTripCountdown({String? userId}) {
    final ownerId = userId ?? _countdownUserId;
    _cancelCountdownTimer();
    _hasActiveTripProtection = false;
    _remainingCountdownSeconds = 600;
    _countdownUserId = null;
    _countdownExpiresAtMs = null;
    _onCountdownExpired = null;
    notifyListeners();
    if (ownerId != null) unawaited(_clearActiveTripProtection(ownerId));
  }

  void _cancelCountdownTimer() {
    _countdownTimer?.cancel();
    _countdownTimer = null;
  }

  Future<void> _persistActiveTripProtection(
    String userId,
    int expiresAtMs,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_localProtectionExpiryKey(userId), expiresAtMs);
    } catch (e) {
      debugPrint('RoleController: local trip protection save failed: $e');
    }
    try {
      await FirebaseFirestore.instance
          .collection('users')
          .doc(userId)
          .set({
            _sessionStateField: {
              _activeTripProtectionExpiryField: expiresAtMs,
            },
          }, SetOptions(merge: true))
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      debugPrint('RoleController: server trip protection save failed: $e');
    }
  }

  Future<void> _clearActiveTripProtection(String userId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_localProtectionExpiryKey(userId));
    } catch (e) {
      debugPrint('RoleController: local trip protection clear failed: $e');
    }
    try {
      await FirebaseFirestore.instance
          .collection('users')
          .doc(userId)
          .set({
            _sessionStateField: {
              _activeTripProtectionExpiryField: null,
            },
          }, SetOptions(merge: true))
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      debugPrint('RoleController: server trip protection clear failed: $e');
    }
  }

  static String _localModeKey(String userId) => 'active_mode_$userId';
  static String _localModeUpdatedAtKey(String userId) =>
      'active_mode_updated_at_$userId';
  static const String _fallbackLocalModeKey = 'active_mode_last';
  static const String _fallbackLocalModeUpdatedAtKey =
      'active_mode_last_updated_at';
  static const String _fallbackLastUidKey = 'active_mode_last_uid';
  static String _localProtectionExpiryKey(String userId) =>
      'active_trip_protection_expires_at_$userId';

  static UserRole? _modeFromString(String? value) {
    return switch (value) {
      'customer' => UserRole.customer,
      'driver' => UserRole.driver,
      _ => null,
    };
  }

  static int? _asMillis(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is Timestamp) return value.millisecondsSinceEpoch;
    if (value is DateTime) return value.millisecondsSinceEpoch;
    return null;
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }
}
