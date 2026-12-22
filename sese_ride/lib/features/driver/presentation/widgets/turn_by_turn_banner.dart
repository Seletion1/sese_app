import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Top Turn-by-Turn Instruction Banner + "Then [Next Maneuver]" sub-pill
/// styled strictly with our existing `AppColors.seseGold` and light/dark theme tokens.
/// 1-to-1 Flutter parity with `seseRide/seseRide/Views/Driver/TurnByTurnBannerView.swift`.
class TurnByTurnBanner extends StatelessWidget {
  const TurnByTurnBanner({super.key});

  static IconData iconForManeuver(String maneuver) {
    switch (maneuver.toLowerCase()) {
      case 'turn-left':
        return Icons.turn_left_rounded;
      case 'turn-right':
        return Icons.turn_right_rounded;
      case 'turn-slight-left':
        return Icons.turn_slight_left_rounded;
      case 'turn-slight-right':
        return Icons.turn_slight_right_rounded;
      case 'uturn-left':
      case 'uturn-right':
        return Icons.u_turn_left_rounded;
      case 'roundabout':
        return Icons.roundabout_right_rounded;
      case 'merge':
        return Icons.merge_rounded;
      case 'arrive':
        return Icons.flag_rounded;
      default:
        return Icons.straight_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return ListenableBuilder(
      listenable: TurnByTurnNavigationEngine.instance,
      builder: (context, _) {
        final engine = TurnByTurnNavigationEngine.instance;
        final step = engine.currentStep;
        if (step == null) {
          if (!engine.isFetchingRoute) return const SizedBox.shrink();
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: AppColors.seseGold.withValues(alpha: 0.45),
                width: 1.2,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.2),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: AppColors.seseGold,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(
                    Icons.navigation_rounded,
                    color: Colors.black,
                    size: 22,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        'In-App Navigation',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: AppColors.seseGold,
                        ),
                      ),
                      Text(
                        'Calculating road route...',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                          color: cs.onSurface,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.seseGold,
                  ),
                ),
              ],
            ),
          );
        }
        final next = engine.nextStep;

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Primary Turn-by-Turn Instruction Card
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: cs.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: AppColors.seseGold.withValues(alpha: 0.45),
                  width: 1.2,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.2),
                    blurRadius: 10,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Row(
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: AppColors.seseGold,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(
                      iconForManeuver(step.maneuverType),
                      color: Colors.black,
                      size: 28,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'In ${TurnByTurnNavigationEngine.formatDistance(engine.distanceToNextManeuverMeters)}',
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                            color: AppColors.seseGold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          step.instruction,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            // Secondary "Then [Next Maneuver]" Sub-Pill
            // Hide when it repeats the exact same road name & maneuver, or
            // simplify to maneuver-only when the road name is already shown.
            if (next != null &&
                !(next.streetName.trim().toLowerCase() ==
                        step.streetName.trim().toLowerCase() &&
                    next.maneuverType == step.maneuverType)) ...[
              const SizedBox(height: 6),
              Builder(
                builder: (context) {
                  final sameRoad = next.streetName.trim().isNotEmpty &&
                      (next.streetName.trim().toLowerCase() ==
                              step.streetName.trim().toLowerCase() ||
                          step.instruction
                              .toLowerCase()
                              .contains(next.streetName.trim().toLowerCase()));
                  final thenLabel = sameRoad
                      ? (next.maneuverType == 'arrive'
                          ? 'Arrive'
                          : next.instruction.split(' onto ').first)
                      : next.streetName;
                  return Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: cs.surface.withValues(alpha: 0.95),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: AppColors.seseGold.withValues(alpha: 0.35),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.14),
                          blurRadius: 4,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Then',
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(
                          iconForManeuver(next.maneuverType),
                          size: 16,
                          color: AppColors.seseGold,
                        ),
                        const SizedBox(width: 5),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 180),
                          child: Text(
                            thenLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ],
        );
      },
    );
  }
}

/// Floating circular Speaker On / Muted toggle button for voice navigation.
class NavigationSpeakerToggleButton extends StatelessWidget {
  const NavigationSpeakerToggleButton({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: TurnByTurnNavigationEngine.instance,
      builder: (context, _) {
        final muted = TurnByTurnNavigationEngine.instance.isMuted;
        return Material(
          color: cs.surface,
          elevation: 6,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: TurnByTurnNavigationEngine.instance.toggleMute,
            child: SizedBox(
              width: 44,
              height: 44,
              child: Icon(
                muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                size: 20,
                color: muted ? cs.onSurfaceVariant : AppColors.seseGold,
              ),
            ),
          ),
        );
      },
    );
  }
}
