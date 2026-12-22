import 'dart:async';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sese_core/sese_core.dart';

/// Invisible lifecycle widget that runs [RideCheckMonitor] during any active
/// trip (`isInProgress == true`) on both Customer and Driver screens.
///
/// Subscribes to live GPS and runs a 15-second stationary heartbeat so an
/// unexpected stop (> `rideCheckStopThresholdMinutes`) is detected even when
/// the device stops emitting distance-filtered location updates, as well as
/// route deviations > 500 meters off [routePolyline].
class RideCheckTripWatcher extends StatefulWidget {
  final String tripId;
  final bool isInProgress;
  final String userUid;
  final String userName;
  final String userPhone;
  final String role; // 'customer' | 'driver'
  final RideCheckPoint? pickup;
  final RideCheckPoint? dropoff;
  final List<RideCheckPoint> routePolyline;
  final String? activeTripDriverUid;
  final String? activeTripDriverName;
  final String? activeTripVehiclePlate;

  const RideCheckTripWatcher({
    super.key,
    required this.tripId,
    required this.isInProgress,
    required this.userUid,
    required this.userName,
    required this.userPhone,
    required this.role,
    this.pickup,
    this.dropoff,
    this.routePolyline = const [],
    this.activeTripDriverUid,
    this.activeTripDriverName,
    this.activeTripVehiclePlate,
  });

  @override
  State<RideCheckTripWatcher> createState() => _RideCheckTripWatcherState();
}

class _RideCheckTripWatcherState extends State<RideCheckTripWatcher> {
  RideCheckMonitor? _monitor;
  StreamSubscription<Position>? _posSub;
  Timer? _heartbeatTimer;
  RideCheckPoint? _lastPoint;
  double _lastSpeedMps = 0.0;

  @override
  void initState() {
    super.initState();
    unawaited(SafetySettingsService.instance.fetchSettings());
    if (widget.isInProgress) {
      _startMonitoring();
    }
  }

  @override
  void didUpdateWidget(covariant RideCheckTripWatcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tripId != widget.tripId ||
        oldWidget.isInProgress != widget.isInProgress) {
      _stopMonitoring();
      if (widget.isInProgress) {
        _startMonitoring();
      }
    }
  }

  @override
  void dispose() {
    _stopMonitoring();
    super.dispose();
  }

  void _startMonitoring() {
    if (widget.tripId.isEmpty) return;
    _monitor = RideCheckMonitor(
      tripId: widget.tripId,
      onTrigger: _handleRideCheckTrigger,
    );

    try {
      _posSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 5,
        ),
      ).listen(
        (pos) {
          _lastPoint = RideCheckPoint(pos.latitude, pos.longitude);
          _lastSpeedMps =
              pos.speed.isFinite && pos.speed >= 0 ? pos.speed : 0.0;
          _evaluate();
        },
        onError: (_) {},
      );
    } catch (_) {}

    // Periodic heartbeat so a completely stationary vehicle still hits the
    // stop threshold even without new distance-filtered GPS callbacks.
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 15), (_) async {
      if (_lastPoint == null) {
        try {
          final last = await Geolocator.getLastKnownPosition();
          if (last != null) {
            _lastPoint = RideCheckPoint(last.latitude, last.longitude);
            _lastSpeedMps =
                last.speed.isFinite && last.speed >= 0 ? last.speed : 0.0;
          }
        } catch (_) {}
      }
      _evaluate();
    });
  }

  void _stopMonitoring() {
    _posSub?.cancel();
    _posSub = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _monitor?.reset();
    _monitor = null;
    _lastPoint = null;
    _lastSpeedMps = 0.0;
  }

  void _evaluate() {
    final pt = _lastPoint;
    final monitor = _monitor;
    if (pt == null || monitor == null || !widget.isInProgress) return;
    monitor.evaluateLocation(
      current: pt,
      speedMetersPerSecond: _lastSpeedMps,
      pickup: widget.pickup,
      dropoff: widget.dropoff,
      routePolyline: widget.routePolyline,
    );
  }

  void _handleRideCheckTrigger(RideCheckTriggerReason reason) {
    if (!mounted) return;
    unawaited(
      RideCheckPromptSheet.show(
        context: context,
        reason: reason,
        onConfirmSafe: () {
          unawaited(_monitor?.markUserSafe());
        },
        onTriggerSos: () {
          _monitor?.markSosLaunched();
          unawaited(_launchSos());
        },
      ),
    );
  }

  Future<void> _launchSos() async {
    if (widget.userUid.isEmpty) return;
    try {
      final existing = await SosService.instance
          .streamMyActiveSos(widget.userUid)
          .first
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
      if (existing != null) return;

      final profile = await SosService.instance
          .streamUserSafetyProfile(widget.userUid)
          .first
          .timeout(
            const Duration(seconds: 2),
            onTimeout: () => const UserSafetyProfile(),
          );

      await SosService.instance.triggerSos(
        uid: widget.userUid,
        name: widget.userName,
        phone: widget.userPhone,
        role: widget.role,
        isMinor: profile.isMinor,
        activeTripId: widget.tripId,
        activeTripDriverUid: widget.activeTripDriverUid,
        activeTripDriverName: widget.activeTripDriverName,
        activeTripVehiclePlate: widget.activeTripVehiclePlate,
      );
    } catch (e) {
      debugPrint('[RideCheckTripWatcher] SOS launch error: $e');
    }
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
