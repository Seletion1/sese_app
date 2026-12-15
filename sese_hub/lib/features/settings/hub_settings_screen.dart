import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sese_core/sese_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/presentation/global_config_screen.dart';
import '../config/services/system_config_service.dart';
import '../dashboard/presentation/hub_dashboard_screen.dart'
    show showHubThemePickerSheet;
import '../dashboard/services/view_mode_controller.dart';

/// Dedicated Settings screen for `sese_hub` staff.
///
/// Sections:
///   1. **Notifications** — FCM topic opt-in for support escalation alerts.
///      Managed via [PushNotificationService] subscribe/unsubscribe which
///      are no-ops when Firebase is unavailable (test/widget-test safe).
///   2. **Appearance** — opens [showHubThemePickerSheet], shared with the
///      More menu and Profile page.
///   3. **Security** — PIN/biometric lock placeholder. `local_auth` is not
///      yet in the hub's pubspec; the tile shows "Coming soon" until it is.
///   4. **Quick System Config** — launches [GlobalConfigScreen] directly,
///      so super-admins can tweak live pricing without navigating to the tab.
///
/// This screen is stateful because the Notifications toggle must reflect the
/// live SharedPreferences value and optimistically update on tap.
class HubSettingsScreen extends StatefulWidget {
  /// Required so the Quick Config shortcut can construct [GlobalConfigScreen].
  final SystemConfigService configService;

  const HubSettingsScreen({super.key, required this.configService});

  @override
  State<HubSettingsScreen> createState() => _HubSettingsScreenState();
}

class _HubSettingsScreenState extends State<HubSettingsScreen> {
  /// Whether the user has opted in to `admin_support_alerts` FCM topic.
  ///
  /// Stored in [SharedPreferences] under [_kAlertsPrefKey] so the toggle
  /// survives app restarts without a Firestore round-trip.
  bool _supportAlertsEnabled = true;
  bool _reviewAlertsEnabled = true;
  bool _loadingAlerts = true;

  static const _kAlertsPrefKey = 'hub_setting_support_alerts_enabled';
  static const _kReviewAlertsPrefKey = 'hub_setting_review_alerts_enabled';

