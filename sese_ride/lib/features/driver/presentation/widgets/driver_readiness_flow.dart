import 'dart:async';
import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sese_core/sese_core.dart';

/// Mounts on [DriverDashboardScreen] to enforce the 1-order Driver Readiness
/// Check (same-location practice ride + real-time eligibility pre-flight +
/// cooldown auto-retry + resume guard + mid-flight admin disable unblock).
///
/// Renders `SizedBox.shrink()` for legacy/exempt drivers (`readinessCompleted == null`),
/// already-ready drivers (`readinessCompleted == true`), or whenever
/// `appConfig/driverReadiness.enabled == false`.
class DriverReadinessBannerAndFlow extends StatefulWidget {
  final String driverId;
  final bool isOnline;
  final bool isHomeTabActive;
  final bool hasActiveTrip;
  final LatLng? currentPosition;
  final FutureOr<void> Function()? onOpenWallet;

  const DriverReadinessBannerAndFlow({
    super.key,
    required this.driverId,
    required this.isOnline,
    required this.isHomeTabActive,
    required this.hasActiveTrip,
    this.currentPosition,
    this.onOpenWallet,
  });

  @override
  State<DriverReadinessBannerAndFlow> createState() =>
      _DriverReadinessBannerAndFlowState();
}

class _DriverReadinessBannerAndFlowState
    extends State<DriverReadinessBannerAndFlow>
    with WidgetsBindingObserver {
  StreamSubscription<DriverReadinessConfig>? _configSub;
  StreamSubscription<DriverReadinessState>? _driverSub;

  DriverReadinessConfig _config = DriverReadinessConfig.defaults;
  DriverReadinessState _state = DriverReadinessState.empty;

  Timer? _cooldownTimer;
  Duration _cooldownRemaining = Duration.zero;
  bool _modalOpen = false;
  bool _startingRide = false;
  bool _autoPromptedForCurrentOnline = false;
  bool _wasEnabled = true;

  /// Non-null when a fixable eligibility check failed (zero-penalty state).
  /// Values: 'insufficient_wallet_balance' | 'location_missing' |
  /// 'notifications_disabled' | 'battery_opt_enabled'
  String? _actionNeededReason;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _configSub = DriverReadinessService.instance.streamConfig().listen((cfg) {
      if (!mounted) return;
      final disabledMidFlight = _wasEnabled && !cfg.enabled;
      _wasEnabled = cfg.enabled;
      setState(() => _config = cfg);
      if (disabledMidFlight) {
        _cancelCooldownTimer();
        if (_modalOpen) {
          Navigator.of(context, rootNavigator: true).maybePop();
        }
        if (_state.readinessCompleted == false) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Readiness check disabled by admin. Live customer orders are now unlocked.',
              ),
            ),
          );
        }
      } else {
        _evaluateFlowState();
      }
    });

    if (widget.driverId.isNotEmpty && widget.driverId != 'current_driver') {
      _driverSub = DriverReadinessService.instance
          .streamDriverReadinessState(widget.driverId)
          .listen((st) {
        if (!mounted) return;
        setState(() => _state = st);
        _evaluateFlowState();
      });
    }
  }

  @override
  void didUpdateWidget(covariant DriverReadinessBannerAndFlow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.driverId != widget.driverId &&
        widget.driverId.isNotEmpty &&
        widget.driverId != 'current_driver') {
      _driverSub?.cancel();
      _driverSub = DriverReadinessService.instance
          .streamDriverReadinessState(widget.driverId)
          .listen((st) {
        if (!mounted) return;
        setState(() => _state = st);
        _evaluateFlowState();
      });
    }
    if (oldWidget.isOnline && !widget.isOnline) {
      // Driver went offline: stop cooldown timer immediately so it never fires offline.
      _cancelCooldownTimer();
      _autoPromptedForCurrentOnline = false;
    } else if (!oldWidget.isOnline && widget.isOnline) {
      _autoPromptedForCurrentOnline = false;
      _evaluateFlowState();
    } else if (!oldWidget.isHomeTabActive && widget.isHomeTabActive) {
      _evaluateFlowState();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelCooldownTimer();
    _configSub?.cancel();
    _driverSub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _actionNeededReason != null &&
        widget.isOnline &&
        _isBlocked) {
      _recheckActionNeededSilently();
    }
  }

  Future<void> _recheckActionNeededSilently() async {
    final reason = _actionNeededReason;
    if (reason == null || !mounted) return;
    bool resolved = false;
    if (reason == 'insufficient_wallet_balance') {
      final check = await DriverReadinessService.instance
          .checkWalletEligibilityReadOnly(widget.driverId);
      resolved = check.ok;
    } else if (reason == 'location_missing') {
      final gps = await _resolveDriverGps();
      resolved = gps != null;
    } else if (reason == 'notifications_disabled') {
      resolved = (await Permission.notification.status).isGranted;
    } else if (reason == 'battery_opt_enabled') {
      resolved = !Platform.isAndroid ||
          (await Permission.ignoreBatteryOptimizations.status).isGranted;
    }
    if (resolved && mounted) {
      setState(() => _actionNeededReason = null);
    }
  }

  bool get _isBlocked => _state.isBlockedByReadiness(_config);

  void _cancelCooldownTimer() {
    _cooldownTimer?.cancel();
    _cooldownTimer = null;
  }

  void _evaluateFlowState() {
    if (!mounted) return;
    if (!_isBlocked || !widget.isOnline || widget.hasActiveTrip) {
      _cancelCooldownTimer();
      return;
    }

    // 1. Resume guard: if an active practice ride exists, resume it immediately.
    final activeRideId = _state.readinessActiveRideId;
    if (activeRideId != null && activeRideId.isNotEmpty) {
      _cancelCooldownTimer();
      if (!_modalOpen && widget.isHomeTabActive) {
        _openPracticeRideModal(activeRideId);
      }
      return;
    }

    // 2. Action Needed (zero-penalty): never run countdown or auto-retry.
    if (_actionNeededReason != null) {
      _cancelCooldownTimer();
      return;
    }

    // 3. Paused after repeated misses: never auto-ring or auto-retry.
    if (_state.readinessPaused) {
      _cancelCooldownTimer();
      return;
    }

    // 4. Temporary cooldown state: tick 1s countdown while online, auto-retry at 00:00.
    if (_state.isInCooldown) {
      _startCooldownCountdown();
      return;
    }
    _cancelCooldownTimer();

    // 5. First time going online while pending readiness: open Pre-Flight checklist.
    if (!_autoPromptedForCurrentOnline &&
        !_modalOpen &&
        widget.isHomeTabActive) {
      _autoPromptedForCurrentOnline = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            widget.isOnline &&
            widget.isHomeTabActive &&
            _isBlocked &&
            !_state.readinessPaused &&
            _actionNeededReason == null &&
            !_modalOpen) {
          _openPreflightSheet(manualStart: false);
        }
      });
    }
  }

  void _startCooldownCountdown() {
    _cancelCooldownTimer();
    void updateTick() {
      if (!mounted || !widget.isOnline || !_isBlocked) {
        _cancelCooldownTimer();
        return;
      }
      final rem = _state.cooldownRemaining;
      setState(() => _cooldownRemaining = rem);
      if (rem == Duration.zero) {
        _cancelCooldownTimer();
        if (!_modalOpen && !_startingRide && widget.isHomeTabActive) {
          _triggerStartPracticeRide();
        }
      }
    }

    updateTick();
    if (_state.cooldownRemaining > Duration.zero) {
      _cooldownTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => updateTick(),
      );
    }
  }

  Future<LatLng?> _resolveDriverGps() async {
    if (widget.currentPosition != null &&
        widget.currentPosition!.latitude.abs() > 0.0001) {
      return widget.currentPosition;
    }
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 8),
        ),
      );
      return LatLng(pos.latitude, pos.longitude);
    } catch (_) {
      try {
        final last = await Geolocator.getLastKnownPosition();
        if (last != null) return LatLng(last.latitude, last.longitude);
      } catch (_) {}
      return null;
    }
  }

  Future<void> _openPreflightSheet({bool manualStart = false}) async {
    if (_modalOpen || !mounted) return;
    _modalOpen = true;
    try {
      final result = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        isDismissible: true,
        enableDrag: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (ctx) => _ReadinessPreflightSheet(
          driverId: widget.driverId,
          config: _config,
          manualStart: manualStart,
          resolveGps: _resolveDriverGps,
          onOpenWallet: () {
            Navigator.of(ctx).pop('needs_action:insufficient_wallet_balance');
            Future<void>.value(widget.onOpenWallet?.call())
                .then((_) => _recheckActionNeededSilently());
          },
        ),
      );
      _modalOpen = false;
      if (!mounted || result == null || result.isEmpty) return;
      if (result.startsWith('needs_action:')) {
        setState(() {
          _actionNeededReason = result.substring('needs_action:'.length);
        });
        _cancelCooldownTimer();
      } else {
        setState(() => _actionNeededReason = null);
        await _openPracticeRideModal(result);
      }
    } finally {
      _modalOpen = false;
    }
  }

  Future<void> _triggerStartPracticeRide({bool manualStart = false}) async {
    if (_startingRide || _modalOpen || !mounted) return;
    if (!manualStart && (_state.readinessPaused || _actionNeededReason != null)) {
      return;
    }
    setState(() => _startingRide = true);
    try {
      // Re-verify read-only wallet eligibility before auto-retrying (zero-penalty)
      if (_config.requireWalletCheck) {
        final walletCheck = await DriverReadinessService.instance
            .checkWalletEligibilityReadOnly(widget.driverId);
        if (!walletCheck.ok) {
          if (mounted) {
            setState(() => _actionNeededReason = 'insufficient_wallet_balance');
            _cancelCooldownTimer();
          }
          return;
        }
      }
      final gps = await _resolveDriverGps();
      if (gps == null) {
        if (mounted) {
          setState(() => _actionNeededReason = 'location_missing');
          _cancelCooldownTimer();
        }
        return;
      }
      final result =
          await DriverReadinessService.instance.startDriverReadinessRide(
        lat: gps.latitude,
        lng: gps.longitude,
        manualStart: manualStart,
      );
      if (!mounted) return;
      if (result['code'] == 'needs_action') {
        setState(() {
          _actionNeededReason =
              (result['reason'] ?? 'insufficient_wallet_balance').toString();
        });
        _cancelCooldownTimer();
        return;
      }
      if (result['required'] == false ||
          result['code'] == 'cooldown' ||
          result['code'] == 'paused') {
        return;
      }
      final rideMap = result['ride'] is Map
          ? Map<String, dynamic>.from(result['ride'] as Map)
          : const <String, dynamic>{};
      final rideId = (result['rideId'] ?? rideMap['rideId'] ?? '').toString();
      if (rideId.isNotEmpty && mounted) {
        setState(() => _actionNeededReason = null);
        await _openPracticeRideModal(rideId);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          action: SnackBarAction(
            label: 'Retry',
            onPressed: () => _triggerStartPracticeRide(manualStart: manualStart),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _startingRide = false);
    }
  }

  Future<void> _openPracticeRideModal(String rideId) async {
    if (_modalOpen || !mounted) return;
    _modalOpen = true;
    try {
      final outcome = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        isDismissible: false,
        enableDrag: false,
        useSafeArea: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        builder: (ctx) => _PracticeRideModal(
          rideId: rideId,
          config: _config,
          onOpenWallet: () {
            Navigator.of(ctx).pop('needs_action:insufficient_wallet_balance');
            Future<void>.value(widget.onOpenWallet?.call())
                .then((_) => _recheckActionNeededSilently());
          },
        ),
      );
      if (!mounted) return;
      if (outcome != null && outcome.startsWith('needs_action:')) {
        setState(() {
          _actionNeededReason = outcome.substring('needs_action:'.length);
        });
        _cancelCooldownTimer();
      }
    } finally {
      _modalOpen = false;
    }
  }

  String _formatMmSs(Duration d) {
    final totalSec = d.inSeconds.clamp(0, 86400);
    final m = (totalSec ~/ 60).toString().padLeft(2, '0');
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String _actionNeededMessage(String reason) {
    switch (reason) {
      case 'insufficient_wallet_balance':
        return 'Almost ready — top up your wallet to continue your practice ride. No money is deducted for this test.';
      case 'location_missing':
        return 'Almost ready — enable Location access so we can start your practice ride right where you are.';
      case 'notifications_disabled':
        return 'Almost ready — enable Push Notifications so incoming orders ring reliably.';
      case 'battery_opt_enabled':
        return 'Almost ready — disable battery optimization so incoming orders reach you in the background.';
      default:
        return 'Almost ready — resolve the required check to continue your practice ride.';
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_isBlocked) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final hasActiveRide = (_state.readinessActiveRideId ?? '').isNotEmpty;
    final actionReason = _actionNeededReason;
    final isPaused = _state.readinessPaused;
    final inCooldown =
        !isPaused && actionReason == null && _state.isInCooldown && _cooldownRemaining > Duration.zero;

    // State 1: Action Needed (Zero Penalty — Wallet / Permissions)
    if (actionReason != null && widget.isOnline && !hasActiveRide) {
      final isWallet = actionReason == 'insufficient_wallet_balance';
      return Container(
        key: const ValueKey('driver_readiness_action_needed_banner'),
        margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: AppColors.seseGold.withValues(alpha: 0.8),
            width: 1.3,
          ),
          boxShadow: const [
            BoxShadow(color: Colors.black12, blurRadius: 6, offset: Offset(0, 2)),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  isWallet ? Icons.account_balance_wallet_outlined : Icons.tune,
                  color: AppColors.seseGold,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Almost Ready',
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _actionNeededMessage(actionReason),
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.seseGold,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      minimumSize: Size.zero,
                    ),
                    onPressed: () async {
                      if (isWallet) {
                        await widget.onOpenWallet?.call();
                        await _recheckActionNeededSilently();
                      } else {
                        await openAppSettings();
                      }
                    },
                    child: Text(
                      isWallet ? 'Top Up Wallet' : 'Open Settings',
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      minimumSize: Size.zero,
                    ),
                    onPressed: _startingRide
                        ? null
                        : () async {
                            await _recheckActionNeededSilently();
                            if (!mounted) return;
                            await _openPreflightSheet(manualStart: true);
                          },
                    child: const Text(
                      'I\'ve Fixed It — Continue',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 11.5,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    }

    // State 2 (Cooldown) / State 3 (Paused after repeated misses) / Ready to Start
    return Container(
      key: const ValueKey('driver_readiness_banner'),
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: AppColors.seseGold.withValues(alpha: 0.75),
          width: 1.3,
        ),
        boxShadow: const [
          BoxShadow(
            color: Colors.black12,
            blurRadius: 6,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.seseGold.withValues(alpha: 0.18),
              shape: BoxShape.circle,
            ),
            child: Icon(
              isPaused
                  ? Icons.pause_circle_outline
                  : (inCooldown
                      ? Icons.timer_outlined
                      : Icons.verified_user_outlined),
              color: AppColors.seseGold,
              size: 20,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  isPaused
                      ? 'Practice Paused'
                      : (inCooldown
                          ? 'Practice Ride Cooldown'
                          : hasActiveRide
                              ? 'Practice Ride In Progress'
                              : 'Driver Readiness Check Required'),
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  isPaused
                      ? 'Practice paused so we don\'t keep disturbing you. Tap below whenever you\'re ready.'
                      : (inCooldown
                          ? 'Practice ride missed. Next practice ride arrives in ${_formatMmSs(_cooldownRemaining)}.'
                          : widget.isOnline
                              ? 'Complete 1 same-location practice ride to unlock live customer orders.'
                              : 'Go online to complete your 1-order practice ride and unlock live orders.'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (widget.isOnline && !inCooldown) ...[
            const SizedBox(width: 8),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _startingRide
                  ? null
                  : () {
                      if (hasActiveRide) {
                        _openPracticeRideModal(_state.readinessActiveRideId!);
                      } else {
                        _openPreflightSheet(manualStart: true);
                      }
                    },
              child: _startingRide
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black,
                      ),
                    )
                  : Text(
                      hasActiveRide
                          ? 'Resume'
                          : (isPaused ? 'Start Practice Ride' : 'Start'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                      ),
                    ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ReadinessPreflightSheet extends StatefulWidget {
  final String driverId;
  final DriverReadinessConfig config;
  final bool manualStart;
  final Future<LatLng?> Function() resolveGps;
  final VoidCallback onOpenWallet;

  const _ReadinessPreflightSheet({
    required this.driverId,
    required this.config,
    this.manualStart = false,
    required this.resolveGps,
    required this.onOpenWallet,
  });

  @override
  State<_ReadinessPreflightSheet> createState() =>
      _ReadinessPreflightSheetState();
}

class _ReadinessPreflightSheetState extends State<_ReadinessPreflightSheet>
    with WidgetsBindingObserver {
  bool _checking = true;
  bool _starting = false;
  String? _error;

  bool _notificationsOk = false;
  String _notificationsDetail = 'Checking notification permission & token...';

  bool _locationOk = false;
  String _locationDetail = 'Checking GPS permission & live fix...';
  LatLng? _gpsFix;

  bool _batteryOk = true;
  String _batteryDetail = 'Checking background battery settings...';

  bool _walletOk = true;
  String _walletDetail = 'Checking minimum wallet balance (read-only)...';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _runChecks();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _runChecks();
    }
  }

  Future<void> _runChecks() async {
    if (!mounted) return;
    setState(() {
      _checking = true;
      _error = null;
    });

    // 1. Notifications & FCM token
    bool notifOk = false;
    String notifDetail = 'Notifications permission not granted.';
    try {
      final status = await Permission.notification.status;
      final token = await FirebaseMessaging.instance.getToken();
      if (status.isGranted && token != null && token.isNotEmpty) {
        notifOk = true;
        notifDetail = 'Push alerts & token ready.';
      } else if (!status.isGranted) {
        notifDetail = 'Enable notifications to receive ride alerts.';
      } else {
        notifDetail = 'Waiting for push notification token.';
      }
    } catch (_) {
      notifDetail = 'Enable notifications in settings.';
    }

    // 2. Location permission + live GPS fix
    bool locOk = false;
    String locDetail = 'Location permission or GPS service unavailable.';
    LatLng? fix;
    try {
      final serviceOn = await Geolocator.isLocationServiceEnabled();
      final perm = await Geolocator.checkPermission();
      final permOk = perm == LocationPermission.always ||
          perm == LocationPermission.whileInUse;
      if (serviceOn && permOk) {
        fix = await widget.resolveGps();
        if (fix != null) {
          locOk = true;
          locDetail =
              'GPS locked (${fix.latitude.toStringAsFixed(4)}, ${fix.longitude.toStringAsFixed(4)}).';
        } else {
          locDetail = 'Waiting for live GPS signal. Move to open sky and retry.';
        }
      } else if (!serviceOn) {
        locDetail = 'Turn on device GPS / Location Services.';
      } else {
        locDetail = 'Allow Location permission so orders can reach you.';
      }
    } catch (_) {}

    // 3. Android Battery Optimization (N/A on iOS)
    bool battOk = true;
    String battDetail = 'N/A on iOS (managed automatically).';
    if (Platform.isAndroid) {
      try {
        final status = await Permission.ignoreBatteryOptimizations.status;
        battOk = status.isGranted;
        battDetail = battOk
            ? 'Unrestricted background execution enabled.'
            : 'Disable battery optimization so incoming orders ring reliably.';
      } catch (_) {
        battOk = false;
        battDetail = 'Disable battery optimization in settings.';
      }
    }

    // 4. Read-only minimum wallet balance check
    bool walOk = true;
    String walDetail = 'Not required by current readiness config.';
    if (widget.config.requireWalletCheck) {
      final check = await DriverReadinessService.instance
          .checkWalletEligibilityReadOnly(widget.driverId);
      walOk = check.ok;
      walDetail = check.ok
          ? 'Balance ready (${check.balance.toStringAsFixed(2)} / ${check.minBalance.toStringAsFixed(2)} credits — read-only, ₦0 charged).'
          : 'Minimum ${check.minBalance.toStringAsFixed(2)} credits required to accept orders (current: ${check.balance.toStringAsFixed(2)}). Top up wallet — practice ride charges ₦0.';
    }

    if (!mounted) return;
    setState(() {
      _notificationsOk = notifOk;
      _notificationsDetail = notifDetail;
      _locationOk = locOk;
      _locationDetail = locDetail;
      _gpsFix = fix;
      _batteryOk = battOk;
      _batteryDetail = battDetail;
      _walletOk = walOk;
      _walletDetail = walDetail;
      _checking = false;
    });
  }

  bool get _allPassed =>
      _notificationsOk && _locationOk && _batteryOk && _walletOk;

  Future<void> _startPracticeRide() async {
    if (!_allPassed || _starting || _gpsFix == null) return;
    setState(() {
      _starting = true;
      _error = null;
    });
    try {
      await DriverReadinessService.instance.saveDriverReadinessPreflight(
        notificationsOk: _notificationsOk,
        locationOk: _locationOk,
        batteryOptIgnored: Platform.isAndroid ? _batteryOk : null,
        walletOk: _walletOk,
      );
      final res = await DriverReadinessService.instance.startDriverReadinessRide(
        lat: _gpsFix!.latitude,
        lng: _gpsFix!.longitude,
        manualStart: widget.manualStart,
      );
      if (!mounted) return;
      if (res['code'] == 'needs_action') {
        final reason =
            (res['reason'] ?? 'insufficient_wallet_balance').toString();
        Navigator.of(context).pop('needs_action:$reason');
        return;
      }
      if (res['required'] == false ||
          res['code'] == 'cooldown' ||
          res['code'] == 'paused') {
        Navigator.of(context).pop(null);
        return;
      }
      final rideMap = res['ride'] is Map
          ? Map<String, dynamic>.from(res['ride'] as Map)
          : const <String, dynamic>{};
      final rideId = (res['rideId'] ?? rideMap['rideId'] ?? '').toString();
      if (rideId.isEmpty) {
        setState(() {
          _error = 'Practice ride did not return an ID. Please retry.';
          _starting = false;
        });
        return;
      }
      Navigator.of(context).pop(rideId);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = FriendlyErrorMapper.format(e);
        _starting = false;
      });
    }
  }

  Widget _buildCheckRow({
    required String title,
    required String subtitle,
    required bool ok,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: ok
              ? Colors.green.withValues(alpha: 0.45)
              : cs.error.withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            ok ? Icons.check_circle : Icons.error_outline,
            color: ok ? Colors.green.shade600 : cs.error,
            size: 22,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (!ok && actionLabel != null && onAction != null) ...[
            const SizedBox(width: 8),
            TextButton(
              onPressed: onAction,
              child: Text(
                actionLabel,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: cs.outlineVariant,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  const Icon(
                    Icons.verified_user_outlined,
                    color: AppColors.seseGold,
                    size: 26,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Driver Readiness Check',
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh),
                    tooltip: 'Re-check',
                    onPressed: _checking ? null : _runChecks,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                'Before receiving live customer orders, confirm your device is ready and complete 1 quick same-location practice ride right where you are. No real money is deducted or credited.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              if (_checking)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(child: CircularProgressIndicator()),
                )
              else ...[
                _buildCheckRow(
                  title: 'Push Notifications',
                  subtitle: _notificationsDetail,
                  ok: _notificationsOk,
                  actionLabel: 'Open Settings',
                  onAction: () async {
                    final r = await Permission.notification.request();
                    if (!r.isGranted) await openAppSettings();
                    await _runChecks();
                  },
                ),
                _buildCheckRow(
                  title: 'Location & Live GPS',
                  subtitle: _locationDetail,
                  ok: _locationOk,
                  actionLabel: 'Open Settings',
                  onAction: () async {
                    await Geolocator.requestPermission();
                    await openAppSettings();
                    await _runChecks();
                  },
                ),
                _buildCheckRow(
                  title: Platform.isAndroid
                      ? 'Battery Optimization'
                      : 'Background Execution',
                  subtitle: _batteryDetail,
                  ok: _batteryOk,
                  actionLabel: Platform.isAndroid ? 'Open Settings' : null,
                  onAction: Platform.isAndroid
                      ? () async {
                          final r = await Permission
                              .ignoreBatteryOptimizations
                              .request();
                          if (!r.isGranted) await openAppSettings();
                          await _runChecks();
                        }
                      : null,
                ),
                _buildCheckRow(
                  title: 'Wallet Balance (Read-Only)',
                  subtitle: _walletDetail,
                  ok: _walletOk,
                  actionLabel: 'Top Up Wallet',
                  onAction: widget.onOpenWallet,
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: cs.errorContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.warning_amber, color: cs.onErrorContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _error!,
                          style: TextStyle(
                            color: cs.onErrorContainer,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                height: 50,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.seseGold,
                    foregroundColor: Colors.black,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed:
                      (_checking || !_allPassed || _starting)
                          ? null
                          : _startPracticeRide,
                  child: _starting
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: Colors.black,
                          ),
                        )
                      : Text(
                          _allPassed
                              ? 'Start Practice Ride'
                              : 'Resolve Checks Above to Continue',
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PracticeRideModal extends StatefulWidget {
  final String rideId;
  final DriverReadinessConfig config;
  final VoidCallback onOpenWallet;

  const _PracticeRideModal({
    required this.rideId,
    required this.config,
    required this.onOpenWallet,
  });

  @override
  State<_PracticeRideModal> createState() => _PracticeRideModalState();
}

class _PracticeRideModalState extends State<_PracticeRideModal> {
  StreamSubscription<TrainingRideModel?>? _rideSub;
  TrainingRideModel? _ride;
  Timer? _countdownTimer;
  int _secondsLeft = 30;
  bool _playedAlert = false;
  bool _busy = false;
  String? _error;
  bool _expiredTriggered = false;

  @override
  void initState() {
    super.initState();
    _secondsLeft = widget.config.acceptTimeoutSeconds;
    _rideSub = DriverReadinessService.instance
        .streamTrainingRide(widget.rideId)
        .listen((ride) {
      if (!mounted) return;
      setState(() => _ride = ride);
      if (ride == null) return;

      if (ride.isPending && !_playedAlert) {
        _playedAlert = true;
        AppSoundService.instance.playIncomingOrderAlert();
      }
      if (ride.isPending) {
        _startAcceptCountdown(ride);
      } else {
        _countdownTimer?.cancel();
      }
      if (ride.isCancelledIneligible) {
        if (mounted) {
          final reason = ride.failureReason ?? 'insufficient_wallet_balance';
          Navigator.of(context).maybePop('needs_action:$reason');
        }
      } else if (ride.isRejected || ride.isExpired) {
        if (mounted) Navigator.of(context).maybePop();
      }
    });
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _rideSub?.cancel();
    super.dispose();
  }

  void _startAcceptCountdown(TrainingRideModel ride) {
    _countdownTimer?.cancel();
    void tick() {
      if (!mounted) {
        _countdownTimer?.cancel();
        return;
      }
      final exp = ride.expiresAt;
      if (exp == null) return;
      final secs = exp.difference(DateTime.now()).inSeconds;
      if (secs <= 0) {
        setState(() => _secondsLeft = 0);
        _countdownTimer?.cancel();
        if (!_expiredTriggered && !_busy) {
          _expiredTriggered = true;
          _rejectOrExpire('expired');
        }
      } else {
        setState(() => _secondsLeft = secs);
      }
    }

    tick();
    _countdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => tick(),
    );
  }

  Future<void> _rejectOrExpire(String reason) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await DriverReadinessService.instance.rejectOrExpireDriverReadinessRide(
        rideId: widget.rideId,
        reason: reason,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Network error ($reason): $e';
        _busy = false;
      });
    }
  }

  Future<void> _advance(String nextStatus) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await DriverReadinessService.instance.advanceDriverReadinessRide(
        rideId: widget.rideId,
        nextStatus: nextStatus,
      );
      if (!mounted) return;
      if (res['code'] == 'needs_action') {
        final reason =
            (res['reason'] ?? 'insufficient_wallet_balance').toString();
        Navigator.of(context).pop('needs_action:$reason');
        return;
      }
      if (res['code'] == 'cooldown' || res['code'] == 'paused') {
        Navigator.of(context).pop();
        return;
      }
      setState(() => _busy = false);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = FriendlyErrorMapper.format(e);
        _busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final ride = _ride;

    if (ride == null) {
      return const Padding(
        padding: EdgeInsets.all(32),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    // Completed success view
    if (ride.isDelivered) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(24, 28, 24, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.green.withValues(alpha: 0.14),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.check_circle,
                color: Colors.green.shade600,
                size: 56,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'You\'re Ready!',
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Live customer orders are now unlocked. Your wallet was not charged.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 22),
            SizedBox(
              width: double.infinity,
              height: 50,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: () => Navigator.of(context).pop(),
                child: const Text(
                  'Start Receiving Live Orders',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final String stepLabel;
    final String nextStatus;
    final String primaryCta;
    switch (ride.status) {
      case 'pending':
        stepLabel = 'Incoming Practice Order';
        nextStatus = 'accepted';
        primaryCta = 'Accept Practice Ride';
        break;
      case 'accepted':
        stepLabel = 'Step 1 of 3 • Arrive at Pickup (Your Location)';
        nextStatus = 'arrived';
        primaryCta = 'I Have Arrived';
        break;
      case 'arrived':
        stepLabel = 'Step 2 of 3 • Pick Up Rider / Item';
        nextStatus = 'picked_up';
        primaryCta = 'Confirm Pickup';
        break;
      default:
        stepLabel = 'Step 3 of 3 • Complete Practice Drop-off';
        nextStatus = 'delivered';
        primaryCta = 'Complete Delivery';
        break;
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Prominent PRACTICE RIDE badge
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: AppColors.seseGold.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.seseGold),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.school_outlined,
                  color: AppColors.seseGold,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'PRACTICE RIDE — Readiness Check',
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        'Same-location test • No real money is deducted or credited.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (ride.isPending)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: _secondsLeft <= 10 ? cs.error : Colors.black87,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '${_secondsLeft}s',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          Text(
            stepLabel,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.person_outline, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      ride.customerName,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      'Practice (₦0 charged)',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const Divider(height: 18),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.trip_origin, size: 16, color: Colors.green.shade600),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Pickup: ${ride.pickupAddress}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.location_on, size: 16, color: cs.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Drop-off: ${ride.dropoffAddress}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.wifi_off, color: cs.onErrorContainer, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: cs.onErrorContainer,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  if (_error!.toLowerCase().contains('wallet') ||
                      _error!.toLowerCase().contains('credit'))
                    TextButton(
                      onPressed: widget.onOpenWallet,
                      child: const Text('Top Up'),
                    )
                  else
                    TextButton(
                      onPressed: _busy ? null : () => _advance(nextStatus),
                      child: const Text('Retry'),
                    ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 18),
          if (ride.isPending)
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(50),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: _busy ? null : () => _rejectOrExpire('rejected'),
                    child: const Text(
                      'Reject',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.seseGold,
                      foregroundColor: Colors.black,
                      minimumSize: const Size.fromHeight(50),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: _busy ? null : () => _advance('accepted'),
                    child: _busy
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.2,
                              color: Colors.black,
                            ),
                          )
                        : Text(
                            primaryCta,
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 15,
                            ),
                          ),
                  ),
                ),
              ],
            )
          else
            SizedBox(
              width: double.infinity,
              height: 50,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: _busy ? null : () => _advance(nextStatus),
                child: _busy
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: Colors.black,
                        ),
                      )
                    : Text(
                        primaryCta,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                        ),
                      ),
              ),
            ),
        ],
      ),
    );
  }
}
