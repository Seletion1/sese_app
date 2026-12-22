import 'package:flutter/material.dart';
import 'package:sese_core/models/sos_alert.dart';

/// Compact Battery % & Network Signal badge for Live SOS Tracking and
/// SeseHub SOS Monitor. Uses only theme/semantic tokens (no hardcoded hex).
class SosTelemetryBadge extends StatelessWidget {
  final SosDeviceTelemetry? telemetry;
  final bool onDarkBanner;

  const SosTelemetryBadge({
    super.key,
    required this.telemetry,
    this.onDarkBanner = false,
  });

  @override
  Widget build(BuildContext context) {
    final t = telemetry;
    if (t == null) return const SizedBox.shrink();

    final cs = Theme.of(context).colorScheme;
    final lowBattery = t.batteryLevel >= 0 && t.batteryLevel <= 15;
    final bgColor = onDarkBanner
        ? Colors.white.withValues(alpha: 0.16)
        : (lowBattery
            ? cs.errorContainer
            : cs.surfaceContainerHighest);
    final fgColor = onDarkBanner
        ? Colors.white
        : (lowBattery ? cs.onErrorContainer : cs.onSurface);

    final batteryIcon = t.isCharging
        ? Icons.battery_charging_full
        : (t.batteryLevel < 0
            ? Icons.battery_unknown
            : (t.batteryLevel <= 15
                ? Icons.battery_alert
                : (t.batteryLevel <= 50
                    ? Icons.battery_3_bar
                    : Icons.battery_full)));

    final networkIcon = switch (t.networkType) {
      'wifi' => Icons.wifi,
      'cellular' => Icons.signal_cellular_alt,
      _ => Icons.signal_wifi_off,
    };

    final networkLabel = switch (t.networkType) {
      'wifi' => 'Wi-Fi',
      'cellular' => 'Cellular',
      _ => 'Offline',
    };

    final batteryText =
        t.batteryLevel >= 0 ? '${t.batteryLevel}%' : 'N/A';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(batteryIcon, size: 15, color: fgColor),
          const SizedBox(width: 4),
          Text(
            t.isCharging ? '$batteryText ⚡' : batteryText,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: fgColor,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            width: 1,
            height: 12,
            color: fgColor.withValues(alpha: 0.3),
          ),
          const SizedBox(width: 8),
          Icon(networkIcon, size: 15, color: fgColor),
          const SizedBox(width: 4),
          Text(
            networkLabel,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: fgColor,
            ),
          ),
        ],
      ),
    );
  }
}
