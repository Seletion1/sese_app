import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import 'permission_onboarding_screen.dart';

/// Non-misleading fallback overlay shown on Customer/Driver map screens when
/// Location permission has been skipped or denied.
///
/// Tapping the action button reopens the full unified [PermissionOnboardingScreen]
/// ("Permissions Required" board) rather than an isolated single-permission dialog.
class LocationPermissionMapOverlay extends StatelessWidget {
  final AppUser user;
  final UserRole role;
  final VoidCallback? onPermissionGranted;
  final EdgeInsetsGeometry margin;

  const LocationPermissionMapOverlay({
    super.key,
    required this.user,
    required this.role,
    this.onPermissionGranted,
    this.margin = const EdgeInsets.symmetric(horizontal: 20),
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Center(
      child: Container(
        key: const Key('location_permission_map_overlay'),
        margin: margin,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: isDark
              ? const Color(0xFF1E1E1E).withValues(alpha: 0.96)
              : Colors.white.withValues(alpha: 0.96),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: AppColors.seseGold.withValues(alpha: 0.45),
            width: 1.2,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.16),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.seseGold.withValues(alpha: 0.16),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.location_off_rounded,
                size: 30,
                color: AppColors.seseGold,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'Location Access Needed',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              role == UserRole.driver
                  ? 'Location permission was not allowed, so the live map cannot track your vehicle or go online yet.'
                  : 'Location permission was not allowed, so the live map cannot detect your pickup or show nearby rides yet.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                height: 1.4,
                color: theme.textTheme.bodySmall?.color?.withValues(alpha: 0.8),
              ),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const Key('reopen_permissions_board_button'),
                onPressed: () async {
                  final granted = await PermissionOnboardingScreen.showAsModal(
                    context,
                    user: user,
                    role: role,
                  );
                  if (granted) {
                    onPermissionGranted?.call();
                  }
                },
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: const Icon(Icons.verified_user_rounded, size: 18),
                label: const Text(
                  'Enable Permissions',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
