import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Super-Admin ONLY screen for:
/// 1. Reviewing, approving (automated Paystack payout), or rejecting (atomic refund)
///    `withdrawal_requests`.
/// 2. Live configuring `system_config/referral_settings` (`withdrawalsEnabled`,
///    `minWithdrawalAmount`, `maxWithdrawalAmount`, `withdrawalCooldownHours`,
///    `processingTimeNotice`).
/// 3. Storing/rotating the Paystack/OPay transfer secret key in the locked
///    `secure_secrets/payment_config` vault (write-only, never returned to UI).
class ReferralPayoutsScreen extends StatefulWidget {
  const ReferralPayoutsScreen({super.key});

  @override
  State<ReferralPayoutsScreen> createState() => _ReferralPayoutsScreenState();
}

class _ReferralPayoutsScreenState extends State<ReferralPayoutsScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);

  // Settings controllers
  bool _withdrawalsEnabled = true;
  final _minAmountCtrl = TextEditingController(text: '5000');
  final _maxAmountCtrl = TextEditingController(text: '500000');
  final _cooldownHoursCtrl = TextEditingController(text: '0');
  final _minReferralsForAdminCtrl = TextEditingController(text: '10');
  final _noticeCtrl = TextEditingController(
    text:
        'Payouts are processed after verification and may take up to 72 working hours to reflect in your bank account.',
  );

  // Locked Payment Secret Vault
  final _secretKeyLock = LockedApiKeyController();
  bool _secretConfigured = false;
  bool _savingSecret = false;
  bool _savingSettings = false;
  String? _busyRequestId;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  @override
  void dispose() {
    _tabs.dispose();
    _minAmountCtrl.dispose();
    _maxAmountCtrl.dispose();
    _cooldownHoursCtrl.dispose();
    _minReferralsForAdminCtrl.dispose();
    _noticeCtrl.dispose();
    _secretKeyLock.dispose();
    super.dispose();
  }

  Future<void> _loadSettings() async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('system_config')
          .doc('referral_settings')
          .get();
      final d = doc.data();
      if (d != null && mounted) {
        setState(() {
          _withdrawalsEnabled = d['withdrawalsEnabled'] != false;
          final minVal = d['minWithdrawalAmount'] ?? d['minReferralCashOutNaira'];
          if (minVal is num && minVal > 0) {
            _minAmountCtrl.text = minVal.toStringAsFixed(0);
          }
          final maxVal = d['maxWithdrawalAmount'];
          if (maxVal is num && maxVal > 0) {
            _maxAmountCtrl.text = maxVal.toStringAsFixed(0);
          }
          final cd = d['withdrawalCooldownHours'];
          if (cd is num && cd >= 0) {
            _cooldownHoursCtrl.text = cd.toStringAsFixed(0);
          }
          final minRefAdmin = d['minReferralsForAdmin'];
          if (minRefAdmin is num && minRefAdmin >= 0) {
            _minReferralsForAdminCtrl.text = minRefAdmin.toInt().toString();
          }
          final notice = (d['processingTimeNotice'] ?? '').toString().trim();
          if (notice.isNotEmpty) _noticeCtrl.text = notice;
        });
      }
      final status = await FirebaseFunctions.instance
          .httpsCallable('getPaymentSecretStatus', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
          .call<Map<String, dynamic>>({});
      if (mounted) {
        final cfg = status.data['configured'] == true;
        final preview =
            (status.data['maskedPreview']?.toString() ?? '').trim();
        _secretKeyLock.seedSaved(
          rawOrMasked: preview,
          configured: cfg,
        );
        setState(() => _secretConfigured = cfg);
      }
    } catch (e) {
      debugPrint('ReferralPayoutsScreen._loadSettings error: $e');
    }
  }

  Future<void> _saveSettings() async {
    final minAmt = double.tryParse(_minAmountCtrl.text.trim()) ?? 5000;
    final maxAmt = double.tryParse(_maxAmountCtrl.text.trim()) ?? 500000;
    final cooldown = int.tryParse(_cooldownHoursCtrl.text.trim()) ?? 0;
    final minRefAdmin =
        int.tryParse(_minReferralsForAdminCtrl.text.trim()) ?? 10;

    if (minAmt <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Minimum withdrawal amount must be greater than 0.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    setState(() => _savingSettings = true);
    try {
      await FirebaseFirestore.instance
          .collection('system_config')
          .doc('referral_settings')
          .set({
        'withdrawalsEnabled': _withdrawalsEnabled,
        'minWithdrawalAmount': minAmt,
        'minReferralCashOutNaira': minAmt,
        'maxWithdrawalAmount': maxAmt,
        'withdrawalCooldownHours': cooldown < 0 ? 0 : cooldown,
        'minReferralsForAdmin': minRefAdmin < 0 ? 0 : minRefAdmin,
        'processingTimeNotice': _noticeCtrl.text.trim(),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Referral & payout settings saved live.'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _savingSettings = false);
    }
  }

  Future<void> _saveSecretKey() async {
    final key = (_secretKeyLock.pendingNewKey ?? '').trim();
    if (key.length < 12) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a valid new Paystack/OPay transfer secret key.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    setState(() => _savingSecret = true);
    try {
      await FirebaseFunctions.instance
          .httpsCallable('savePaymentSecretConfig', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
          .call<Map<String, dynamic>>({
        'paystackSecretKey': key,
        'provider': 'paystack',
      });
      if (!mounted) return;
      _secretKeyLock.markSaved(key);
      setState(() => _secretConfigured = true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Payment transfer secret saved to locked vault.'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _savingSecret = false);
    }
  }

  Future<void> _approve(String requestId, double amount, String userName) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Approve & Disburse Payout?'),
        content: Text(
          'This will automatically transfer ₦${amount.toStringAsFixed(2)} to $userName via the configured payment gateway. This action cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Approve & Pay'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _busyRequestId = requestId);
    try {
      final res = await FirebaseFunctions.instance
          .httpsCallable(
            'approveReferralWithdrawal',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 45)),
          )
          .call<Map<String, dynamic>>({'requestId': requestId});
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Payout paid! Ref: ${res.data['transferReference'] ?? requestId}',
          ),
          backgroundColor: Colors.green,
        ),
      );
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.message ?? 'Payout failed (${e.code}).'),
          backgroundColor: Colors.red,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _busyRequestId = null);
    }
  }

  Future<void> _reject(String requestId, String userName) async {
    final reasonCtrl = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Reject Payout for $userName'),
        content: TextField(
          controller: reasonCtrl,
          maxLines: 2,
          decoration: const InputDecoration(
            labelText: 'Rejection Reason',
            hintText: 'e.g. Invalid bank account details',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.of(ctx).pop(reasonCtrl.text.trim()),
            child: const Text('Reject & Refund'),
          ),
        ],
      ),
    );
    reasonCtrl.dispose();
    if (reason == null || reason.isEmpty || !mounted) return;

    setState(() => _busyRequestId = requestId);
    try {
      await FirebaseFunctions.instance
          .httpsCallable('rejectReferralWithdrawal', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
          .call<Map<String, dynamic>>({
        'requestId': requestId,
        'reason': reason,
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Withdrawal rejected and refunded to user balance.'),
          backgroundColor: Colors.orange,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _busyRequestId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Referral Withdrawals & Payouts'),
        bottom: TabBar(
          controller: _tabs,
          tabs: const [
            Tab(icon: Icon(Icons.payments_outlined), text: 'Withdrawal Queue'),
            Tab(icon: Icon(Icons.tune_outlined), text: 'Limits & Secret Key'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabs,
        children: [
          _buildQueueTab(),
          _buildSettingsTab(),
        ],
      ),
    );
  }

  Widget _buildQueueTab() {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: FirebaseFirestore.instance
          .collection('withdrawal_requests')
          .orderBy('createdAt', descending: true)
          .limit(100)
          .snapshots(),
      builder: (context, snap) {
        if (snap.connectionState == ConnectionState.waiting && !snap.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final docs = snap.data?.docs ?? const [];
        if (docs.isEmpty) {
          return const Center(
            child: Text('No referral withdrawal requests yet.'),
          );
        }
        return ListView.separated(
          padding: const EdgeInsets.all(16),
          itemCount: docs.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, idx) {
            final doc = docs[idx];
            final d = doc.data();
            final status = (d['status'] ?? 'pending').toString().toLowerCase();
            final amount = (d['amount'] as num?)?.toDouble() ?? 0.0;
            final userName = (d['userName'] ?? 'SeSe Member').toString();
            final userEmail = (d['userEmail'] ?? '').toString();
            final bankName = (d['bankName'] ?? '').toString();
            final acctNum = (d['accountNumber'] ?? '').toString();
            final acctName = (d['accountName'] ?? '').toString();
            final isPending = status == 'pending';
            final busy = _busyRequestId == doc.id;

            Color badgeColor = Colors.amber.shade800;
            if (status == 'paid') badgeColor = Colors.green.shade700;
            if (status == 'rejected' || status == 'failed') {
              badgeColor = Colors.red.shade700;
            }

            return Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '₦${amount.toStringAsFixed(2)} — $userName',
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: badgeColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            status.toUpperCase(),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                              color: badgeColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '$bankName • $acctNum • $acctName',
                      style: const TextStyle(fontSize: 13),
                    ),
                    if (userEmail.isNotEmpty)
                      Text(
                        userEmail,
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    if ((d['transferReference'] ?? '').toString().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'Ref: ${d['transferReference']}',
                          style: const TextStyle(
                              fontSize: 11.5, color: Colors.green),
                        ),
                      ),
                    if ((d['rejectionReason'] ?? d['failureReason'] ?? '')
                        .toString()
                        .isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'Reason: ${d['rejectionReason'] ?? d['failureReason']}',
                          style:
                              const TextStyle(fontSize: 11.5, color: Colors.red),
                        ),
                      ),
                    if (isPending) ...[
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              icon: const Icon(Icons.close, size: 16),
                              label: const Text('Reject & Refund'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.red,
                              ),
                              onPressed: busy
                                  ? null
                                  : () => _reject(doc.id, userName),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: FilledButton.icon(
                              icon: busy
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2, color: Colors.white),
                                    )
                                  : const Icon(Icons.check_circle_outline,
                                      size: 16),
                              label: Text(busy ? 'Paying...' : 'Approve & Pay'),
                              style: FilledButton.styleFrom(
                                backgroundColor: Colors.green.shade700,
                              ),
                              onPressed: busy
                                  ? null
                                  : () => _approve(doc.id, amount, userName),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildSettingsTab() {
    final scheme = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Payment Gateway Transfer Secret Key',
                        style: TextStyle(
                            fontSize: 14.5, fontWeight: FontWeight.bold),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: _secretConfigured
                            ? Colors.green.withValues(alpha: 0.14)
                            : Colors.orange.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _secretConfigured ? 'Configured ✓' : 'Not Set',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          color: _secretConfigured
                              ? Colors.green.shade800
                              : Colors.orange.shade900,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Stored strictly in secure_secrets/payment_config (Super Admin write-only, never returned to clients or audit logs).',
                  style: TextStyle(
                      fontSize: 11.5, color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 10),
                LockedApiKeyField(
                  key: const Key('referral_payout_secret_key_field'),
                  lockController: _secretKeyLock,
                  labelText: 'Paystack / OPay Transfer Secret Key',
                  hintText: 'sk_live_...',
                  filled: true,
                  fillColor: scheme.surfaceContainerHighest,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.lock_outline),
                    label: Text(_savingSecret
                        ? 'Saving...'
                        : 'Save Payment Secret Key'),
                    onPressed: _savingSecret ? null : _saveSecretKey,
                  ),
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
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Enable Web Referral Withdrawals',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: const Text(
                    'Controls whether verified users can submit withdrawal requests on web.',
                  ),
                  value: _withdrawalsEnabled,
                  onChanged: (v) => setState(() => _withdrawalsEnabled = v),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _minAmountCtrl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Minimum Withdrawal Amount (₦)',
                    helperText: 'Default: ₦5,000. Updates live across all apps.',
                    filled: true,
                    fillColor: scheme.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _maxAmountCtrl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Max Per-Request Withdrawal Cap (₦)',
                    filled: true,
                    fillColor: scheme.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _cooldownHoursCtrl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Cooldown Between Requests (Hours, 0 = none)',
                    filled: true,
                    fillColor: scheme.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _minReferralsForAdminCtrl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: 'Minimum Referrals to Apply as Admin / Agent',
                    helperText:
                        'Default: 10. Users must refer at least this many people before they can submit the Admin application form (0 = no minimum).',
                    filled: true,
                    fillColor: scheme.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _noticeCtrl,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: 'Processing Time Notice (shown to users)',
                    filled: true,
                    fillColor: scheme.surfaceContainerHighest,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  height: 46,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.save_outlined),
                    label: Text(_savingSettings
                        ? 'Saving...'
                        : 'Save Referral & Payout Settings'),
                    onPressed: _savingSettings ? null : _saveSettings,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
