import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Hub admin card managing the remote compliance feature switches persisted at
/// `platformConfig/driverOnboardingConfig` via `updateDriverOnboardingConfig`.
///
/// Every switch defaults to OFF (`false`) so driver onboarding stays fast
/// today; flipping any switch ON immediately re-enables that requirement live
/// in both Flutter (`sese_ride`) and native Swift iOS (`seseRide`) without
/// redeploying either app.
class DriverOnboardingConfigCard extends StatefulWidget {
  const DriverOnboardingConfigCard({super.key});

  @override
  State<DriverOnboardingConfigCard> createState() =>
      _DriverOnboardingConfigCardState();
}

class _DriverOnboardingConfigCardState
    extends State<DriverOnboardingConfigCard> {
  DriverOnboardingConfig _draft = DriverOnboardingConfig.defaults;
  bool _dirty = false;
  bool _saving = false;

  Future<void> _save(DriverOnboardingConfig next) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await DriverOnboardingConfigService.instance.updateConfig(next);
      if (!mounted) return;
      setState(() {
        _draft = next;
        _dirty = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Driver onboarding compliance switches saved live.'),
          duration: Duration(seconds: 2),
        ),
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
      if (mounted) setState(() => _saving = false);
    }
  }

  void _updateDraft(DriverOnboardingConfig updated) {
    setState(() {
      _draft = updated;
      _dirty = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return StreamBuilder<DriverOnboardingConfig>(
      stream: DriverOnboardingConfigService.instance.streamConfig(),
      initialData: DriverOnboardingConfigService.instance.currentConfig,
      builder: (context, snap) {
        final remote = snap.data ?? DriverOnboardingConfig.defaults;
        if (!_dirty) {
          _draft = remote;
        }
        final cfg = _draft;

        return Card(
          elevation: 0,
          color: cs.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        Icons.tune_rounded,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Driver Onboarding & Compliance Switches',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Stored at platformConfig/driverOnboardingConfig. All switches default OFF for fast registration; turning any switch ON activates it live.',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                _SectionLabel(
                  label: 'Profile / Identity Switches',
                  theme: theme,
                ),
                const SizedBox(height: 8),
                _FlatSwitchTile(
                  tileKey: const Key('switch_require_id_back_photo'),
                  title: 'Require ID Back Photo',
                  subtitle:
                      'When OFF, drivers upload only the front photo of their Government ID.',
                  value: cfg.requireIdBackPhoto,
                  onChanged: (v) =>
                      _updateDraft(cfg.copyWith(requireIdBackPhoto: v)),
                ),
                const SizedBox(height: 8),
                _FlatSwitchTile(
                  tileKey: const Key('switch_require_separate_driver_license'),
                  title: "Require Separate Driver's License",
                  subtitle:
                      "When OFF, drivers are not asked for a Driver's License in a second section.",
                  value: cfg.requireSeparateDriverLicense,
                  onChanged: (v) => _updateDraft(
                    cfg.copyWith(requireSeparateDriverLicense: v),
                  ),
                ),
                const SizedBox(height: 20),
                _SectionLabel(
                  label: 'Fleet / Vehicle Switches',
                  theme: theme,
                ),
                const SizedBox(height: 8),
                _FlatSwitchTile(
                  tileKey: const Key('switch_require_vehicle_license'),
                  title: 'Require Vehicle License',
                  subtitle:
                      'When ON, Manage Fleet requires a Vehicle License upload and expiry date.',
                  value: cfg.requireVehicleLicense,
                  onChanged: (v) =>
                      _updateDraft(cfg.copyWith(requireVehicleLicense: v)),
                ),
                const SizedBox(height: 8),
                _FlatSwitchTile(
                  tileKey: const Key('switch_require_vehicle_insurance'),
                  title: 'Require Vehicle Insurance',
                  subtitle:
                      'When ON, Manage Fleet requires an Insurance Certificate upload and expiry date.',
                  value: cfg.requireVehicleInsurance,
                  onChanged: (v) =>
                      _updateDraft(cfg.copyWith(requireVehicleInsurance: v)),
                ),
                const SizedBox(height: 8),
                _FlatSwitchTile(
                  tileKey: const Key('switch_require_roadworthiness'),
                  title: 'Require Roadworthiness Certificate',
                  subtitle:
                      'When ON, Manage Fleet requires a Roadworthiness Certificate upload and expiry date.',
                  value: cfg.requireRoadworthiness,
                  onChanged: (v) =>
                      _updateDraft(cfg.copyWith(requireRoadworthiness: v)),
                ),
                const SizedBox(height: 8),
                _FlatSwitchTile(
                  tileKey: const Key('switch_require_full_inspection_photos'),
                  title: 'Require Full Inspection Photos',
                  subtitle:
                      'When OFF, only minimal plate photos are required: Front + Back for Cars/SUVs, Back only for Motorcycles.',
                  value: cfg.requireFullInspectionPhotos,
                  onChanged: (v) => _updateDraft(
                    cfg.copyWith(requireFullInspectionPhotos: v),
                  ),
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    if (_dirty)
                      TextButton(
                        onPressed: _saving
                            ? null
                            : () => setState(() {
                                  _draft = remote;
                                  _dirty = false;
                                }),
                        child: const Text('Discard'),
                      ),
                    const Spacer(),
                    FilledButton.icon(
                      key: const Key('save_driver_onboarding_config_btn'),
                      onPressed: _saving ? null : () => _save(cfg),
                      icon: _saving
                          ? SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: cs.onPrimary,
                              ),
                            )
                          : const Icon(Icons.save_outlined),
                      label: Text(_saving ? 'Saving…' : 'Save Switches Live'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String label;
  final ThemeData theme;

  const _SectionLabel({required this.label, required this.theme});

  @override
  Widget build(BuildContext context) {
    return Text(
      label,
      style: theme.textTheme.labelLarge?.copyWith(
        fontWeight: FontWeight.w700,
        color: theme.colorScheme.primary,
      ),
    );
  }
}

class _FlatSwitchTile extends StatelessWidget {
  final Key tileKey;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  const _FlatSwitchTile({
    required this.tileKey,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: SwitchListTile(
        key: tileKey,
        title: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
        ),
        subtitle: Text(
          subtitle,
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
        value: value,
        onChanged: onChanged,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
        ),
      ),
    );
  }
}
