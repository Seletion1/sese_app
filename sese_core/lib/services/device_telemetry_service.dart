import 'package:battery_plus/battery_plus.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/models/sos_alert.dart';

/// Captures real-time device battery level, charging state, and network type
/// (`wifi` | `cellular` | `offline`) for `sos_alerts/{alertId}.deviceTelemetry`.
///
/// Mirrors `DeviceTelemetryService` in
/// `seseRide/seseRide/Services/DeviceTelemetryService.swift`.
class DeviceTelemetryService {
  DeviceTelemetryService._();
  static final DeviceTelemetryService instance = DeviceTelemetryService._();

  final Battery _battery = Battery();
  final Connectivity _connectivity = Connectivity();

  Future<SosDeviceTelemetry> capture() async {
    int batteryLevel = -1;
    bool isCharging = false;
    String networkType = 'offline';

    try {
      final level = await _battery.batteryLevel;
      if (level >= 0 && level <= 100) {
        batteryLevel = level;
      }
    } catch (e) {
      debugPrint('[DeviceTelemetryService] batteryLevel error: $e');
    }

    try {
      final state = await _battery.batteryState;
      isCharging =
          state == BatteryState.charging || state == BatteryState.full;
    } catch (e) {
      debugPrint('[DeviceTelemetryService] batteryState error: $e');
    }

    try {
      final results = await _connectivity.checkConnectivity();
      if (results.contains(ConnectivityResult.wifi) ||
          results.contains(ConnectivityResult.ethernet)) {
        networkType = 'wifi';
      } else if (results.contains(ConnectivityResult.mobile) ||
          results.contains(ConnectivityResult.vpn)) {
        networkType = 'cellular';
      } else {
        networkType = 'offline';
      }
    } catch (e) {
      debugPrint('[DeviceTelemetryService] connectivity error: $e');
    }

    return SosDeviceTelemetry(
      batteryLevel: batteryLevel,
      isCharging: isCharging,
      networkType: networkType,
      lastSeenAt: DateTime.now(),
    );
  }
}
