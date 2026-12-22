import 'package:flutter/material.dart';
import 'package:sese_core/services/ride_check_monitor.dart';
import 'package:sese_core/theme/app_theme.dart';

/// Non-alarmist Proactive RideCheck Safety Prompt shown during an active trip
/// when an unexpected long stop or >500m route deviation is detected.
///
/// Mirrors `RideCheckPromptSheet` in
/// `seseRide/seseRide/Views/SOS/RideCheckPromptSheet.swift`.
class RideCheckPromptSheet extends StatelessWidget {
  final RideCheckTriggerReason reason;
  final VoidCallback onConfirmSafe;
  final VoidCallback onTriggerSos;

  const RideCheckPromptSheet({
    super.key,
    required this.reason,
    required this.onConfirmSafe,
    required this.onTriggerSos,
  });

  static Future<void> show({
    required BuildContext context,
    required RideCheckTriggerReason reason,
    required VoidCallback onConfirmSafe,
    required VoidCallback onTriggerSos,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isDismissible: false,
      enableDrag: false,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => RideCheckPromptSheet(
        reason: reason,
        onConfirmSafe: () {
          Navigator.of(ctx).pop();
          onConfirmSafe();
        },
        onTriggerSos: () {
          Navigator.of(ctx).pop();
          onTriggerSos();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final bodyText = reason == RideCheckTriggerReason.routeDeviation
        ? 'Everything okay? We noticed the trip moved off the expected route.'
        : 'Everything okay? We noticed an unusual stop along your route.';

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
                margin: const EdgeInsets.only(bottom: 16),
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppColors.seseGold.withValues(alpha: 0.16),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.health_and_safety_outlined,
                    color: AppColors.seseGold,
                    size: 26,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'RideCheck Safety Check-In',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              bodyText,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              onPressed: onConfirmSafe,
              icon: const Icon(Icons.check_circle_outline),
              label: const Text(
                "Yes, I'm Fine",
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            const SizedBox(height: 10),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: cs.error,
                foregroundColor: cs.onError,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              onPressed: onTriggerSos,
              icon: const Icon(Icons.shield_outlined),
              label: const Text(
                'Trigger SOS',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
