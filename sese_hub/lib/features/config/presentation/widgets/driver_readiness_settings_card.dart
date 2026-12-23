import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Admin-configurable Driver Readiness Check card persisted to
/// `appConfig/driverReadiness` via the `updateDriverReadinessConfig` Cloud Function.
///
/// Allows Hub admins to toggle the 1-order practice ride gate ON/OFF globally,
/// adjust accept timeout & retry cooldown, toggle read-only wallet check, and
/// customize sample customer names & location labels live without an app update.
class DriverReadinessSettingsCard extends StatefulWidget {
  const DriverReadinessSettingsCard({super.key});

  @override
  State<DriverReadinessSettingsCard> createState() =>
      _DriverReadinessSettingsCardState();
}

class _DriverReadinessSettingsCardState
    extends State<DriverReadinessSettingsCard> {
  static const List<int> _acceptTimeoutOptions = [15, 20, 30, 45, 60];
  static const List<int> _retryCooldownOptions = [30, 60, 120, 300, 600];
  static const List<int> _maxAutoRetriesOptions = [2, 3, 4, 5];

  bool _saving = false;
  bool _dirty = false;
  DriverReadinessConfig _draft = DriverReadinessConfig.defaults;

  final TextEditingController _nameInputCtrl = TextEditingController();
  final TextEditingController _pickupLabelCtrl = TextEditingController();
  final TextEditingController _dropoffLabelCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _syncControllersFrom(_draft);
  }

  @override
  void dispose() {
    _nameInputCtrl.dispose();
    _pickupLabelCtrl.dispose();
    _dropoffLabelCtrl.dispose();
    super.dispose();
  }

  void _syncControllersFrom(DriverReadinessConfig cfg) {
    _pickupLabelCtrl.text = cfg.samplePickupLabel;
    _dropoffLabelCtrl.text = cfg.sampleDropoffLabel;
  }

  String _formatCooldown(int seconds) {
    if (seconds < 60) return '${seconds}s';
    final mins = seconds ~/ 60;
    final rem = seconds % 60;
    return rem == 0 ? '$mins min' : '${mins}m ${rem}s';
  }

  Future<void> _save(DriverReadinessConfig configToSave) async {
    if (_saving) return;
    final names = configToSave.sampleCustomerNames
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (names.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('Add at least one sample customer name.'),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
      return;
    }

    final pickupLabel = _pickupLabelCtrl.text.trim().isEmpty
        ? DriverReadinessConfig.defaults.samplePickupLabel
        : _pickupLabelCtrl.text.trim();
    final dropoffLabel = _dropoffLabelCtrl.text.trim().isEmpty
        ? DriverReadinessConfig.defaults.sampleDropoffLabel
        : _dropoffLabelCtrl.text.trim();

    final finalCfg = configToSave.copyWith(
      sampleCustomerNames: names,
      samplePickupLabel: pickupLabel,
      sampleDropoffLabel: dropoffLabel,
    );

    setState(() => _saving = true);
    try {
      await DriverReadinessService.instance.updateDriverReadinessConfig(finalCfg);
      if (!mounted) return;
      setState(() {
        _draft = finalCfg;
        _dirty = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Driver Readiness Check settings saved live.'),
          duration: Duration(seconds: 2),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to save Driver Readiness settings: $e'),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _addSampleName(DriverReadinessConfig current) {
    final trimmed = _nameInputCtrl.text.trim();
    if (trimmed.isEmpty) return;
    if (current.sampleCustomerNames.length >= 20) return;
    if (current.sampleCustomerNames.any(
      (n) => n.toLowerCase() == trimmed.toLowerCase(),
    )) {
      _nameInputCtrl.clear();
      return;
    }
    setState(() {
      _draft = current.copyWith(
        sampleCustomerNames: [...current.sampleCustomerNames, trimmed],
      );
      _dirty = true;
      _nameInputCtrl.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return StreamBuilder<DriverReadinessConfig>(
      stream: DriverReadinessService.instance.streamConfig(),
      initialData: DriverReadinessService.instance.currentConfig,
      builder: (context, snap) {
        final remote = snap.data ?? DriverReadinessConfig.defaults;
        if (!_dirty) {
          _draft = remote;
          if (_pickupLabelCtrl.text != remote.samplePickupLabel) {
            _pickupLabelCtrl.text = remote.samplePickupLabel;
          }
          if (_dropoffLabelCtrl.text != remote.sampleDropoffLabel) {
            _dropoffLabelCtrl.text = remote.sampleDropoffLabel;
          }
        }
        final cfg = _draft;

        return Card(
          margin: const EdgeInsets.symmetric(vertical: 8),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.verified_user_outlined,
                      color: AppColors.seseGold,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Driver Readiness Check (Practice Ride)',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          Text(
                            'Require newly approved drivers to complete 1 same-location practice order before receiving live customer orders (`appConfig/driverReadiness`).',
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
                    'Enable Driver Readiness Check',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text(
                    cfg.enabled
                        ? 'Active — new drivers must pass 1 practice ride before receiving live orders.'
                        : 'Disabled — live customer orders are immediately unblocked for all approved drivers.',
                  ),
                  value: cfg.enabled,
                  onChanged: _saving
                      ? null
                      : (v) {
                          setState(() {
                            _draft = cfg.copyWith(enabled: v);
                            _dirty = true;
                          });
                        },
                ),
                const SizedBox(height: 8),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  activeTrackColor: AppColors.seseGold,
                  title: const Text(
                    'Enforce Minimum Wallet Balance Check',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: const Text(
                    'Read-only balance check during practice ride (never deducts or credits money).',
                  ),
                  value: cfg.requireWalletCheck,
                  onChanged: _saving
                      ? null
                      : (v) {
                          setState(() {
                            _draft = cfg.copyWith(requireWalletCheck: v);
                            _dirty = true;
                          });
                        },
                ),
                const SizedBox(height: 14),
                Text(
                  'Accept Countdown Timeout',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Seconds the driver has to accept the incoming practice ride before it times out.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: _acceptTimeoutOptions.map((sec) {
                    final selected = cfg.acceptTimeoutSeconds == sec;
                    return ChoiceChip(
                      label: Text('${sec}s'),
                      selected: selected,
                      selectedColor: AppColors.seseGold.withValues(alpha: 0.25),
                      onSelected: _saving
                          ? null
                          : (_) => setState(() {
                                _draft = cfg.copyWith(acceptTimeoutSeconds: sec);
                                _dirty = true;
                              }),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 16),
                Text(
                  'Retry Cooldown After Reject / Timeout',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Wait time before automatically sending the next practice ride (default: 2 min / 120s).',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: _retryCooldownOptions.map((sec) {
                    final selected = cfg.retryCooldownSeconds == sec;
                    return ChoiceChip(
                      label: Text(_formatCooldown(sec)),
                      selected: selected,
                      selectedColor: AppColors.seseGold.withValues(alpha: 0.25),
                      onSelected: _saving
                          ? null
                          : (_) => setState(() {
                                _draft = cfg.copyWith(retryCooldownSeconds: sec);
                                _dirty = true;
                              }),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 16),
                Text(
                  'Max Consecutive Auto-Retries Before Pause',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Pause auto-retrying after this many consecutive rejects/timeouts so the driver can restart manually when ready (default: 3).',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: _maxAutoRetriesOptions.map((count) {
                    final selected = cfg.maxConsecutiveAutoRetries == count;
                    return ChoiceChip(
                      label: Text('$count misses'),
                      selected: selected,
                      selectedColor: AppColors.seseGold.withValues(alpha: 0.25),
                      onSelected: _saving
                          ? null
                          : (_) => setState(() {
                                _draft = cfg.copyWith(
                                  maxConsecutiveAutoRetries: count,
                                );
                                _dirty = true;
                              }),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 16),
                Text(
                  'Sample Practice Customer Names',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: cfg.sampleCustomerNames.map((name) {
                    return InputChip(
                      label: Text(name),
                      onDeleted: cfg.sampleCustomerNames.length <= 1 || _saving
                          ? null
                          : () {
                              setState(() {
                                _draft = cfg.copyWith(
                                  sampleCustomerNames: cfg.sampleCustomerNames
                                      .where((n) => n != name)
                                      .toList(),
                                );
                                _dirty = true;
                              });
                            },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _nameInputCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Add sample customer name',
                          isDense: true,
                          border: OutlineInputBorder(),
                        ),
                        onSubmitted: (_) => _addSampleName(cfg),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: _saving ? null : () => _addSampleName(cfg),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('Add'),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _pickupLabelCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Sample Pickup Label',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() => _dirty = true),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _dropoffLabelCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Sample Drop-off Label',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() => _dirty = true),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (_dirty)
                      TextButton(
                        onPressed: _saving
                            ? null
                            : () {
                                setState(() {
                                  _draft = remote;
                                  _syncControllersFrom(remote);
                                  _dirty = false;
                                });
                              },
                        child: const Text('Discard'),
                      ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.seseGold,
                        foregroundColor: Colors.black,
                      ),
                      onPressed: _saving ? null : () => _save(cfg),
                      icon: const Icon(Icons.save_outlined, size: 18),
                      label: const Text('Save Readiness Settings'),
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
