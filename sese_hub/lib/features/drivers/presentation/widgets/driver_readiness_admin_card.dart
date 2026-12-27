import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Compact pill showing a driver's readiness state in `sese_hub` driver lists.
class DriverReadinessStatusChip extends StatelessWidget {
  final Map<String, dynamic> driverData;

  const DriverReadinessStatusChip({super.key, required this.driverData});

  @override
  Widget build(BuildContext context) {
    final state = DriverReadinessState.fromDriverMap(driverData);
    final label = state.adminStatusLabel;
    final bool isReady = state.isEffectivelyReady;
    final bool isPaused = state.readinessPaused;
    final bool isCooldown = state.isInCooldown;

    final Color bgColor;
    final Color borderColor;
    final Color fgColor;
    if (isReady) {
      bgColor = Colors.green.shade50;
      borderColor = Colors.green.shade500;
      fgColor = Colors.green.shade900;
    } else if (isPaused) {
      bgColor = Colors.blueGrey.shade50;
      borderColor = Colors.blueGrey.shade500;
      fgColor = Colors.blueGrey.shade900;
    } else if (isCooldown) {
      bgColor = Colors.orange.shade50;
      borderColor = Colors.orange.shade600;
      fgColor = Colors.orange.shade900;
    } else {
      bgColor = Colors.amber.shade50;
      borderColor = Colors.amber.shade700;
      fgColor = Colors.amber.shade900;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: borderColor),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: fgColor,
        ),
      ),
    );
  }
}

/// Detailed Driver Readiness panel inside the `sese_hub` Driver Inspector modal.
/// Shows readiness status, attempts/rejections, latest push delivery test,
/// pre-flight checkmarks, and Reset / Mark Ready (Exempt) admin actions.
class DriverReadinessAdminCard extends StatefulWidget {
  final String driverId;
  final String driverName;
  final Map<String, dynamic> driverData;

  const DriverReadinessAdminCard({
    super.key,
    required this.driverId,
    required this.driverName,
    required this.driverData,
  });

  @override
  State<DriverReadinessAdminCard> createState() =>
      _DriverReadinessAdminCardState();
}

class _DriverReadinessAdminCardState extends State<DriverReadinessAdminCard> {
  bool _busy = false;

  Future<void> _confirmAndRun({
    required String title,
    required String body,
    required String confirmLabel,
    required Future<void> Function() action,
    required String successMessage,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.seseGold,
              foregroundColor: Colors.black,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await action();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(successMessage)),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _preflightChip(String label, bool? ok) {
    final isNa = ok == null;
    final Color bg = isNa
        ? Colors.grey.withValues(alpha: 0.14)
        : (ok
            ? Colors.green.withValues(alpha: 0.12)
            : Colors.red.withValues(alpha: 0.12));
    final Color border = isNa
        ? Colors.grey.shade500
        : (ok ? Colors.green.shade600 : Colors.red.shade400);
    final Color fg = isNa
        ? Colors.grey.shade700
        : (ok ? Colors.green.shade800 : Colors.red.shade800);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            isNa
                ? Icons.remove_circle_outline
                : (ok ? Icons.check_circle : Icons.cancel),
            size: 14,
            color: fg,
          ),
          const SizedBox(width: 4),
          Text(
            isNa ? '$label (N/A)' : label,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final state = DriverReadinessState.fromDriverMap(widget.driverData);
    final preflight = state.preflight;

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(
                  Icons.verified_user_outlined,
                  size: 18,
                  color: AppColors.seseGold,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Driver Readiness Check',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                DriverReadinessStatusChip(driverData: widget.driverData),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 14,
              runSpacing: 6,
              children: [
                Text(
                  'Attempts: ${state.readinessAttempts}',
                  style: theme.textTheme.bodySmall,
                ),
                Text(
                  'Rejections/Timeouts: ${state.readinessRejections}',
                  style: theme.textTheme.bodySmall,
                ),
                if (state.readinessConsecutiveMisses > 0)
                  Text(
                    'Consecutive Misses: ${state.readinessConsecutiveMisses}',
                    style: theme.textTheme.bodySmall,
                  ),
                if (state.readinessCompletedAt != null)
                  Text(
                    'Completed: ${state.readinessCompletedAt!.toLocal().toString().substring(0, 16)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            StreamBuilder<TrainingRideModel?>(
              stream: DriverReadinessService.instance
                  .streamLatestTrainingRideForDriver(widget.driverId),
              builder: (context, rideSnap) {
                final ride = rideSnap.data;
                if (ride == null) {
                  return Text(
                    'No practice ride attempts recorded yet.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  );
                }
                final pushOk = ride.pushSent;
                return Row(
                  children: [
                    Icon(
                      pushOk ? Icons.notifications_active : Icons.notifications_off,
                      size: 15,
                      color: pushOk ? Colors.green.shade700 : Colors.orange.shade800,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        pushOk
                            ? 'Latest Practice Ride (${ride.status}): Test Push Sent'
                            : 'Latest Practice Ride (${ride.status}): Push ${ride.pushError ?? "not sent"}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                );
              },
            ),
            if (preflight != null) ...[
              const SizedBox(height: 10),
              Text(
                'Latest Pre-Flight Checks',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _preflightChip('Notifications', preflight.notificationsOk),
                  _preflightChip('Location', preflight.locationOk),
                  _preflightChip('Battery', preflight.batteryOptIgnored),
                  _preflightChip('Wallet', preflight.walletOk),
                ],
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy
                        ? null
                        : () => _confirmAndRun(
                              title: 'Reset Readiness Check?',
                              body:
                                  'This will require ${widget.driverName} to complete 1 practice ride again before receiving live customer orders.',
                              confirmLabel: 'Reset',
                              action: () => DriverReadinessService.instance
                                  .resetDriverReadiness(widget.driverId),
                              successMessage:
                                  'Readiness check reset for ${widget.driverName}.',
                            ),
                    icon: const Icon(Icons.refresh, size: 16),
                    label: const Text('Reset Readiness'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: _busy || state.isEffectivelyReady
                        ? null
                        : () => _confirmAndRun(
                              title: 'Mark Driver Ready / Exempt?',
                              body:
                                  'Immediately unblock live customer orders for ${widget.driverName} via admin override without requiring a practice ride.',
                              confirmLabel: 'Mark Ready',
                              action: () => DriverReadinessService.instance
                                  .markDriverReadinessCompleted(widget.driverId),
                              successMessage:
                                  '${widget.driverName} marked ready (admin override).',
                            ),
                    icon: const Icon(Icons.check_circle_outline, size: 16),
                    label: const Text('Mark Ready'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
