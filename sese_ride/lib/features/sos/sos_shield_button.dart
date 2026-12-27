import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:sese_core/sese_core.dart';
import 'emergency_safety_contacts_screen.dart';
import 'live_sos_tracking_screen.dart';
import 'sos_button_layout_controller.dart';

/// Persistent, pocket-proof Red Shield "SOS" button with dual activation:
///   - Single Tap: Shows a 2.5s floating hint ("Hold SOS for 2.5s or tap 3 times quickly for Emergency")
///     with an optional button to open Emergency Contacts & Safety. Never triggers SOS.
///   - Method A — Press-and-Hold (2.5s): Draws a circular progress ring with light haptic ticks
///     every 0.5s; lifting early cancels cleanly; completing 2.5s triggers strong silent vibration
///     and opens the 3-second Emergency Countdown Overlay (`Cancel — False Alarm` to abort).
///   - Method B — Rapid Triple-Tap (3 taps within 1.5s): Triggers strong silent vibration and
///     opens the same 3-second Emergency Countdown Overlay.
///   - Active SOS State: Shows a pulsing glow + "LIVE" badge; tapping/holding NEVER duplicates
///     an SOS alert and instead reopens the existing "SOS Alert Active" sheet.
///
/// 1-to-1 parity with `SosShieldButtonView` in `seseRide/seseRide/Views/SOS/SosShieldButtonView.swift`.
class SosShieldButton extends StatefulWidget {
  final AppUser user;
  final String role; // 'customer' | 'driver'
  final bool isOnActiveTrip;
  final String? activeTripId;
  final String? activeTripDriverUid;
  final String? activeTripDriverName;
  final String? activeTripVehiclePlate;
  final bool enableDrag;
  final bool showHintOnRight;
  final ValueChanged<Offset>? onDragDelta;
  final VoidCallback? onDragEnd;
  final GlobalKey<NavigatorState>? navigatorKey;

  const SosShieldButton({
    super.key,
    required this.user,
    required this.role,
    this.isOnActiveTrip = false,
    this.activeTripId,
    this.activeTripDriverUid,
    this.activeTripDriverName,
    this.activeTripVehiclePlate,
    this.enableDrag = false,
    this.showHintOnRight = false,
    this.onDragDelta,
    this.onDragEnd,
    this.navigatorKey,
  });

  @override
  State<SosShieldButton> createState() => _SosShieldButtonState();
}

