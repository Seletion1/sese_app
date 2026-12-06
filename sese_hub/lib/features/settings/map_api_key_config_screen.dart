import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Dedicated screen allowing administrators to configure, validate, and persist
/// dynamic Map API keys and access tokens stored in Firestore under document
/// `system_config/api_keys`.
///
/// Features:
/// - Dynamic Provider Selection: Google Maps (`google`) vs Mapbox (`mapbox`).
/// - Google Maps Platform Credentials:
///   - Android API Key (`google_maps.android_key`)
///   - iOS API Key (`google_maps.ios_key`)
///   - Web API Key (`google_maps.web_key`)
/// - Mapbox Platform Credentials:
///   - Android Access Token (`mapbox.android_token`)
///   - iOS Access Token (`mapbox.ios_token`)
///   - Web Access Token (`mapbox.web_token`)
/// - Validation Safeguards: Blocks saving empty credentials accidentally.
/// - Security: Obscures secrets by default with an eye-icon toggle.
class MapApiKeyConfigScreen extends StatefulWidget {
  final ApiKeysService? apiKeysService;

  const MapApiKeyConfigScreen({super.key, this.apiKeysService});

  @override
  State<MapApiKeyConfigScreen> createState() => _MapApiKeyConfigScreenState();
}

class _MapApiKeyConfigScreenState extends State<MapApiKeyConfigScreen> {
  late final ApiKeysService _service;
  late final Stream<ApiKeysConfig> _apiKeysStream;

  late final LockedApiKeyController _googleAndroidLock;
  late final LockedApiKeyController _googleIosLock;
  late final LockedApiKeyController _googleWebLock;
  late final LockedApiKeyController _googleRestLock;

  late final LockedApiKeyController _mapboxAndroidLock;
  late final LockedApiKeyController _mapboxIosLock;
  late final LockedApiKeyController _mapboxWebLock;

  late final TextEditingController _googleCapCtrl;
  late final TextEditingController _mapboxCapCtrl;

  ApiKeysConfig _loadedConfig = const ApiKeysConfig();
  String _activeProvider = 'google';
  bool _autoFallback = true;
  bool _obscureGoogleKeys = true;
  bool _obscureMapboxTokens = true;
  bool _isLoading = true;
  bool _isSaving = false;
  bool _isResetting = false;

  @override
  void initState() {
    super.initState();
    _service = widget.apiKeysService ?? const ApiKeysService();
    _apiKeysStream = _service.streamApiKeys().asBroadcastStream();
    _googleAndroidLock = LockedApiKeyController();
    _googleIosLock = LockedApiKeyController();
    _googleWebLock = LockedApiKeyController();
    _googleRestLock = LockedApiKeyController();

    _mapboxAndroidLock = LockedApiKeyController();
    _mapboxIosLock = LockedApiKeyController();
    _mapboxWebLock = LockedApiKeyController();

    _googleCapCtrl = TextEditingController(text: '20000');
    _mapboxCapCtrl = TextEditingController(text: '50000');

    _loadConfiguration();
  }

