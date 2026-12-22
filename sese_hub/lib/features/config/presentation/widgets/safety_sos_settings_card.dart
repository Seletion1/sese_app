import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Admin-configurable Safety & SOS Settings card persisted to
/// `app_config/safety_settings`. Allows Hub admins to adjust ambient SOS audio
/// recording and RideCheck stop thresholds live without an app update.
///
/// Uses only theme/semantic tokens and `AppColors.seseGold` (no hardcoded hex).
class SafetySosSettingsCard extends StatefulWidget {
  const SafetySosSettingsCard({super.key});

  @override
  State<SafetySosSettingsCard> createState() => _SafetySosSettingsCardState();
}

class _SafetySosSettingsCardState extends State<SafetySosSettingsCard> {
  static const List<int> _maxMinutesOptions = [3, 5, 10, 15];
  static const List<int> _chunkSecondsOptions = [15, 30, 45, 60];
  static const List<int> _rideCheckMinuteOptions = [2, 4, 6, 10];

  bool _saving = false;

  Future<void> _update(SafetySettings updated) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid ?? 'hub_admin';
      await SafetySettingsService.instance.saveSettings(
        updated,
        updatedByUid: uid,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Safety & SOS settings saved live.'),
          duration: Duration(seconds: 2),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to save safety settings: $e'),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return StreamBuilder<SafetySettings>(
      stream: SafetySettingsService.instance.streamSettings(),
      initialData: SafetySettingsService.instance.current,
      builder: (context, snap) {
        final settings = snap.data ?? SafetySettings.defaults;

        return Card(
          margin: const EdgeInsets.symmetric(vertical: 8),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.shield_outlined, color: cs.error),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Safety & SOS Settings',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text(
                            'Live remote config (`app_config/safety_settings`) for SOS ambient audio & RideCheck.',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_saving)
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                  ],
                ),
                const Divider(height: 24),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  activeTrackColor: AppColors.seseGold,
                  title: const Text(
                    'SOS Ambient Audio Recording',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: const Text(
                    'Record rolling encrypted audio chunks during active SOS alerts.',
                  ),
                  value: settings.sosAudioEnabled,
                  onChanged: _saving
                      ? null
                      : (v) => _update(settings.copyWith(sosAudioEnabled: v)),
                ),
                const SizedBox(height: 12),
                Text(
                  'Max SOS Recording Duration',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: _maxMinutesOptions.map((mins) {
                    final selected = settings.sosMaxRecordingMinutes == mins;
                    return ChoiceChip(
                      label: Text('$mins min'),
                      selected: selected,
                      selectedColor: AppColors.seseGold,
                      labelStyle: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: selected ? Colors.black : cs.onSurface,
                      ),
                      onSelected: _saving
                          ? null
                          : (_) => _update(
                                settings.copyWith(sosMaxRecordingMinutes: mins),
                              ),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 14),
                Text(
                  'Rolling Audio Chunk Interval',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: _chunkSecondsOptions.map((sec) {
                    final selected = settings.sosChunkDurationSeconds == sec;
                    return ChoiceChip(
                      label: Text('${sec}s chunks'),
                      selected: selected,
                      selectedColor: AppColors.seseGold,
                      labelStyle: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: selected ? Colors.black : cs.onSurface,
                      ),
                      onSelected: _saving
                          ? null
                          : (_) => _update(
                                settings.copyWith(sosChunkDurationSeconds: sec),
                              ),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 14),
                Text(
                  'RideCheck Unusual Stop Threshold',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: _rideCheckMinuteOptions.map((mins) {
                    final selected =
                        settings.rideCheckStopThresholdMinutes == mins;
                    return ChoiceChip(
                      label: Text('$mins min'),
                      selected: selected,
                      selectedColor: AppColors.seseGold,
                      labelStyle: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: selected ? Colors.black : cs.onSurface,
                      ),
                      onSelected: _saving
                          ? null
                          : (_) => _update(
                                settings.copyWith(
                                  rideCheckStopThresholdMinutes: mins,
                                ),
                              ),
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
