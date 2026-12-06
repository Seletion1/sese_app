import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../verification/presentation/ai_approved_audit_screen.dart';

/// Super Admin & Staff configuration screen for the Automated AI First-Pass
/// KYC & Document Verification Pipeline ("Approve-or-Escalate, Never Auto-Reject").
class AiVerificationConfigScreen extends StatefulWidget {
  const AiVerificationConfigScreen({super.key});

  @override
  State<AiVerificationConfigScreen> createState() =>
      _AiVerificationConfigScreenState();
}

class _AiVerificationConfigScreenState
    extends State<AiVerificationConfigScreen> {
  final _geminiKeyLock = LockedApiKeyController();
  bool _keyConfigured = false;
  bool _loading = true;
  bool _saving = false;

  bool _autoApproveEnabled = true;
  double _confidenceThreshold = 0.90;
  String _selectedModel = 'gemini-2.5-flash';
  bool _useVertexFallback = true;

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  @override
  void dispose() {
    _geminiKeyLock.dispose();
    super.dispose();
  }

  Future<void> _loadStatus() async {
    setState(() => _loading = true);
    try {
      final callable = FirebaseFunctions.instance
          .httpsCallable('getAiVerificationConfigStatus');
      final res = await callable.call();
      final data = Map<String, dynamic>.from(res.data as Map);
      final config = data['config'] is Map
          ? Map<String, dynamic>.from(data['config'] as Map)
          : <String, dynamic>{};

      if (!mounted) return;
      setState(() {
        _keyConfigured = data['configured'] == true;
        final preview = (data['keyPreview'] ?? '').toString().trim();
        _geminiKeyLock.seedSaved(
          rawOrMasked: preview,
          configured: _keyConfigured,
        );
        _autoApproveEnabled = config['autoApproveEnabled'] != false;
        final conf = config['confidenceThreshold'];
        if (conf is num) {
          _confidenceThreshold = conf.toDouble().clamp(0.80, 0.99);
        }
        final model = (config['model'] ?? '').toString().trim();
        if (model == 'gemini-2.5-flash' || model == 'gemini-2.5-pro') {
          _selectedModel = model;
        }
        _useVertexFallback = config['useVertexFallback'] != false;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to load AI verification config: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final newKey = _geminiKeyLock.pendingNewKey?.trim();
      final callable =
          FirebaseFunctions.instance.httpsCallable('saveAiVerificationConfig');
      final res = await callable.call({
        'autoApproveEnabled': _autoApproveEnabled,
        'confidenceThreshold':
            double.parse(_confidenceThreshold.toStringAsFixed(2)),
        'model': _selectedModel,
        'useVertexFallback': _useVertexFallback,
        if (newKey != null && newKey.isNotEmpty) 'geminiApiKey': newKey,
      });

      final data = Map<String, dynamic>.from(res.data as Map);
      if (!mounted) return;
      setState(() {
        if (data['configured'] is bool) {
          _keyConfigured = data['configured'] == true;
        }
        if (newKey != null && newKey.isNotEmpty) {
          _geminiKeyLock.markSaved(newKey);
        } else {
          final preview = (data['keyPreview'] ?? '').toString().trim();
          if (preview.isNotEmpty) {
            _geminiKeyLock.seedSaved(
              rawOrMasked: preview,
              configured: _keyConfigured,
            );
          }
        }
      });

      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('AI Auto-Verification settings saved!'),
          backgroundColor: Color(0xFF059669),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to save AI settings: $e'),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pct = (_confidenceThreshold * 100).round();
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI Auto-Verification (KYC & Docs)'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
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
                          'Approve-or-Escalate Policy: Gemini Multimodal AI inspects live selfies, NIN/ID cards, vehicle plates, and document expiry dates. Clear 100% matches auto-approve immediately. Anything uncertain, blurry, mismatched, or expired NEVER auto-rejects — it escalates to your Human Verification Queue with exact findings.',
                          style: TextStyle(fontSize: 12.5, height: 1.45),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text(
                            'Enable AI Auto-Approval',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                          subtitle: const Text(
                            'Master kill-switch. Turn OFF anytime to route 100% of submissions to human admins.',
                            style: TextStyle(fontSize: 12),
                          ),
                          value: _autoApproveEnabled,
                          onChanged: (v) =>
                              setState(() => _autoApproveEnabled = v),
                        ),
                        const Divider(height: 24),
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
                          'Gemini Multimodal Model',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 6),
                        DropdownButtonFormField<String>(
                          initialValue: _selectedModel,
                          decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: 'gemini-2.5-flash',
                              child: Text('gemini-2.5-flash (Fast & Low Cost)'),
                            ),
                            DropdownMenuItem(
                              value: 'gemini-2.5-pro',
                              child: Text('gemini-2.5-pro (Highest Precision)'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v != null) setState(() => _selectedModel = v);
                          },
                        ),
                        const SizedBox(height: 12),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text(
                            'Vertex AI Service Account Fallback',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: const Text(
                            'Use Firebase Admin service account credentials automatically if no Gemini API key is stored below.',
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
                const SizedBox(height: 16),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.vpn_key_outlined,
                                color: AppColors.seseGold),
                            const SizedBox(width: 8),
                            const Expanded(
                              child: Text(
                                'Gemini AI API Key (Optional Vault)',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                ),
                              ),
                            ),
                            Chip(
                              label: Text(
                                _keyConfigured ? 'Configured' : 'Using Vertex',
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Stored strictly server-side in secure_secrets/ai_verification_config. Only First-4 / Last-4 preview is ever displayed.',
                          style: TextStyle(fontSize: 12, color: Colors.grey),
                        ),
                        const SizedBox(height: 12),
                        LockedApiKeyField(
                          lockController: _geminiKeyLock,
                          labelText: 'Gemini API Key',
                          hintText: 'AIza... (leave blank to keep existing)',
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  height: 48,
                  child: ElevatedButton.icon(
                    icon: _saving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.save_outlined),
                    label: Text(
                      _saving ? 'Saving...' : 'Save AI Verification Settings',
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