  @override
  void dispose() {
    _googleAndroidLock.dispose();
    _googleIosLock.dispose();
    _googleWebLock.dispose();
    _googleRestLock.dispose();
    _mapboxAndroidLock.dispose();
    _mapboxIosLock.dispose();
    _mapboxWebLock.dispose();
    _googleCapCtrl.dispose();
    _mapboxCapCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadConfiguration() async {
    try {
      final config = await _service.fetchApiKeys();
      if (!mounted) return;

      setState(() {
        _loadedConfig = config;
        _activeProvider = config.normalizedProvider;
        _autoFallback = config.autoFallback;
        _googleCapCtrl.text = config.googleMonthlyCap.toString();
        _mapboxCapCtrl.text = config.mapboxMonthlyCap.toString();

        _googleAndroidLock.seedSaved(rawOrMasked: config.googleAndroidKey);
        _googleIosLock.seedSaved(rawOrMasked: config.googleIosKey);
        _googleWebLock.seedSaved(rawOrMasked: config.googleWebKey);
        _googleRestLock.seedSaved(rawOrMasked: config.googleRestKey);

        _mapboxAndroidLock.seedSaved(rawOrMasked: config.mapboxAndroidToken);
        _mapboxIosLock.seedSaved(rawOrMasked: config.mapboxIosToken);
        _mapboxWebLock.seedSaved(rawOrMasked: config.mapboxWebToken);

        _isLoading = false;
      });
    } catch (e) {
      debugPrint('MapApiKeyConfigScreen: error loading api_keys: $e');
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _saveConfiguration() async {
    final gAndroid =
        _googleAndroidLock.resolveValue(fallbackSaved: _loadedConfig.googleAndroidKey);
    final gIos =
        _googleIosLock.resolveValue(fallbackSaved: _loadedConfig.googleIosKey);
    final gWeb =
        _googleWebLock.resolveValue(fallbackSaved: _loadedConfig.googleWebKey);
    final gRest =
        _googleRestLock.resolveValue(fallbackSaved: _loadedConfig.googleRestKey);

    final mAndroid =
        _mapboxAndroidLock.resolveValue(fallbackSaved: _loadedConfig.mapboxAndroidToken);
    final mIos =
        _mapboxIosLock.resolveValue(fallbackSaved: _loadedConfig.mapboxIosToken);
    final mWeb =
        _mapboxWebLock.resolveValue(fallbackSaved: _loadedConfig.mapboxWebToken);

    // ── Validation: Guard against saving completely empty configuration ───────
    final allGoogleEmpty =
        gAndroid.isEmpty && gIos.isEmpty && gWeb.isEmpty && gRest.isEmpty;
    final allMapboxEmpty = mAndroid.isEmpty && mIos.isEmpty && mWeb.isEmpty;

    if (allGoogleEmpty && allMapboxEmpty) {
      _showWarningSnackBar(
        'Cannot save empty configuration. Please provide at least one valid API key or token.',
      );
      return;
    }

    // Guard against active provider having zero configured credentials
    if (_activeProvider == 'google' && allGoogleEmpty) {
      _showWarningSnackBar(
        'Google Maps is active, but all Google API keys are empty. Provide at least one key before saving.',
      );
      return;
    }

    if (_activeProvider == 'mapbox' && allMapboxEmpty) {
      _showWarningSnackBar(
        'Mapbox is active, but all Mapbox access tokens are empty. Provide at least one token before saving.',
      );
      return;
    }

    setState(() => _isSaving = true);

    try {
      final gCap = int.tryParse(_googleCapCtrl.text.trim()) ??
          ApiKeysConfig.defaultGoogleMonthlyCap;
      final mCap = int.tryParse(_mapboxCapCtrl.text.trim()) ??
          ApiKeysConfig.defaultMapboxMonthlyCap;

      final updatedConfig = ApiKeysConfig(
        activeMapProvider: _activeProvider,
        autoFallback: _autoFallback,
        googleMonthlyCap: gCap > 0 ? gCap : ApiKeysConfig.defaultGoogleMonthlyCap,
        mapboxMonthlyCap: mCap > 0 ? mCap : ApiKeysConfig.defaultMapboxMonthlyCap,
        googleAndroidKey: gAndroid,
        googleIosKey: gIos,
        googleWebKey: gWeb,
        googleRestKey: gRest,
        mapboxAndroidToken: mAndroid,
        mapboxIosToken: mIos,
        mapboxWebToken: mWeb,
      );

      await _service.saveApiKeys(updatedConfig);
      MapConfigController.instance.applyApiKeysConfig(updatedConfig);
      _loadedConfig = updatedConfig;
      _googleAndroidLock.markSaved(gAndroid);
      _googleIosLock.markSaved(gIos);
      _googleWebLock.markSaved(gWeb);
      _googleRestLock.markSaved(gRest);
      _mapboxAndroidLock.markSaved(mAndroid);
      _mapboxIosLock.markSaved(mIos);
      _mapboxWebLock.markSaved(mWeb);
      _obscureGoogleKeys = true;
      _obscureMapboxTokens = true;

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: const [
              Icon(Icons.check_circle_rounded, color: Colors.white),
              SizedBox(width: 10),
              Expanded(
                child: Text('Map & API Key configuration saved successfully!'),
              ),
            ],
          ),
          backgroundColor: Colors.green.shade700,
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e) {
      debugPrint('MapApiKeyConfigScreen: save failed: $e');
      if (!mounted) return;
      _showWarningSnackBar('Failed to save configuration: $e');
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  void _showWarningSnackBar(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.white),
            const SizedBox(width: 10),
            Expanded(child: Text(message)),
          ],
        ),
        backgroundColor: Colors.red.shade700,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Map & API Key Management'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.icon(
              key: const Key('map_api_keys_save_button'),
              icon: _isSaving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.save_rounded, size: 18),
              label: Text(_isSaving ? 'Saving...' : 'Save Configuration'),
              onPressed: _isSaving || _isLoading ? null : _saveConfiguration,
            ),
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
              children: [
                // ── Informational Header Banner ──────────────────────────────
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: scheme.primaryContainer.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: scheme.primary.withValues(alpha: 0.2),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.map_rounded, color: scheme.primary, size: 30),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Dynamic Map Provider & API Key Credentials',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleSmall
                                  ?.copyWith(fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Persisted in system_config/api_keys. Customer and Driver apps dynamically fetch and inject these credentials on launch with automatic environment fallback.',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),

                // ── Section 1: Active Map Provider Selection ─────────────────
                const _SectionLabel('Active Map Provider'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Choose the primary rendering engine across client applications:',
                          style: TextStyle(
                            fontSize: 13,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: _ProviderRadioOption(
                                title: 'Google Maps',
                                subtitle: 'Native GMS Maps SDK',
                                value: 'google',
                                groupValue: _activeProvider,
                                icon: Icons.public_rounded,
                                iconColor: Colors.blue,
                                onChanged: (val) {
                                  if (val != null) {
                                    setState(() => _activeProvider = val);
                                  }
                                },
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: _ProviderRadioOption(
                                title: 'Mapbox',
                                subtitle: 'Vector & Raster Tiles',
                                value: 'mapbox',
                                groupValue: _activeProvider,
                                icon: Icons.layers_rounded,
                                iconColor: Colors.deepPurple,
                                onChanged: (val) {
                                  if (val != null) {
                                    setState(() => _activeProvider = val);
                                  }
                                },
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        const Divider(height: 1),
                        SwitchListTile(
                          key: const Key('map_api_keys_auto_fallback_switch'),
                          contentPadding: EdgeInsets.zero,
                          title: const Text(
                            'Auto-Fallback (Recommended)',
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                          ),
                          subtitle: const Text(
                            'Automatically switch client maps to Mapbox when Google Monthly Call Cap is reached, and revert on counter reset or new month.',
                            style: TextStyle(fontSize: 12),
                          ),
                          value: _autoFallback,
                          onChanged: (val) => setState(() => _autoFallback = val),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 24),

                // ── Section 1b: Monthly Call Caps & Live Usage Counters ──────
                const _SectionLabel('Monthly Call Caps & Live Usage'),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextFormField(
                                key: const Key('input_google_monthly_cap'),
                                controller: _googleCapCtrl,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: 'Google Monthly Call Cap',
                                  helperText: 'Default: 20000',
                                  border: OutlineInputBorder(),
                                  isDense: true,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: TextFormField(
                                key: const Key('input_mapbox_monthly_cap'),
                                controller: _mapboxCapCtrl,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(
                                  labelText: 'Mapbox Monthly Call Cap',
                                  helperText: 'Default: 50000',
                                  border: OutlineInputBorder(),
                                  isDense: true,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        StreamBuilder<ApiKeysConfig>(
                          stream: _apiKeysStream,
                          builder: (context, snapshot) {
                            final live = snapshot.data;
                            final gCalls = live?.effectiveGoogleCalls ?? 0;
                            final mCalls = live?.effectiveMapboxCalls ?? 0;
                            final gCap = int.tryParse(_googleCapCtrl.text.trim()) ??
                                (live?.googleMonthlyCap ??
                                    ApiKeysConfig.defaultGoogleMonthlyCap);
                            final mCap = int.tryParse(_mapboxCapCtrl.text.trim()) ??
                                (live?.mapboxMonthlyCap ??
                                    ApiKeysConfig.defaultMapboxMonthlyCap);
                            final gRatio =
                                (gCalls / (gCap > 0 ? gCap : 1)).clamp(0.0, 1.0);
                            final mRatio =
                                (mCalls / (mCap > 0 ? mCap : 1)).clamp(0.0, 1.0);
                            final gExceeded = gCap > 0 && gCalls >= gCap;
                            final mExceeded = mCap > 0 && mCalls >= mCap;

                            return Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: scheme.surfaceContainerHighest
                                    .withValues(alpha: 0.4),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: scheme.outlineVariant),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      const Icon(
                                        Icons.sync_alt_rounded,
                                        color: Colors.blueAccent,
                                      ),
                                      const SizedBox(width: 8),
                                      const Expanded(
                                        child: Text(
                                          'Billing Fallback Chain: Google Maps (Free Tier) ➔ Mapbox (Free Buffer)',
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 13,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 12),
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              'Google Maps Free Tier: $gCalls / $gCap calls',
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: gExceeded
                                                    ? Colors.red
                                                    : null,
                                              ),
                                            ),
                                            const SizedBox(height: 4),
                                            LinearProgressIndicator(
                                              value: gRatio,
                                              color: gExceeded
                                                  ? Colors.orange
                                                  : Colors.blue,
                                              backgroundColor:
                                                  Colors.grey.shade200,
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 16),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              'Mapbox Buffer Usage: $mCalls / $mCap calls',
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w600,
                                                color: mExceeded
                                                    ? Colors.red
                                                    : null,
                                              ),
                                            ),
                                            const SizedBox(height: 4),
                                            LinearProgressIndicator(
                                              value: mRatio,
                                              color: mExceeded
                                                  ? Colors.red
                                                  : Colors.purple,
                                              backgroundColor:
                                                  Colors.grey.shade200,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 12),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: OutlinedButton.icon(
                                      key: const Key('reset_usage_counters_btn'),
                                      icon: _isResetting
                                          ? const SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            )
                                          : const Icon(
                                              Icons.refresh_rounded,
                                              size: 16,
                                            ),
                                      label: const Text(
                                        'Reset Usage Counters & Circuit Breaker',
                                      ),
                                      onPressed: _isResetting
                                          ? null
                                          : () async {
                                              setState(() => _isResetting = true);
                                              try {
                                                await _service.resetUsageCounters();
                                                MapConfigController.instance
                                                    .resetUsageCounters(
                                                        persist: false);
                                                if (!context.mounted) return;
                                                ScaffoldMessenger.of(context)
                                                    .showSnackBar(
                                                  const SnackBar(
                                                    content: Text(
                                                      'Usage counters and circuit breaker reset successfully.',
                                                    ),
                                                  ),
                                                );
                                              } finally {
                                                if (mounted) {
                                                  setState(
                                                      () => _isResetting = false);
                                                }
                                              }
                                            },
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 24),

                // ── Section 2: Google Maps API Keys ──────────────────────────
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Expanded(
                      child: _SectionLabel('Google Maps Platform Keys'),
                    ),
                    TextButton.icon(
                      icon: Icon(
                        _obscureGoogleKeys
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                        size: 16,
                      ),
                      label: Text(_obscureGoogleKeys ? 'Show Previews' : 'Hide Previews'),
                      onPressed: () {
                        setState(() {
                          _obscureGoogleKeys = !_obscureGoogleKeys;
                          _googleAndroidLock.setObscure(_obscureGoogleKeys);
                          _googleIosLock.setObscure(_obscureGoogleKeys);
                          _googleWebLock.setObscure(_obscureGoogleKeys);
                          _googleRestLock.setObscure(_obscureGoogleKeys);
                        });
                      },
                    ),
                  ],
                ),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        _CredentialField(
                          key: const Key('input_google_maps_android_key'),
                          lockController: _googleAndroidLock,
                          labelText: 'Android API Key',
                          helperText:
                              'Stored in google_maps.android_key (used by Android Maps SDK)',
                          icon: Icons.android_rounded,
                        ),
                        const SizedBox(height: 16),
                        _CredentialField(
                          key: const Key('input_google_maps_ios_key'),
                          lockController: _googleIosLock,
                          labelText: 'iOS API Key',
                          helperText:
                              'Stored in google_maps.ios_key (passed to GMSServices.provideAPIKey)',
                          icon: Icons.apple_rounded,
                        ),
                        const SizedBox(height: 16),
                        _CredentialField(
                          key: const Key('input_google_maps_web_key'),
                          lockController: _googleWebLock,
                          labelText: 'Web API Key',
                          helperText:
                              'Stored in google_maps.web_key (Web Maps JavaScript API; fallback for REST if rest_key is empty)',
                          icon: Icons.language_rounded,
                        ),
                        const SizedBox(height: 16),
                        _CredentialField(
                          key: const Key('input_google_maps_rest_key'),
                          lockController: _googleRestLock,
                          labelText: 'Web Services / REST API Key',
                          helperText:
                              'Stored in google_maps.rest_key (Places, Geocoding & Directions — do NOT set HTTP referer restrictions)',
                          icon: Icons.api_rounded,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 24),

                // ── Section 3: Mapbox Access Tokens ──────────────────────────
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Expanded(
                      child: _SectionLabel('Mapbox Access Tokens'),
                    ),
                    TextButton.icon(
                      icon: Icon(
                        _obscureMapboxTokens
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                        size: 16,
                      ),
                      label: Text(
                        _obscureMapboxTokens ? 'Show Previews' : 'Hide Previews',
                      ),
                      onPressed: () {
                        setState(() {
                          _obscureMapboxTokens = !_obscureMapboxTokens;
                          _mapboxAndroidLock.setObscure(_obscureMapboxTokens);
                          _mapboxIosLock.setObscure(_obscureMapboxTokens);
                          _mapboxWebLock.setObscure(_obscureMapboxTokens);
                        });
                      },
                    ),
                  ],
                ),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        _CredentialField(
                          key: const Key('input_mapbox_android_token'),
                          lockController: _mapboxAndroidLock,
                          labelText: 'Android Access Token',
                          helperText:
                              'Stored in mapbox.android_token (pk.eyJ1...)',
                          icon: Icons.android_rounded,
                        ),
                        const SizedBox(height: 16),
                        _CredentialField(
                          key: const Key('input_mapbox_ios_token'),
                          lockController: _mapboxIosLock,
                          labelText: 'iOS Access Token',
                          helperText:
                              'Stored in mapbox.ios_token (pk.eyJ1...)',
                          icon: Icons.apple_rounded,
                        ),
                        const SizedBox(height: 16),
                        _CredentialField(
                          key: const Key('input_mapbox_web_token'),
                          lockController: _mapboxWebLock,
                          labelText: 'Web Access Token',
                          helperText:
                              'Stored in mapbox.web_token (pk.eyJ1...)',
                          icon: Icons.language_rounded,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 32),

                // ── Bottom Action Button ─────────────────────────────────────
                Center(
                  child: SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: FilledButton.icon(
                      key: const Key('map_api_keys_bottom_save_button'),
                      icon: _isSaving
                          ? const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.check_circle_outline_rounded),
                      label: Text(
                        _isSaving
                            ? 'Saving Configuration...'
                            : 'Save Configuration',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed:
                          _isSaving || _isLoading ? null : _saveConfiguration,
                    ),
                  ),
                ),
                const SizedBox(height: 32),
              ],
            ),
    );
  }
}

