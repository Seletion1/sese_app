import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/services/safety_settings_service.dart';

enum RideCheckTriggerReason {
  unexpectedStop,
  routeDeviation,
}

/// Simple coordinate pair for RideCheck geometry calculations (keeps
/// `sese_core` decoupled from any specific map library's LatLng type).
class RideCheckPoint {
  final double lat;
  final double lng;

  const RideCheckPoint(this.lat, this.lng);
}

/// Proactive RideCheck monitor for active trips (`status == "in_progress"`).
///
/// Monitors live GPS against the active road polyline and movement speed:
/// - If stationary (`speed < 1.5 km/h`) mid-route (away from pickup & drop-off)
///   for longer than `rideCheckStopThresholdMinutes` (default 4 min), OR
/// - If deviating more than `500 meters` off the active route polyline,
/// invokes [onTrigger] once per incident (with a cooldown after the user
/// confirms "Yes, I'm Fine").
///
/// Mirrors `RideCheckMonitor` in
/// `seseRide/seseRide/Services/RideCheckMonitor.swift`.
class RideCheckMonitor {
  static const double stationarySpeedKmhThreshold = 1.5;
  static const double routeDeviationMetersThreshold = 500.0;
  static const double endpointExclusionMeters = 150.0;
  static const Duration postDismissCooldown = Duration(minutes: 6);

  final String tripId;
  final void Function(RideCheckTriggerReason reason) onTrigger;

  DateTime? _stationarySince;
  DateTime? _cooldownUntil;
  bool _promptVisible = false;

  RideCheckMonitor({
    required this.tripId,
    required this.onTrigger,
  });

  /// Feeds a live GPS update during an `in_progress` trip.
  void evaluateLocation({
    required RideCheckPoint current,
    required double speedMetersPerSecond,
    RideCheckPoint? pickup,
    RideCheckPoint? dropoff,
    List<RideCheckPoint> routePolyline = const [],
    DateTime? now,
  }) {
    if (_promptVisible) return;
    final ts = now ?? DateTime.now();
    if (_cooldownUntil != null && ts.isBefore(_cooldownUntil!)) return;

    // 1. Exclude proximity to pickup or drop-off so normal boarding/alighting
    //    never triggers a false RideCheck prompt.
    final nearPickup = pickup != null &&
        distanceMeters(current, pickup) <= endpointExclusionMeters;
    final nearDropoff = dropoff != null &&
        distanceMeters(current, dropoff) <= endpointExclusionMeters;

    if (!nearPickup && !nearDropoff) {
      // 2. Check route deviation (> 500m off active road polyline).
      // Require >= 3 vertices so a 2-point straight-line fallback never causes
      // false route-deviation alerts on winding city roads.
      if (routePolyline.length >= 3) {
        final distToRoute = minDistanceToPolylineMeters(current, routePolyline);
        if (distToRoute > routeDeviationMetersThreshold) {
          _promptVisible = true;
          _stationarySince = null;
          onTrigger(RideCheckTriggerReason.routeDeviation);
          return;
        }
      }

      // 3. Check unexpected long stop (speed < 1.5 km/h for > threshold).
      final speedKmh =
          (speedMetersPerSecond.isFinite && speedMetersPerSecond >= 0)
              ? speedMetersPerSecond * 3.6
              : 0.0;
      if (speedKmh < stationarySpeedKmhThreshold) {
        _stationarySince ??= ts;
        final thresholdMin = SafetySettingsService
            .instance.current.rideCheckStopThresholdMinutes;
        if (ts.difference(_stationarySince!).inSeconds >= thresholdMin * 60) {
          _promptVisible = true;
          _stationarySince = null;
          onTrigger(RideCheckTriggerReason.unexpectedStop);
          return;
        }
      } else {
        _stationarySince = null;
      }
    } else {
      _stationarySince = null;
    }
  }

  /// Marks the prompt dismissed ("Yes, I'm Fine"), starts a cooldown, and logs
  /// `rideCheckOk: true` to `trips/{tripId}`.
  Future<void> markUserSafe() async {
    _promptVisible = false;
    _stationarySince = null;
    _cooldownUntil = DateTime.now().add(postDismissCooldown);
    try {
      await FirebaseFirestore.instance.collection('trips').doc(tripId).update({
        'rideCheckOk': true,
        'rideCheckCheckedAt': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('[RideCheckMonitor] markUserSafe log error: $e');
    }
  }

  /// Marks the prompt closed after launching SOS.
  void markSosLaunched() {
    _promptVisible = false;
    _stationarySince = null;
    _cooldownUntil = DateTime.now().add(const Duration(minutes: 15));
  }

  /// Resets monitor state when trip ends or changes.
  void reset() {
    _promptVisible = false;
    _stationarySince = null;
    _cooldownUntil = null;
  }

  /// Haversine distance in meters between two coordinates.
  static double distanceMeters(RideCheckPoint a, RideCheckPoint b) {
    const earthRadius = 6371000.0;
    final dLat = _toRad(b.lat - a.lat);
    final dLng = _toRad(b.lng - a.lng);
    final lat1 = _toRad(a.lat);
    final lat2 = _toRad(b.lat);
    final sinDLat = math.sin(dLat / 2);
    final sinDLng = math.sin(dLng / 2);
    final h = sinDLat * sinDLat +
        math.cos(lat1) * math.cos(lat2) * sinDLng * sinDLng;
    return 2 * earthRadius * math.asin(math.sqrt(h.clamp(0.0, 1.0)));
  }

  /// Shortest distance in meters from [point] to any segment of [polyline].
  static double minDistanceToPolylineMeters(
    RideCheckPoint point,
    List<RideCheckPoint> polyline,
  ) {
    if (polyline.isEmpty) return 0.0;
    if (polyline.length == 1) return distanceMeters(point, polyline.first);

    double best = double.infinity;
    final cosLat = math.cos(_toRad(point.lat));
    const metersPerDegLat = 111320.0;
    final metersPerDegLng = 111320.0 * cosLat;

    for (var i = 0; i < polyline.length - 1; i++) {
      final a = polyline[i];
      final b = polyline[i + 1];

      final ax = (a.lng - point.lng) * metersPerDegLng;
      final ay = (a.lat - point.lat) * metersPerDegLat;
      final bx = (b.lng - point.lng) * metersPerDegLng;
      final by = (b.lat - point.lat) * metersPerDegLat;

      final dx = bx - ax;
      final dy = by - ay;
      final lenSq = dx * dx + dy * dy;
      double dist;
      if (lenSq <= 1e-6) {
        dist = math.sqrt(ax * ax + ay * ay);
      } else {
        final t = (-(ax * dx + ay * dy) / lenSq).clamp(0.0, 1.0);
        final px = ax + t * dx;
        final py = ay + t * dy;
        dist = math.sqrt(px * px + py * py);
      }
      if (dist < best) best = dist;
    }
    return best;
  }

  static double _toRad(double deg) => deg * math.pi / 180.0;
}
