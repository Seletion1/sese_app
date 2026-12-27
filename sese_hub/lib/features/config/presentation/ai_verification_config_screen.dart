import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../verification/presentation/ai_approved_audit_screen.dart';

/// Super Admin **AI Control Center** (`system_config/ai_settings`).
///
/// Manages unified Gemini API key routing (Shared single key vs. separate keys
/// for Support Chat and KYC Document Verification), per-service AI toggles,
/// model selection (default `gemini-3.5-flash-lite`), and editable backend
/// system prompts/instructions.
class AiVerificationConfigScreen extends StatefulWidget {
  const AiVerificationConfigScreen({super.key});

  @override
  State<AiVerificationConfigScreen> createState() =>
      _AiVerificationConfigScreenState();
}

class _AiVerificationConfigScreenState
    extends State<AiVerificationConfigScreen> {
  static const List<String> _supportedModels = [
    'gemini-3.5-flash-lite',
    'gemini-4-hydrogen',
    'gemini-2.5-flash-lite',
    'gemini-2.5-flash',
    'gemini-2.5-pro',
  ];

  final _sharedKeyLock = LockedApiKeyController();
  final _supportKeyLock = LockedApiKeyController();
  final _kycKeyLock = LockedApiKeyController();

  final _supportPromptCtrl = TextEditingController();
  final _kycPromptCtrl = TextEditingController();

  bool _loading = true;
  bool _saving = false;
  String? _accessError;

  bool _useSharedApiKey = true;
  bool _sharedKeyConfigured = false;
  bool _supportKeyConfigured = false;
  bool _kycKeyConfigured = false;

  bool _supportAiEnabled = true;
  String _supportModelId = 'gemini-3.5-flash-lite';

  bool _kycAiEnabled = true;
  String _kycModelId = 'gemini-3.5-flash-lite';
  double _confidenceThreshold = 0.90;
  bool _useVertexFallback = true;

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  @override
  void dispose() {
    _sharedKeyLock.dispose();
    _supportKeyLock.dispose();
    _kycKeyLock.dispose();
    _supportPromptCtrl.dispose();
    _kycPromptCtrl.dispose();
    super.dispose();
  }

  String _normalizeModel(dynamic raw) {
    final candidate = (raw ?? '').toString().trim();
    return _supportedModels.contains(candidate)
        ? candidate
        : 'gemini-3.5-flash-lite';
  }

  Future<void> _loadStatus() async {
    setState(() {
      _loading = true;
      _accessError = null;
    });
    try {
      final callable = FirebaseFunctions.instance
          .httpsCallable('getAiControlCenterConfig', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
      final res = await callable.call();
      final data = Map<String, dynamic>.from(res.data as Map);
      final settings = data['settings'] is Map
          ? Map<String, dynamic>.from(data['settings'] as Map)
          : <String, dynamic>{};
      final keys = data['keys'] is Map
          ? Map<String, dynamic>.from(data['keys'] as Map)
          : <String, dynamic>{};

      if (!mounted) return;
      setState(() {
        _useSharedApiKey = settings['useSharedApiKey'] != false;

        _supportAiEnabled = settings['supportAiEnabled'] != false;
        _supportModelId = _normalizeModel(settings['supportModelId']);
        _supportPromptCtrl.text =
            (settings['supportSystemPrompt'] ?? '').toString();

        _kycAiEnabled = settings['kycAiEnabled'] != false;
        _kycModelId = _normalizeModel(settings['kycModelId']);
        _kycPromptCtrl.text =
            (settings['kycSystemPrompt'] ?? '').toString();

        final conf = settings['confidenceThreshold'];
        if (conf is num) {
          _confidenceThreshold = conf.toDouble().clamp(0.80, 0.99);
        }
        _useVertexFallback = settings['useVertexFallback'] != false;

        _sharedKeyConfigured = keys['sharedConfigured'] == true;
        _sharedKeyLock.seedSaved(
          rawOrMasked: (keys['sharedKeyPreview'] ?? '').toString().trim(),
          configured: _sharedKeyConfigured,
        );
        _supportKeyConfigured = keys['supportConfigured'] == true;
        _supportKeyLock.seedSaved(
          rawOrMasked: (keys['supportKeyPreview'] ?? '').toString().trim(),
          configured: _supportKeyConfigured,
        );
        _kycKeyConfigured = keys['kycConfigured'] == true;
        _kycKeyLock.seedSaved(
          rawOrMasked: (keys['kycKeyPreview'] ?? '').toString().trim(),
          configured: _kycKeyConfigured,
        );
      });
    } on FirebaseFunctionsException catch (e) {
      if (mounted) {
        setState(() {
          _accessError = e.code == 'permission-denied'
              ? 'Super Admin access required to view or edit AI Control Center credentials.'
              : 'Failed to load AI Control Center settings: ${e.message ?? e.code}';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _accessError = 'Failed to load AI Control Center settings: $e';
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final newSharedKey = _sharedKeyLock.pendingNewKey?.trim();
      final newSupportKey = _supportKeyLock.pendingNewKey?.trim();
      final newKycKey = _kycKeyLock.pendingNewKey?.trim();

      final callable =
          FirebaseFunctions.instance.httpsCallable('saveAiControlCenterConfig', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
      final res = await callable.call({
        'useSharedApiKey': _useSharedApiKey,
        'supportAiEnabled': _supportAiEnabled,
        'supportModelId': _supportModelId,
        'supportSystemPrompt': _supportPromptCtrl.text.trim(),
        'kycAiEnabled': _kycAiEnabled,
        'kycModelId': _kycModelId,
        'kycSystemPrompt': _kycPromptCtrl.text.trim(),
        'confidenceThreshold':
            double.parse(_confidenceThreshold.toStringAsFixed(2)),
        'useVertexFallback': _useVertexFallback,
        if (newSharedKey != null && newSharedKey.isNotEmpty)
          'sharedGeminiApiKey': newSharedKey,
        if (newSupportKey != null && newSupportKey.isNotEmpty)
          'supportGeminiApiKey': newSupportKey,
        if (newKycKey != null && newKycKey.isNotEmpty)
          'kycGeminiApiKey': newKycKey,
      });

      final data = Map<String, dynamic>.from(res.data as Map);
      final keys = data['keys'] is Map
          ? Map<String, dynamic>.from(data['keys'] as Map)
          : <String, dynamic>{};

      if (!mounted) return;
      setState(() {
        _sharedKeyConfigured = keys['sharedConfigured'] == true;
        if (newSharedKey != null && newSharedKey.isNotEmpty) {
          _sharedKeyLock.markSaved(newSharedKey);
        } else {
          _sharedKeyLock.seedSaved(
            rawOrMasked: (keys['sharedKeyPreview'] ?? '').toString().trim(),
            configured: _sharedKeyConfigured,
          );
        }

        _supportKeyConfigured = keys['supportConfigured'] == true;
        if (newSupportKey != null && newSupportKey.isNotEmpty) {
          _supportKeyLock.markSaved(newSupportKey);
        } else {
          _supportKeyLock.seedSaved(
            rawOrMasked: (keys['supportKeyPreview'] ?? '').toString().trim(),
            configured: _supportKeyConfigured,
          );
        }

        _kycKeyConfigured = keys['kycConfigured'] == true;
        if (newKycKey != null && newKycKey.isNotEmpty) {
          _kycKeyLock.markSaved(newKycKey);
        } else {
          _kycKeyLock.seedSaved(
            rawOrMasked: (keys['kycKeyPreview'] ?? '').toString().trim(),
            configured: _kycKeyConfigured,
          );
        }
      });

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('AI Control Center settings saved to system_config/ai_settings!'),
          backgroundColor: Color(0xFF059669),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(FriendlyErrorMapper.format(e)),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  String _modelDisplayLabel(String model) {
    switch (model) {
      case 'gemini-3.5-flash-lite':
        return 'gemini-3.5-flash-lite (Default • Fast & Low Cost)';
      case 'gemini-4-hydrogen':
        return 'gemini-4-hydrogen (Automatic Rate-Limit Fallback)';
      case 'gemini-2.5-flash-lite':
        return 'gemini-2.5-flash-lite';
      case 'gemini-2.5-flash':
        return 'gemini-2.5-flash';
      case 'gemini-2.5-pro':
        return 'gemini-2.5-pro (Highest Precision)';
      default:
        return model;
    }
  }

  @override
  Widget build(BuildContext context) {
    final pct = (_confidenceThreshold * 100).round();
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI Control Center (Support & KYC)'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _accessError != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.lock_outline,
                            size: 52, color: Colors.redAccent),
                        const SizedBox(height: 12),
                        Text(
                          _accessError!,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 14),
                        ),
                        const SizedBox(height: 16),
                        OutlinedButton(
                          onPressed: _loadStatus,
                          child: const Text('Retry'),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFFBEB),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFF59E0B)),
                      ),
                      child: const Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(Icons.auto_awesome, color: Color(0xFFC2850A)),
                          SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Unified AI Control Center (Super Admins Only): Credentials, model IDs, and system instructions are stored strictly in system_config/ai_settings. Client apps cannot read keys or prompts directly; only First-4 / Last-4 previews are shown below.',
                              style: TextStyle(fontSize: 12.5, height: 1.45),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),

                    // 1. API KEY MODE SWITCH (SHARED VS SEPARATE)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: const [
                                Icon(Icons.vpn_key_outlined,
                                    color: AppColors.seseGold),
                                SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    'Gemini API Key Routing',
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 15,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            SwitchListTile.adaptive(
                              key: const Key('use_shared_api_key_switch'),
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Use Same Gemini API Key for Both Support Chat & KYC Verification',
                                style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                ),
                              ),
                              subtitle: Text(
                                _useSharedApiKey
                                    ? 'ON — One Shared API Key powers both Support Chat and KYC Verification.'
                                    : 'OFF — Independent API keys and free-tier quotas per service.',
                                style: const TextStyle(fontSize: 12),
                              ),
                              value: _useSharedApiKey,
                              onChanged: (v) =>
                                  setState(() => _useSharedApiKey = v),
                            ),
                            const SizedBox(height: 10),
                            if (_useSharedApiKey) ...[
                              Row(
                                children: [
                                  const Expanded(
                                    child: Text(
                                      'Shared Gemini API Key',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                  Chip(
                                    label: Text(
                                      _sharedKeyConfigured
                                          ? 'Configured'
                                          : 'Env Fallback',
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              LockedApiKeyField(
                                lockController: _sharedKeyLock,
                                labelText: 'Shared Gemini API Key',
                                hintText:
                                    'AIza... (blank keeps saved key / env fallback)',
                              ),
                            ] else ...[
                              Row(
                                children: [
                                  const Expanded(
                                    child: Text(
                                      'Support Chat Gemini API Key',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                  Chip(
                                    label: Text(
                                      _supportKeyConfigured
                                          ? 'Configured'
                                          : 'Env Fallback',
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              LockedApiKeyField(
                                lockController: _supportKeyLock,
                                labelText: 'Support Chat Gemini API Key',
                                hintText: 'AIza... (for Support Chat quota)',
                              ),
                              const SizedBox(height: 14),
                              Row(
                                children: [
                                  const Expanded(
                                    child: Text(
                                      'KYC Verification Gemini API Key',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                  Chip(
                                    label: Text(
                                      _kycKeyConfigured
                                          ? 'Configured'
                                          : 'Env Fallback',
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              LockedApiKeyField(
                                lockController: _kycKeyLock,
                                labelText: 'KYC Verification Gemini API Key',
                                hintText: 'AIza... (for KYC Vision quota)',
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // 2. AI SUPPORT CHAT CONTROLS
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: const [
                                Icon(Icons.support_agent_rounded,
                                    color: AppColors.seseGold),
                                SizedBox(width: 8),
                                Text(
                                  'AI Support Chat Controls',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 15,
                                  ),
                                ),
                              ],
                            ),
                            SwitchListTile.adaptive(
                              key: const Key('support_ai_enabled_switch'),
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Enable AI Support Chat',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                              subtitle: const Text(
                                'Answers new customer & driver messages via live Gemini AI using the backend instructions below.',
                                style: TextStyle(fontSize: 12),
                              ),
                              value: _supportAiEnabled,
                              onChanged: (v) =>
                                  setState(() => _supportAiEnabled = v),
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              'Support Model ID',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(height: 6),
                            DropdownButtonFormField<String>(
                              initialValue: _supportModelId,
                              decoration: const InputDecoration(
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                              items: _supportedModels
                                  .map(
                                    (m) => DropdownMenuItem(
                                      value: m,
                                      child: Text(_modelDisplayLabel(m)),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (v) {
                                if (v != null) {
                                  setState(() => _supportModelId = v);
                                }
                              },
                            ),
                            const SizedBox(height: 14),
                            const Text(
                              'Support System Instructions (Backend Knowledge Base & Rules)',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(height: 6),
                            TextFormField(
                              controller: _supportPromptCtrl,
                              maxLines: 6,
                              minLines: 4,
                              decoration: const InputDecoration(
                                border: OutlineInputBorder(),
                                hintText:
                                    'Enter SeSe support knowledge base, tone, and escalation rules...',
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // 3. AI KYC DOCUMENT VERIFICATION CONTROLS
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: const [
                                Icon(Icons.verified_user_outlined,
                                    color: AppColors.seseGold),
                                SizedBox(width: 8),
                                Text(
                                  'AI KYC Document Verification Controls',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 15,
                                  ),
                                ),
                              ],
                            ),
                            SwitchListTile.adaptive(
                              key: const Key('kyc_ai_enabled_switch'),
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Enable AI KYC Verification',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                              subtitle: const Text(
                                'Approve-or-Escalate Policy: clear matches auto-approve; uncertain/expired/mismatched items escalate to pending_human_review (never auto-reject).',
                                style: TextStyle(fontSize: 12),
                              ),
                              value: _kycAiEnabled,
                              onChanged: (v) =>
                                  setState(() => _kycAiEnabled = v),
                            ),
                            const Divider(height: 20),
                            const Text(
                              'KYC Model ID',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(height: 6),
                            DropdownButtonFormField<String>(
                              initialValue: _kycModelId,
                              decoration: const InputDecoration(
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                              items: _supportedModels
                                  .map(
                                    (m) => DropdownMenuItem(
                                      value: m,
                                      child: Text(_modelDisplayLabel(m)),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (v) {
                                if (v != null) {
                                  setState(() => _kycModelId = v);
                                }
                              },
                            ),
                            const SizedBox(height: 14),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Text(
                                  'Minimum Overall Confidence Threshold',
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13,
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF3C7),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '$pct%',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFFC2850A),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Slider(
                              value: _confidenceThreshold,
                              min: 0.80,
                              max: 0.99,
                              divisions: 19,
                              label: '$pct%',
                              activeColor: AppColors.seseGold,
                              onChanged: (v) =>
                                  setState(() => _confidenceThreshold = v),
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              'KYC Verification Instructions (Document Inspection Rules)',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(height: 6),
                            TextFormField(
                              controller: _kycPromptCtrl,
                              maxLines: 6,
                              minLines: 4,
                              decoration: const InputDecoration(
                                border: OutlineInputBorder(),
                                hintText:
                                    'Enter KYC inspection rules and escalation criteria...',
                              ),
                            ),
                            const SizedBox(height: 10),
                            SwitchListTile.adaptive(
                              contentPadding: EdgeInsets.zero,
                              title: const Text(
                                'Vertex AI Service Account Fallback',
                                style: TextStyle(fontWeight: FontWeight.w600),
                              ),
                              subtitle: const Text(
                                'Use Firebase Admin service account if no Gemini API key is configured above.',
                                style: TextStyle(fontSize: 12),
                              ),
                              value: _useVertexFallback,
                              onChanged: (v) =>
                                  setState(() => _useVertexFallback = v),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 20),
                    SizedBox(
                      height: 48,
                      child: ElevatedButton.icon(
                        key: const Key('save_ai_control_center_btn'),
                        icon: _saving
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2),
                              )
                            : const Icon(Icons.save_outlined),
                        label: Text(
                          _saving
                              ? 'Saving...'
                              : 'Save AI Control Center Settings',
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.seseGold,
                          foregroundColor: Colors.black,
                        ),
                        onPressed: _saving ? null : _save,
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: 46,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.fact_check_outlined),
                        label: const Text('Open AI Auto-Approval Audit List'),
                        onPressed: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const AiApprovedAuditScreen(),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}