// ── Private Reusable UI Widgets ──────────────────────────────────────────────

class _SectionLabel extends StatelessWidget {
  final String title;

  const _SectionLabel(this.title);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(
        title,
        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
      ),
    );
  }
}

class _ProviderRadioOption extends StatelessWidget {
  final String title;
  final String subtitle;
  final String value;
  final String groupValue;
  final IconData icon;
  final Color iconColor;
  final ValueChanged<String?> onChanged;

  const _ProviderRadioOption({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.groupValue,
    required this.icon,
    required this.iconColor,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final isSelected = value == groupValue;
    final scheme = Theme.of(context).colorScheme;

    return InkWell(
      onTap: () => onChanged(value),
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected ? scheme.primary : scheme.outlineVariant,
            width: isSelected ? 2 : 1,
          ),
          color: isSelected
              ? scheme.primaryContainer.withValues(alpha: 0.25)
              : Colors.transparent,
        ),
        // Horizontal layout: Radio + Icon on the left, title/subtitle
        // in Expanded on the right — prevents mid-word breaks on narrow tiles.
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Left column: radio + icon stacked
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Radio<String>(
                  value: value,
                  groupValue: groupValue,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: onChanged,
                ),
                Icon(icon, color: iconColor, size: 20),
              ],
            ),
            const SizedBox(width: 6),
            // Right column: title + subtitle, flex-shrinks cleanly.
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CredentialField extends StatelessWidget {
  final LockedApiKeyController lockController;
  final String labelText;
  final String helperText;
  final IconData icon;

  const _CredentialField({
    super.key,
    required this.lockController,
    required this.labelText,
    required this.helperText,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return LockedApiKeyField(
      lockController: lockController,
      labelText: labelText,
      helperText: helperText,
      prefixIcon: Icon(icon),
      isDense: true,
    );
  }
}