  @override
  void initState() {
    super.initState();
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _supportAlertsEnabled =
            prefs.getBool(_kAlertsPrefKey) ?? true; // default: subscribed
        _reviewAlertsEnabled =
            prefs.getBool(_kReviewAlertsPrefKey) ?? true;
        _loadingAlerts = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingAlerts = false);
    }
  }

  Future<void> _toggleSupportAlerts(bool value) async {
    setState(() => _supportAlertsEnabled = value);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kAlertsPrefKey, value);
      if (value) {
        // ignore: discarded_futures
        PushNotificationService.subscribe('admin_support_alerts');
      } else {
        // ignore: discarded_futures
        PushNotificationService.unsubscribe('admin_support_alerts');
      }
    } catch (e) {
      debugPrint('HubSettingsScreen: failed to persist alert pref: $e');
    }
  }

  Future<void> _toggleReviewAlerts(bool value) async {
    setState(() => _reviewAlertsEnabled = value);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kReviewAlertsPrefKey, value);
      if (value) {
        // ignore: discarded_futures
        PushNotificationService.subscribe('hub_review_alerts');
      } else {
        // ignore: discarded_futures
        PushNotificationService.unsubscribe('hub_review_alerts');
      }
    } catch (e) {
      debugPrint('HubSettingsScreen: failed to persist review alert pref: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
        centerTitle: false,
      ),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        children: [
          // ── 1. Notifications ─────────────────────────────────────────────
          _SectionHeader('Notifications'),
          Card(
            child: Column(
              children: [
                SettingsSwitchTile(
                  tileKey: const Key('hub_settings_support_alerts_tile'),
                  switchKey: const Key('hub_settings_support_alerts_toggle'),
                  leading: const Icon(Icons.support_agent_outlined),
                  title: 'Support Messages & Escalations',
                  infoDescription:
                      'Receive push notifications for incoming customer support messages and escalations.',
                  value: _supportAlertsEnabled,
                  activeThumbColor: AppColors.seseGold,
                  onChanged:
                      _loadingAlerts ? null : _toggleSupportAlerts,
                ),
                const Divider(height: 1),
                SettingsSwitchTile(
                  tileKey: const Key('hub_settings_review_alerts_tile'),
                  switchKey: const Key('hub_settings_review_alerts_toggle'),
                  leading: const Icon(Icons.verified_user_outlined),
                  title: 'Verifications & Operational Reviews',
                  infoDescription:
                      'Receive push notifications for KYC verifications, profile photo updates, vehicles, withdrawals, and low ratings.',
                  value: _reviewAlertsEnabled,
                  activeThumbColor: AppColors.seseGold,
                  onChanged:
                      _loadingAlerts ? null : _toggleReviewAlerts,
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),

          // ── 2. Appearance ─────────────────────────────────────────────────
          _SectionHeader('Appearance'),
          Card(
            child: ValueListenableBuilder<ThemeMode>(
              valueListenable: ThemeController.instance,
              builder: (context, mode, _) {
                return SettingsTile(
                  tileKey: const Key('hub_settings_theme_tile'),
                  leading: const Icon(Icons.brightness_6_outlined),
                  title: 'Theme / Appearance',
                  infoDescription:
                      'Toggle the Hub administrative interface between Light, Dark, or System theme.',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 92),
                        child: Text(
                          mode.label,
                          style: TextStyle(
                            fontSize: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                          overflow: TextOverflow.ellipsis,
                          maxLines: 1,
                        ),
                      ),
                      const SizedBox(width: 4),
                      const Icon(Icons.chevron_right),
                    ],
                  ),
                  onTap: () =>
                      showHubThemePickerSheet(context, ThemeController.instance),
                );
              },
            ),
          ),
          const SizedBox(height: 20),

          // ── View Mode & Responsive Layout ─────────────────────────────────
          _SectionHeader('View Mode & Layout'),
          Card(
            child: ValueListenableBuilder<HubViewMode>(
              valueListenable: ViewModeController.instance,
              builder: (context, currentMode, _) {
                return Column(
                  children: [
                    SettingsTile(
                      tileKey: const Key('hub_settings_view_mode_tile'),
                      leading: const Icon(Icons.desktop_windows_outlined),
                      title: 'Layout View Mode',
                      infoDescription:
                          'Switch between Auto (System Default), Mobile View, or Desktop View ("Request Desktop Site" with 1280px viewport and pinch-to-zoom).',
                      trailing: const SizedBox.shrink(),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: InputDecorator(
                        decoration: const InputDecoration(
                          border: OutlineInputBorder(),
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 4,
                          ),
                        ),
                        child: DropdownButton<HubViewMode>(
                          value: currentMode,
                          isExpanded: true,
                          underline: const SizedBox.shrink(),
                          items: HubViewMode.values
                              .map(
                                (m) => DropdownMenuItem(
                                  value: m,
                                  child: Text(
                                    m.label,
                                    style: const TextStyle(fontSize: 13),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              )
                              .toList(),
                          onChanged: (val) {
                            if (val != null) {
                              ViewModeController.instance.setViewMode(val);
                            }
                          },
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                      child: Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const Key('switch_to_mobile_settings_btn'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: currentMode == HubViewMode.auto || currentMode == HubViewMode.mobile
                                    ? const Color(0xFFE2B714)
                                    : null,
                              ),
                              icon: const Icon(Icons.phone_android, size: 16),
                              label: const Text('Mobile / Normal'),
                              onPressed: () => ViewModeController.instance.setViewMode(HubViewMode.auto),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const Key('switch_to_desktop_settings_btn'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: currentMode == HubViewMode.desktop
                                    ? const Color(0xFFE2B714)
                                    : null,
                              ),
                              icon: const Icon(Icons.desktop_windows, size: 16),
                              label: const Text('Desktop (1280px)'),
                              onPressed: () => ViewModeController.instance.setViewMode(HubViewMode.desktop),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          const SizedBox(height: 20),

          // ── 3. Security ───────────────────────────────────────────────────
          _SectionHeader('Security'),
          Card(
            child: SettingsTile(
              tileKey: const Key('hub_settings_biometrics_tile'),
              leading: Icon(
                Icons.fingerprint,
                color: scheme.onSurfaceVariant,
              ),
              title: 'Biometrics / PIN Lock',
              infoDescription:
                  'Require fingerprint, face recognition, or PIN to open the Hub administration portal.',
              trailing: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  'Coming soon',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              // Intentionally non-interactive — placeholder until local_auth
              // is added to sese_hub/pubspec.yaml.
              onTap: () {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Biometric lock is coming in a future update.',
                    ),
                    duration: Duration(seconds: 2),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 20),
          _SectionHeader('App Release Versions (app_config/versions)'),
          const _HubAppReleaseVersionsCard(),
          const SizedBox(height: 24),
          const _HubAppVersionFooter(appLabel: 'SeSe Hub'),
          const SizedBox(height: 16),
        ],
      ),
    );
  }
}

class _HubAppReleaseVersionsCard extends StatelessWidget {
  const _HubAppReleaseVersionsCard();

  Future<void> _openEditor(BuildContext context, AppVersionConfig cfg) async {
    final iosVerCtrl = TextEditingController(text: cfg.iosLatestVersion);
    final iosBuildCtrl = TextEditingController(text: '${cfg.iosLatestBuild}');
    final andVerCtrl = TextEditingController(text: cfg.androidLatestVersion);
    final andBuildCtrl =
        TextEditingController(text: '${cfg.androidLatestBuild}');
    final maxBehindCtrl =
        TextEditingController(text: '${cfg.maxBehindReleases}');
    final iosUrlCtrl = TextEditingController(text: cfg.iosStoreUrl);
    final andUrlCtrl = TextEditingController(text: cfg.androidStoreUrl);

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Update App Release Versions'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: iosVerCtrl,
                decoration: const InputDecoration(labelText: 'iOS Latest Version'),
              ),
              TextField(
                controller: iosBuildCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'iOS Latest Build'),
              ),
              TextField(
                controller: andVerCtrl,
                decoration:
                    const InputDecoration(labelText: 'Android Latest Version'),
              ),
              TextField(
                controller: andBuildCtrl,
                keyboardType: TextInputType.number,
                decoration:
                    const InputDecoration(labelText: 'Android Latest Build'),
              ),
              TextField(
                controller: maxBehindCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                    labelText: 'Max Behind Releases (Force Update)'),
              ),
              TextField(
                controller: iosUrlCtrl,
                decoration: const InputDecoration(labelText: 'iOS Store URL'),
              ),
              TextField(
                controller: andUrlCtrl,
                decoration:
                    const InputDecoration(labelText: 'Android Store URL'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Save'),
          ),
        ],
      ),
    );

    if (saved == true) {
      final updated = AppVersionConfig(
        iosLatestVersion: iosVerCtrl.text.trim().isEmpty
            ? cfg.iosLatestVersion
            : iosVerCtrl.text.trim(),
        iosLatestBuild:
            int.tryParse(iosBuildCtrl.text.trim()) ?? cfg.iosLatestBuild,
        androidLatestVersion: andVerCtrl.text.trim().isEmpty
            ? cfg.androidLatestVersion
            : andVerCtrl.text.trim(),
        androidLatestBuild:
            int.tryParse(andBuildCtrl.text.trim()) ?? cfg.androidLatestBuild,
        maxBehindReleases:
            int.tryParse(maxBehindCtrl.text.trim()) ?? cfg.maxBehindReleases,
        iosStoreUrl: iosUrlCtrl.text.trim().isEmpty
            ? cfg.iosStoreUrl
            : iosUrlCtrl.text.trim(),
        androidStoreUrl: andUrlCtrl.text.trim().isEmpty
            ? cfg.androidStoreUrl
            : andUrlCtrl.text.trim(),
      );
      await AppVersionService.instance.saveVersions(updated);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Updated app_config/versions live.')),
        );
      }
    }

    iosVerCtrl.dispose();
    iosBuildCtrl.dispose();
    andVerCtrl.dispose();
    andBuildCtrl.dispose();
    maxBehindCtrl.dispose();
    iosUrlCtrl.dispose();
    andUrlCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AppVersionConfig>(
      stream: AppVersionService.instance.streamVersions(),
      initialData: const AppVersionConfig(),
      builder: (context, snap) {
        final cfg = snap.data ?? const AppVersionConfig();
        return Card(
          child: ListTile(
            leading: Icon(Icons.system_update_rounded, color: AppColors.seseGold),
            title: Text(
              'iOS ${cfg.iosLatestVersion} (${cfg.iosLatestBuild}) • Android ${cfg.androidLatestVersion} (${cfg.androidLatestBuild})',
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
            ),
            subtitle: Text(
              'Force-update threshold: ${cfg.maxBehindReleases} releases behind',
              style: const TextStyle(fontSize: 12),
            ),
            trailing: TextButton(
              onPressed: () => _openEditor(context, cfg),
              child: const Text('Edit'),
            ),
          ),
        );
      },
    );
  }
}

// ── Private helpers ───────────────────────────────────────────────────────────

class _HubAppVersionFooter extends StatefulWidget {
  final String appLabel;

  const _HubAppVersionFooter({required this.appLabel});

  @override
  State<_HubAppVersionFooter> createState() => _HubAppVersionFooterState();
}

class _HubAppVersionFooterState extends State<_HubAppVersionFooter> {
  late final Future<PackageInfo> _infoFuture = PackageInfo.fromPlatform();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return FutureBuilder<PackageInfo>(
      future: _infoFuture,
      builder: (context, snapshot) {
        final info = snapshot.data;
        final versionText = info != null
            ? 'Version ${info.version} (Build ${info.buildNumber})'
            : 'Version —';
        final fullLabel = '${widget.appLabel} • $versionText';
        return Center(
          child: InkWell(
            key: const Key('hub_settings_app_version_footer'),
            borderRadius: BorderRadius.circular(12),
            onTap: info == null
                ? null
                : () async {
                    await Clipboard.setData(ClipboardData(text: fullLabel));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Copied: $fullLabel'),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    widget.appLabel,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    versionText,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.85),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        title,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
      ),
    );
  }
}
