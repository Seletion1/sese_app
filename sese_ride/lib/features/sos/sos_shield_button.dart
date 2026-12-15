import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:sese_core/sese_core.dart';
import 'emergency_safety_contacts_screen.dart';
import 'live_sos_tracking_screen.dart';

/// Persistent, high-visibility Red Shield "SOS" button with dual protection:
///   1. Press-and-Hold (2.5s) fills a circular red ring with haptics and fires SOS.
///   2. Single Tap opens a full-screen 3-second auto-trigger countdown overlay
///      with a large "Cancel — False Alarm" button.
///
/// Mirrors `SosShieldButtonView` in `seseRide/seseRide/Views/SOS/SosShieldButtonView.swift`.
class SosShieldButton extends StatefulWidget {
  final AppUser user;
  final String role; // 'customer' | 'driver'
  final bool isOnActiveTrip;
  final String? activeTripId;
  final String? activeTripDriverUid;
  final String? activeTripDriverName;
  final String? activeTripVehiclePlate;

  const SosShieldButton({
    super.key,
    required this.user,
    required this.role,
    this.isOnActiveTrip = false,
    this.activeTripId,
    this.activeTripDriverUid,
    this.activeTripDriverName,
    this.activeTripVehiclePlate,
  });

  @override
  State<SosShieldButton> createState() => _SosShieldButtonState();
}

class _SosShieldButtonState extends State<SosShieldButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _holdCtrl;
  bool _holding = false;
  bool _triggeredFromHold = false;

  @override
  void initState() {
    super.initState();
    _holdCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2500),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed && !_triggeredFromHold) {
          _triggeredFromHold = true;
          HapticFeedback.heavyImpact();
          _fireSosNow();
        }
      });
  }

  @override
  void dispose() {
    _holdCtrl.dispose();
    super.dispose();
  }

  void _onHoldStart() {
    _triggeredFromHold = false;
    setState(() => _holding = true);
    HapticFeedback.mediumImpact();
    _holdCtrl.forward(from: 0.0);
  }

  void _onHoldEnd() {
    final completed = _triggeredFromHold;
    setState(() => _holding = false);
    if (!completed) {
      _holdCtrl.reset();
    }
  }

  Future<void> _onSingleTap() async {
    if (_triggeredFromHold) return;
    HapticFeedback.mediumImpact();
    final shouldFire = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      useSafeArea: false,
      builder: (_) => const _SosCountdownOverlay(),
    );
    if (shouldFire == true && mounted) {
      await _fireSosNow();
    }
  }

  Future<void> _fireSosNow({bool isMinor = false}) async {
    try {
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
        isMinor: profile.isMinor || isMinor,
        activeTripId: widget.activeTripId,
        activeTripDriverUid: widget.activeTripDriverUid,
        activeTripDriverName: widget.activeTripDriverName,
        activeTripVehiclePlate: widget.activeTripVehiclePlate,
      );

      if (!mounted) return;
      _showSosTriggeredDialog(alert);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('SOS alert error: $e'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  void _showSosTriggeredDialog(SosAlert alert) {
    final hasContacts = alert.notifiedContacts.isNotEmpty;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.shield, color: Colors.red, size: 28),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'SOS Alert Active',
                style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              hasContacts
                  ? 'Live GPS location is now streaming every 5 seconds to SeSe Admin Hub and ${alert.notifiedContacts.length} emergency contact(s).'
                  : 'Live GPS location is now streaming every 5 seconds to SeSe Admin Hub. You have no saved emergency contacts yet.',
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: Colors.red),
                onPressed: () async {
                  final uri = Uri(scheme: 'tel', path: '112');
                  if (await canLaunchUrl(uri)) {
                    await launchUrl(uri);
                  }
                },
                icon: const Icon(Icons.call),
                label: const Text('Call Local Emergency Services (112)'),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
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
            ),
            if (!hasContacts) ...[
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: TextButton.icon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) =>
                            EmergencySafetyContactsScreen(user: widget.user),
                      ),
                    );
                  },
                  icon: const Icon(Icons.person_add_outlined),
                  label: const Text('Add Emergency Contacts'),
                ),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<UserSafetyProfile>(
      stream: SosService.instance.streamUserSafetyProfile(widget.user.uid),
      builder: (context, snap) {
        final profile = snap.data ?? const UserSafetyProfile();
        final visible = widget.isOnActiveTrip || profile.shouldShowSosOnIdleHome;
        if (!visible) return const SizedBox.shrink();

        return GestureDetector(
          onTap: _onSingleTap,
          onLongPressStart: (_) => _onHoldStart(),
          onLongPressEnd: (_) => _onHoldEnd(),
          onLongPressCancel: _onHoldEnd,
          child: SizedBox(
            width: 58,
            height: 58,
            child: Stack(
              alignment: Alignment.center,
              children: [
                if (_holding)
                  AnimatedBuilder(
                    animation: _holdCtrl,
                    builder: (_, _) => SizedBox(
                      width: 58,
                      height: 58,
                      child: CircularProgressIndicator(
                        value: _holdCtrl.value,
                        strokeWidth: 4.5,
                        color: Colors.redAccent,
                        backgroundColor: Colors.red.withValues(alpha: 0.25),
                      ),
                    ),
                  ),
                Material(
                  elevation: 6,
                  shape: const CircleBorder(),
                  color: Colors.red.shade700,
                  child: const SizedBox(
                    width: 48,
                    height: 48,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.shield, color: Colors.white, size: 18),
                        Text(
                          'SOS',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 10,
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
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_secondsLeft <= 1) {
        t.cancel();
        HapticFeedback.heavyImpact();
        Navigator.of(context).pop(true);
      } else {
        HapticFeedback.mediumImpact();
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
///   1. The current user has an active SOS ("SOS ACTIVE — Sharing Live Location" + "I'm Safe / End SOS").
///   2. A linked family member / contact has an active SOS ("EMERGENCY SOS: [Name] needs help!").
class ActiveSosTopBanner extends StatelessWidget {
  final AppUser user;

  const ActiveSosTopBanner({super.key, required this.user});

  @override
  Widget build(BuildContext context) {
    final phoneNorm = AgeVerificationRules.normalizePhone(user.phoneNumber);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 1. Sender's own active SOS
        StreamBuilder<SosAlert?>(
          stream: SosService.instance.streamMyActiveSos(user.uid),
          builder: (ctx, snap) {
            final alert = snap.data;
            if (alert == null) return const SizedBox.shrink();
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
                      const Expanded(
                        child: Text(
                          'SOS ACTIVE — Sharing Live Location',
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                            fontSize: 12.5,
                          ),
                        ),
                      ),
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