class _SosShieldButtonState extends State<SosShieldButton>
    with TickerProviderStateMixin {
  static const _nativeWakeChannel =
      MethodChannel('com.sesetech.sese_ride/driver_wake');

  late final AnimationController _holdCtrl;
  late final AnimationController _pulseCtrl;
  Timer? _holdHapticTimer;
  Timer? _hintTimer;
  final List<DateTime> _recentTaps = [];

  bool _holding = false;
  bool _triggeredFromHold = false;
  bool _showHint = false;
  bool _isCountdownOpen = false;
  bool _isFiring = false;
  Offset? _pointerDownGlobal;
  bool _isDragging = false;
  bool _suppressNextTap = false;

  @override
  void initState() {
    super.initState();
    _holdCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2500),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed && !_triggeredFromHold) {
          _triggeredFromHold = true;
          _holdHapticTimer?.cancel();
          _holdHapticTimer = null;
          if (mounted) {
            setState(() => _holding = false);
          }
          _holdCtrl.reset();
          unawaited(_openSosCountdownOverlay());
        }
      });

    _pulseCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _holdHapticTimer?.cancel();
    _hintTimer?.cancel();
    _holdCtrl.dispose();
    _pulseCtrl.dispose();
    super.dispose();
  }

  void _onHoldStart(SosAlert? activeSos) {
    if (activeSos != null) {
      // Already active — never duplicate; reopen active sheet instead.
      _showSosActiveSheet(activeSos);
      return;
    }
    _triggeredFromHold = false;
    _dismissHint();
    setState(() => _holding = true);
    HapticFeedback.lightImpact();
    _holdCtrl.forward(from: 0.0);

    _holdHapticTimer?.cancel();
    _holdHapticTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_holding && !_triggeredFromHold) {
        HapticFeedback.lightImpact();
      }
    });
  }

  void _onHoldEnd() {
    final completed = _triggeredFromHold;
    _holdHapticTimer?.cancel();
    _holdHapticTimer = null;
    if (mounted) setState(() => _holding = false);
    if (!completed) {
      _holdCtrl.reset();
    }
  }

  Future<void> _onTap(SosAlert? activeSos) async {
    if (_suppressNextTap) {
      _suppressNextTap = false;
      return;
    }
    if (_triggeredFromHold) {
      _triggeredFromHold = false;
      return;
    }

    // If SOS is already active, tapping simply reopens the existing active sheet.
    if (activeSos != null) {
      HapticFeedback.lightImpact();
      _showSosActiveSheet(activeSos);
      return;
    }

    final now = DateTime.now();
    _recentTaps.removeWhere(
      (t) => now.difference(t) > const Duration(milliseconds: 1500),
    );
    _recentTaps.add(now);

    if (_recentTaps.length >= 3) {
      _recentTaps.clear();
      _dismissHint();
      await _openSosCountdownOverlay();
      return;
    }

    // Single/double tap — accidental brush protection: show brief 2.5s hint only.
    HapticFeedback.selectionClick();
    _showHintBriefly();
  }

  static Future<void> _triggerSilentVibration({int durationMs = 420}) async {
    try {
      await _nativeWakeChannel.invokeMethod<bool>(
        'vibrate',
        {'durationMs': durationMs},
      );
    } catch (_) {}
    await HapticFeedback.vibrate();
    await HapticFeedback.heavyImpact();
  }

  BuildContext get _navContext =>
      widget.navigatorKey?.currentContext ?? context;

  Future<void> _openSosCountdownOverlay() async {
    if (!mounted || _isCountdownOpen || _isFiring) return;
    _isCountdownOpen = true;
    try {
      // Strong silent vibration fires immediately when 2.5s/triple-tap completes,
      // before the 3-2-1 countdown overlay starts counting.
      await _triggerSilentVibration(durationMs: 420);
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (!mounted) return;
      final shouldFire = await showDialog<bool>(
        context: _navContext,
        barrierDismissible: false,
        useSafeArea: false,
        builder: (_) => const _SosCountdownOverlay(),
      );
      if (shouldFire == true && mounted) {
        await _fireSosNow();
      }
    } finally {
      _isCountdownOpen = false;
      _triggeredFromHold = false;
    }
  }

  void _showHintBriefly() {
    _hintTimer?.cancel();
    if (mounted) setState(() => _showHint = true);
    _hintTimer = Timer(const Duration(milliseconds: 2500), () {
      if (mounted) setState(() => _showHint = false);
    });
  }

  void _dismissHint() {
    _hintTimer?.cancel();
    if (_showHint && mounted) setState(() => _showHint = false);
  }

  Future<void> _fireSosNow() async {
    if (_isFiring) return;
    _isFiring = true;
    try {
      // Guard against duplicates if an active alert already exists
      final existing = await SosService.instance
          .streamMyActiveSos(widget.user.uid)
          .first
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
      if (existing != null) {
        if (mounted) _showSosActiveSheet(existing);
        return;
      }

      final profile = await SosService.instance
          .streamUserSafetyProfile(widget.user.uid)
          .first
          .timeout(const Duration(seconds: 2),
              onTimeout: () => const UserSafetyProfile());

      final alert = await SosService.instance.triggerSos(
        uid: widget.user.uid,
        name: widget.user.fullName,
        phone: widget.user.phoneNumber,
        role: widget.role,
        isMinor: profile.isMinor,
        activeTripId: widget.activeTripId,
        activeTripDriverUid: widget.activeTripDriverUid,
        activeTripDriverName: widget.activeTripDriverName,
        activeTripVehiclePlate: widget.activeTripVehiclePlate,
      );

      if (!mounted) return;
      _showSosActiveSheet(alert);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(_navContext)?.showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      _isFiring = false;
    }
  }

  void _showSosActiveSheet(SosAlert alert) {
    final hasContacts = alert.notifiedContacts.isNotEmpty;
    showModalBottomSheet<void>(
      context: _navContext,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return Container(
          decoration: BoxDecoration(
            color: theme.scaffoldBackgroundColor,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          ),
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.2),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const Row(
                  children: [
                    Icon(Icons.shield, color: Colors.red, size: 28),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'SOS Alert Active',
                        style: TextStyle(
                          color: Colors.red,
                          fontSize: 20,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  hasContacts
                      ? 'Live GPS location is streaming every 5 seconds to SeSe Admin Hub and ${alert.notifiedContacts.length} emergency contact(s).'
                      : 'Live GPS location is streaming every 5 seconds to SeSe Admin Hub. You have no saved emergency contacts yet.',
                  style: theme.textTheme.bodyMedium,
                ),
                const SizedBox(height: 16),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.red,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: () async {
                    final uri = Uri(scheme: 'tel', path: '112');
                    if (await canLaunchUrl(uri)) {
                      await launchUrl(uri);
                    }
                  },
                  icon: const Icon(Icons.call),
                  label: const Text('Call Local Emergency Services (112)'),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 13),
                  ),
                  onPressed: () {
                    SharePlus.instance.share(
                      ShareParams(
                        text:
                            'EMERGENCY SOS from ${alert.triggeredByName}! Track my live location on SeSe Ride: ${alert.shareTrackingUrl}',
                      ),
                    );
                  },
                  icon: const Icon(Icons.share_location),
                  label: const Text('Share Live Link via SMS / WhatsApp'),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 13),
                  ),
                  onPressed: () {
                    Navigator.pop(ctx);
                    Navigator.of(_navContext).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            EmergencySafetyContactsScreen(user: widget.user),
                      ),
                    );
                  },
                  icon: const Icon(Icons.person_add_outlined),
                  label: Text(hasContacts
                      ? 'Manage Emergency Contacts'
                      : 'Add Emergency Contacts'),
                ),
                const SizedBox(height: 12),
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.green.withValues(alpha: 0.16),
                    foregroundColor: Colors.green.shade800,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: () async {
                    Navigator.pop(ctx);
                    await SosService.instance.resolveSos(
                      alertId: alert.alertId,
                      resolvedByUid: widget.user.uid,
                    );
                  },
                  icon: const Icon(Icons.check_circle_outline),
                  label: const Text(
                    "I'm Safe / End SOS",
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: SosButtonLayoutController.instance,
      builder: (context, _) {
        final layout = SosButtonLayoutController.instance;
        final btnSize = layout.buttonSize;
        final hitSize = btnSize + 12.0;
        final scale = layout.scaleFactor;
        final canDrag = widget.enableDrag && !layout.isPositionLocked;

        return StreamBuilder<UserSafetyProfile>(
          stream: SosService.instance.streamUserSafetyProfile(widget.user.uid),
          builder: (context, profileSnap) {
            final profile = profileSnap.data ?? const UserSafetyProfile();
            return StreamBuilder<SosAlert?>(
              stream: SosService.instance.streamMyActiveSos(widget.user.uid),
              builder: (context, activeSnap) {
                final activeSos = activeSnap.data;
                final isActive = activeSos != null;
                final visible = isActive ||
                    widget.isOnActiveTrip ||
                    profile.shouldShowSosOnIdleHome;
                if (!visible) return const SizedBox.shrink();

                final hintWidget = (_showHint && !isActive)
                    ? Material(
                        type: MaterialType.transparency,
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 230),
                          margin: widget.showHintOnRight
                              ? const EdgeInsets.only(left: 8)
                              : const EdgeInsets.only(right: 8),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 9),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.88),
                            borderRadius: BorderRadius.circular(12),
                            boxShadow: const [
                              BoxShadow(
                                color: Colors.black26,
                                blurRadius: 8,
                                offset: Offset(0, 3),
                              ),
                            ],
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Text(
                                'Hold SOS for 2.5s or tap 3 times quickly for Emergency',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                              const SizedBox(height: 6),
                              GestureDetector(
                                onTap: () {
                                  _dismissHint();
                                  Navigator.of(_navContext).push(
                                    MaterialPageRoute(
                                      builder: (_) =>
                                          EmergencySafetyContactsScreen(
                                              user: widget.user),
                                    ),
                                  );
                                },
                                child: const Text(
                                  'Emergency Contacts & Safety →',
                                  style: TextStyle(
                                    color: AppColors.seseGold,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.bold,
                                    decoration: TextDecoration.none,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : null;

                final buttonWidget = Listener(
                  onPointerDown: (e) {
                    _pointerDownGlobal = e.position;
                    _isDragging = false;
                  },
                  onPointerMove: (e) {
                    if (!canDrag || _pointerDownGlobal == null) return;
                    if (!_isDragging &&
                        (e.position - _pointerDownGlobal!).distance > 10.0) {
                      _isDragging = true;
                      _suppressNextTap = true;
                      _onHoldEnd();
                      _dismissHint();
                    }
                  },
                  onPointerUp: (_) {
                    _pointerDownGlobal = null;
                    if (_isDragging) {
                      _isDragging = false;
                      widget.onDragEnd?.call();
                    }
                  },
                  onPointerCancel: (_) {
                    _pointerDownGlobal = null;
                    if (_isDragging) {
                      _isDragging = false;
                      widget.onDragEnd?.call();
                    }
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _onTap(activeSos),
                    onLongPressStart: (_) {
                      if (!_isDragging) _onHoldStart(activeSos);
                    },
                    onLongPressEnd: (_) => _onHoldEnd(),
                    onLongPressCancel: _onHoldEnd,
                    onPanStart: canDrag
                        ? (_) {
                            _isDragging = true;
                            _suppressNextTap = true;
                            _onHoldEnd();
                            _dismissHint();
                          }
                        : null,
                    onPanUpdate: canDrag
                        ? (details) => widget.onDragDelta?.call(details.delta)
                        : null,
                    onPanEnd: canDrag
                        ? (_) {
                            _isDragging = false;
                            widget.onDragEnd?.call();
                          }
                        : null,
                    child: SizedBox(
                      width: hitSize,
                      height: hitSize,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          if (isActive)
                            AnimatedBuilder(
                              animation: _pulseCtrl,
                              builder: (_, _) => Container(
                                width: btnSize + (_pulseCtrl.value * 10),
                                height: btnSize + (_pulseCtrl.value * 10),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: Colors.red.withValues(
                                    alpha: 0.42 *
                                        (1.0 - _pulseCtrl.value * 0.6),
                                  ),
                                ),
                              ),
                            ),
                          if (_holding && !isActive)
                            AnimatedBuilder(
                              animation: _holdCtrl,
                              builder: (_, _) => SizedBox(
                                width: btnSize + 10.0,
                                height: btnSize + 10.0,
                                child: CircularProgressIndicator(
                                  value: _holdCtrl.value,
                                  strokeWidth: 4.5,
                                  color: Colors.redAccent,
                                  backgroundColor:
                                      Colors.red.withValues(alpha: 0.25),
                                ),
                              ),
                            ),
                          Material(
                            elevation: 6,
                            shape: const CircleBorder(),
                            color: isActive
                                ? Colors.red.shade800
                                : Colors.red.shade700,
                            child: SizedBox(
                              width: btnSize,
                              height: btnSize,
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    isActive
                                        ? Icons.sensors
                                        : Icons.shield,
                                    color: Colors.white,
                                    size: (18.0 * scale).clamp(14.0, 28.0),
                                  ),
                                  Text(
                                    isActive ? 'LIVE' : 'SOS',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize:
                                          (9.5 * scale).clamp(8.0, 14.0),
                                      fontWeight: FontWeight.w900,
                                      letterSpacing: 0.5,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );

                return Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: widget.showHintOnRight
                      ? [buttonWidget, ?hintWidget]
                      : [?hintWidget, buttonWidget],
                );
              },
            );
          },
        );
      },
    );
  }
}

/// Safe-area-clamped, draggable, resizable floating SOS button overlay for
/// Customer and Driver home / active trip screens.
///
/// Restores normalized `(x, y)` coordinates from [SosButtonLayoutController]
/// and clamps within visible safe bounds so the button can never be lost
/// off-screen or behind top/bottom system chrome.
class DraggableSosShieldOverlay extends StatefulWidget {
  final AppUser user;
  final String role;
  final bool isOnActiveTrip;
  final double defaultTopOffset;
  final double defaultRightOffset;
  final String? activeTripId;
  final String? activeTripDriverUid;
  final String? activeTripDriverName;
  final String? activeTripVehiclePlate;
  final GlobalKey<NavigatorState>? navigatorKey;

  const DraggableSosShieldOverlay({
    super.key,
    required this.user,
    required this.role,
    this.isOnActiveTrip = false,
    required this.defaultTopOffset,
    this.defaultRightOffset = 14.0,
    this.activeTripId,
    this.activeTripDriverUid,
    this.activeTripDriverName,
    this.activeTripVehiclePlate,
    this.navigatorKey,
  });

  @override
  State<DraggableSosShieldOverlay> createState() =>
      _DraggableSosShieldOverlayState();
}

class _DraggableSosShieldOverlayState extends State<DraggableSosShieldOverlay> {
  Offset? _liveDragPos;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth;
        final maxH = constraints.maxHeight;
        if (!maxW.isFinite || !maxH.isFinite || maxW <= 0 || maxH <= 0) {
          return const SizedBox.shrink();
        }

        final safePad = MediaQuery.paddingOf(context);
        return ListenableBuilder(
          listenable: SosButtonLayoutController.instance,
          builder: (context, _) {
            final layout = SosButtonLayoutController.instance;
            if (layout.isSuppressedForPermissionsBoard) {
              return const SizedBox.shrink();
            }
            final hitSize = layout.buttonSize + 12.0;

            const double minX = 10.0;
            final double maxX = (maxW - hitSize - 10.0).clamp(minX, maxW);
            final double minY = safePad.top + 8.0;
            final double maxY =
                (maxH - safePad.bottom - hitSize - 14.0).clamp(minY, maxH);

            double resolvedLeft;
            double resolvedTop;

            if (_liveDragPos != null) {
              resolvedLeft = _liveDragPos!.dx.clamp(minX, maxX);
              resolvedTop = _liveDragPos!.dy.clamp(minY, maxY);
            } else if (layout.hasCustomPosition) {
              resolvedLeft =
                  (minX + layout.normalizedX! * (maxX - minX)).clamp(minX, maxX);
              resolvedTop =
                  (minY + layout.normalizedY! * (maxY - minY)).clamp(minY, maxY);
            } else {
              resolvedLeft =
                  (maxW - hitSize - widget.defaultRightOffset).clamp(minX, maxX);
              resolvedTop = widget.defaultTopOffset.clamp(minY, maxY);
            }

            final showHintOnRight = (resolvedLeft + hitSize / 2.0) < (maxW / 2.0);

            return Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  left: showHintOnRight ? resolvedLeft : null,
                  right: showHintOnRight
                      ? null
                      : (maxW - resolvedLeft - hitSize).clamp(0.0, maxW),
                  top: resolvedTop,
                  child: SosShieldButton(
                    user: widget.user,
                    role: widget.role,
                    isOnActiveTrip: widget.isOnActiveTrip,
                    activeTripId: widget.activeTripId,
                    activeTripDriverUid: widget.activeTripDriverUid,
                    activeTripDriverName: widget.activeTripDriverName,
                    activeTripVehiclePlate: widget.activeTripVehiclePlate,
                    enableDrag: true,
                    showHintOnRight: showHintOnRight,
                    navigatorKey: widget.navigatorKey,
                    onDragDelta: (delta) {
                      final base =
                          _liveDragPos ?? Offset(resolvedLeft, resolvedTop);
                      setState(() {
                        _liveDragPos = Offset(
                          (base.dx + delta.dx).clamp(minX, maxX),
                          (base.dy + delta.dy).clamp(minY, maxY),
                        );
                      });
                    },
                    onDragEnd: () {
                      final pos = _liveDragPos;
                      if (pos != null) {
                        final spanX = (maxX - minX).abs();
                        final spanY = (maxY - minY).abs();
                        final normX =
                            spanX > 1.0 ? ((pos.dx - minX) / spanX) : 1.0;
                        final normY =
                            spanY > 1.0 ? ((pos.dy - minY) / spanY) : 0.0;
                        unawaited(
                          layout.setNormalizedPosition(normX, normY),
                        );
                      }
                      setState(() => _liveDragPos = null);
                    },
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

/// App-root global SOS shield overlay mounted inside `MaterialApp.builder`.
///
/// Renders the draggable, resizable, lockable SOS button across EVERY tab and
/// pushed route (`Home`, `Trips`, `Menu`, `Settings`, `LiveTripScreen`, etc.),
/// while staying hidden on Login/Onboarding (no bound shell user), Permissions
/// Required, and Emergency & Safety Contacts (`isSuppressed == true`).
class GlobalSosShieldOverlay extends StatelessWidget {
  final GlobalKey<NavigatorState>? navigatorKey;

  const GlobalSosShieldOverlay({super.key, this.navigatorKey});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        SosButtonLayoutController.instance,
        TurnByTurnNavigationEngine.instance,
      ]),
      builder: (context, _) {
        final layout = SosButtonLayoutController.instance;
        final user = layout.activeUser;
        if (user == null || layout.isSuppressed) {
          return const SizedBox.shrink();
        }
        final navBannerVisible =
            layout.activeRole == 'driver' &&
            TurnByTurnNavigationEngine.instance.isNavigating;
        final onActiveTrip = layout.isOnActiveTrip || navBannerVisible;
        final topPad = MediaQuery.paddingOf(context).top;
        final defaultTopOffset =
            navBannerVisible ? topPad + 162.0 : topPad + 64.0;

        return DraggableSosShieldOverlay(
          user: user,
          role: layout.activeRole,
          isOnActiveTrip: onActiveTrip,
          defaultTopOffset: defaultTopOffset,
          activeTripId: layout.activeTripId,
          activeTripDriverUid: layout.activeTripDriverUid,
          activeTripDriverName: layout.activeTripDriverName,
          activeTripVehiclePlate: layout.activeTripVehiclePlate,
          navigatorKey: navigatorKey,
        );
      },
    );
  }
}

class _SosCountdownOverlay extends StatefulWidget {
  const _SosCountdownOverlay();

  @override
  State<_SosCountdownOverlay> createState() => _SosCountdownOverlayState();
}

class _SosCountdownOverlayState extends State<_SosCountdownOverlay> {
  int _secondsLeft = 3;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    // Leading silent vibration already played right before countdown appeared;
    // pulse cleanly on each countdown tick (2, 1, and final dispatch).
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_secondsLeft <= 1) {
        t.cancel();
        unawaited(_SosShieldButtonState._triggerSilentVibration(durationMs: 260));
        Navigator.of(context).pop(true);
      } else {
        unawaited(_SosShieldButtonState._triggerSilentVibration(durationMs: 200));
        setState(() => _secondsLeft--);
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.red.shade900.withValues(alpha: 0.96),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.warning_amber_rounded,
                  color: Colors.white, size: 72),
              const SizedBox(height: 18),
              const Text(
                'EMERGENCY SOS',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 28,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 1.5,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Sending Live Location & SOS Alert in $_secondsLeft...',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 30),
              Container(
                width: 110,
                height: 110,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 5),
                ),
                child: Text(
                  '$_secondsLeft',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 52,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              const SizedBox(height: 44),
              SizedBox(
                width: double.infinity,
                height: 58,
                child: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.red.shade900,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                  onPressed: () {
                    _timer?.cancel();
                    Navigator.of(context).pop(false);
                  },
                  child: const Text(
                    'Cancel — False Alarm',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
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

/// Persistent top banner displayed whenever:
///   1. The current user has an active SOS ("SOS ACTIVE — Sharing Live Location"
///      + "Hide / Discreet Mode" toggle + "I'm Safe / End SOS").
///   2. A linked family member / contact has an active SOS ("EMERGENCY SOS: [Name] needs help!").
class ActiveSosTopBanner extends StatefulWidget {
  final AppUser user;

  const ActiveSosTopBanner({super.key, required this.user});

  @override
  State<ActiveSosTopBanner> createState() => _ActiveSosTopBannerState();
}

class _ActiveSosTopBannerState extends State<ActiveSosTopBanner> {
  bool _discreetMode = false;

  @override
  Widget build(BuildContext context) {
    final user = widget.user;
    final phoneNorm = AgeVerificationRules.normalizePhone(user.phoneNumber);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 1. Sender's own active SOS (supports Hide / Discreet Mode)
        StreamBuilder<SosAlert?>(
          stream: SosService.instance.streamMyActiveSos(user.uid),
          builder: (ctx, snap) {
            final alert = snap.data;
            if (alert == null) {
              if (_discreetMode) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) setState(() => _discreetMode = false);
                });
              }
              return const SizedBox.shrink();
            }

            if (_discreetMode) {
              // Minimal subtle status dot; live GPS + ambient audio continue in background.
              return SafeArea(
                bottom: false,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: Padding(
                    padding: const EdgeInsets.only(right: 14, top: 4, bottom: 2),
                    child: GestureDetector(
                      onTap: () => setState(() => _discreetMode = false),
                      child: Tooltip(
                        message: 'SOS active in discreet mode — tap to expand',
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: Theme.of(ctx)
                                .colorScheme
                                .surfaceContainerHighest
                                .withValues(alpha: 0.78),
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: Theme.of(ctx).colorScheme.error,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 5),
                              Icon(
                                Icons.visibility_outlined,
                                size: 13,
                                color: Theme.of(ctx)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }

            return Material(
              color: Colors.red.shade800,
              child: SafeArea(
                bottom: false,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      const Icon(Icons.shield, color: Colors.white, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text(
                              'SOS ACTIVE — Sharing Live Location',
                              style: TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5,
                              ),
                            ),
                            if (alert.isRecordingAudio)
                              const Text(
                                'Recording ambient audio silently',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11,
                                ),
                              ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Hide / Discreet Mode',
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        onPressed: () => setState(() => _discreetMode = true),
                        icon: const Icon(
                          Icons.visibility_off_outlined,
                          color: Colors.white,
                          size: 18,
                        ),
                      ),
                      const SizedBox(width: 4),
                      TextButton(
                        style: TextButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Colors.red.shade900,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: () async {
                          await SosService.instance.resolveSos(
                            alertId: alert.alertId,
                            resolvedByUid: user.uid,
                          );
                        },
                        child: const Text(
                          "I'm Safe / End SOS",
                          style: TextStyle(
                              fontSize: 11.5, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
        // 2. Incoming SOS from family/contact
        StreamBuilder<List<SosAlert>>(
          stream: SosService.instance.streamIncomingActiveSos(
            uid: user.uid,
            phoneNormalized: phoneNorm,
          ),
          builder: (ctx, snap) {
            final alerts = snap.data ?? const <SosAlert>[];
            if (alerts.isEmpty) return const SizedBox.shrink();
            final first = alerts.first;
            return Material(
              color: Colors.red.shade900,
              child: InkWell(
                onTap: () => Navigator.of(ctx).push(
                  MaterialPageRoute(
                    builder: (_) => LiveSosTrackingScreen(
                      alertId: first.alertId,
                      viewerUid: user.uid,
                    ),
                  ),
                ),
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                    child: Row(
                      children: [
                        const Icon(Icons.warning_amber_rounded,
                            color: Colors.amber, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'EMERGENCY SOS: ${first.triggeredByName} needs help! Tap to view live location.',
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        const Icon(Icons.chevron_right, color: Colors.white),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}
