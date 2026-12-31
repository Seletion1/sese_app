import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// "View Photo Guide" preview modal: framing guidelines for every required
/// inspection angle of [category], respecting live [onboardingConfig] switches.
Future<void> showVehiclePhotoGuide(
  BuildContext context,
  VehicleCategory category, {
  DriverOnboardingConfig? onboardingConfig,
}) {
  final req = VehicleDocumentRequirements.forCategory(
    category,
    onboardingConfig: onboardingConfig,
  );
  return showDialog<void>(
    context: context,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      final tt = Theme.of(ctx).textTheme;
      return AlertDialog(
        elevation: 0,
        backgroundColor: cs.surface,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        title: Row(
          children: [
            Icon(Icons.photo_camera_outlined, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Photo Guide — ${category.displayName}',
                style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: double.infinity,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Capture every angle in daylight with a clean lens. '
                  'No filters, no screenshots — plates must be clearly readable.',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                for (var i = 0; i < req.inspections.length; i++)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        CircleAvatar(
                          radius: 14,
                          backgroundColor: cs.primary,
                          child: Text(
                            '${i + 1}',
                            style: TextStyle(
                              color: cs.onPrimary,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                req.inspections[i].label,
                                style: tt.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                req.inspections[i].guide,
                                style: tt.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Got It'),
          ),
        ],
      );
    },
  );
}
