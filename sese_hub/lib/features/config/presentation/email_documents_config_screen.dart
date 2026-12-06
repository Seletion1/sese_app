import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Super Admin configuration screen for Automated Email & 1-Page PDF Statements:
/// 1. Masked Resend API Key stored strictly in `secure_secrets/resend_config`
///    (never exposed back to UI, never logged to `admin_audit_logs`).
/// 2. Live editable global branding + all 3 document templates stored in
///    `system_config/email_documents` with complete production defaults.
/// 3. Live Preview card + 3 test email dispatch triggers (`trip_receipt`,
///    `driver_weekly`, `customer_weekly`).
class EmailDocumentsConfigScreen extends StatefulWidget {
  const EmailDocumentsConfigScreen({super.key});

  @override
  State<EmailDocumentsConfigScreen> createState() =>
      _EmailDocumentsConfigScreenState();
}

class _EmailDocumentsConfigScreenState
    extends State<EmailDocumentsConfigScreen> {
  // Secret Key Management (never reads raw key back; eye toggle shows First-4/Last-4 only)
  final _resendKeyLock = LockedApiKeyController();
  bool _resendConfigured = false;
  bool _savingKey = false;

  // Global Sender & Branding
  final _senderNameCtrl = TextEditingController(text: 'SESE TECHNOLOGY LTD');
  final _senderEmailCtrl = TextEditingController(text: 'noreply@sesetech.com');
  final _replyToCtrl = TextEditingController(text: 'support@sesetech.com');
  final _companyNameCtrl = TextEditingController(text: 'SESE TECHNOLOGY LTD');
  final _rcNumberCtrl = TextEditingController(text: 'RC Number: 9991126');
  final _websiteCtrl = TextEditingController(text: 'www.sesetech.com');
  final _taglineCtrl =
      TextEditingController(text: 'Connect. Simply. Seamlessly.');

  // 1. Customer Instant Trip Receipt
  bool _tripReceiptEnabled = true;
  final _tripTitleCtrl = TextEditingController(
      text: 'OFFICIAL TRIP RECEIPT & VERIFICATION CERTIFICATE');
  final _tripBadgeCtrl = TextEditingController(text: 'VERIFIED COMPLETED TRIP');
  final _tripSubjectCtrl = TextEditingController(
      text: 'Your SeSe Ride Trip Receipt — {{tripRef}} (Verified Completed)');
  final _tripBodyCtrl = TextEditingController(
      text:
          'Thank you for riding with SeSe Ride. Your official completed trip receipt and verification certificate is displayed below, and a downloadable 1-page PDF copy is also attached for your records.');
  final _tripFooterCtrl = TextEditingController(
      text:
          'This receipt certifies that the trip above was completed on the SeSe Ride platform. For billing inquiries, reply to support@sesetech.com.');

  // 2. Driver Weekly Statement
  bool _driverWeeklyEnabled = true;
  final _driverTitleCtrl = TextEditingController(
      text: 'WEEKLY DRIVER EARNINGS & PERFORMANCE STATEMENT');
  final _driverSubjectCtrl = TextEditingController(
      text:
          'Your Weekly SeSe Driver Statement ({{weekRange}}) — Net Earned: {{netEarnings}}');
  final _driverBodyCtrl = TextEditingController(
      text:
          'Here is your weekly SeSe Ride driver earnings, platform commission, and performance statement for {{weekRange}}. Your full statement is displayed below, with a 1-page PDF copy attached.');
  final _driverFooterCtrl = TextEditingController(
      text:
          'Figures reflect completed trips in your local Monday–Sunday cycle. Commission rates follow active SeSe Hub regional settings.');

  // 3. Customer Weekly Summary
  bool _customerWeeklyEnabled = true;
  final _customerTitleCtrl =
      TextEditingController(text: 'WEEKLY CUSTOMER RIDE & ACTIVITY SUMMARY');
  final _customerSubjectCtrl = TextEditingController(
      text:
          'Your Weekly SeSe Ride Summary ({{weekRange}}) — {{completedTrips}} Completed Trips');
  final _customerBodyCtrl = TextEditingController(
      text:
          'Here is your weekly SeSe Ride trip and spend summary for {{weekRange}}. Your full statement is shown below, and a 1-page branded PDF copy is attached.');
  final _customerFooterCtrl = TextEditingController(
      text:
          'Summary covers your completed and cancelled trips during your local Monday–Sunday cycle. Reply to support@sesetech.com for assistance.');

  // Test Email Recipient
  final _testRecipientCtrl = TextEditingController();
  bool _loading = true;
  bool _savingTemplates = false;
  String? _sendingTestType;

  @override
  void initState() {
    super.initState();
    _testRecipientCtrl.text =
        FirebaseAuth.instance.currentUser?.email ?? '';
    _loadAll();
  }

  @override
  void dispose() {
    _resendKeyLock.dispose();
    for (final c in [
      _senderNameCtrl,
      _senderEmailCtrl,
      _replyToCtrl,
      _companyNameCtrl,
      _rcNumberCtrl,
      _websiteCtrl,
      _taglineCtrl,
      _tripTitleCtrl,
      _tripBadgeCtrl,
      _tripSubjectCtrl,
      _tripBodyCtrl,
      _tripFooterCtrl,
      _driverTitleCtrl,
      _driverSubjectCtrl,
      _driverBodyCtrl,
      _driverFooterCtrl,
      _customerTitleCtrl,
      _customerSubjectCtrl,
      _customerBodyCtrl,
      _customerFooterCtrl,
      _testRecipientCtrl,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadAll() async {
    try {
      final docFuture =
          FirebaseFirestore.instance.doc('system_config/email_documents').get();
      final statusFuture = FirebaseFunctions.instance
          .httpsCallable('getResendSecretStatus')
          .call<Map<String, dynamic>>({})
          .then<HttpsCallableResult<Map<String, dynamic>>?>((r) => r)
          .catchError((_) => null);

      final doc = await docFuture;
      final statusRes = await statusFuture;

      final data = doc.data();
      if (data != null && mounted) {
        String s(String k, String fb) {
          final v = (data[k] ?? '').toString().trim();
          return v.isNotEmpty ? v : fb;
        }

        _senderNameCtrl.text = s('senderName', _senderNameCtrl.text);
        _senderEmailCtrl.text = s('senderEmail', _senderEmailCtrl.text);
        _replyToCtrl.text = s('replyToEmail', _replyToCtrl.text);
        _companyNameCtrl.text = s('companyName', _companyNameCtrl.text);
        _rcNumberCtrl.text = s('rcNumber', _rcNumberCtrl.text);
        _websiteCtrl.text = s('website', _websiteCtrl.text);
        _taglineCtrl.text = s('tagline', _taglineCtrl.text);

        _tripReceiptEnabled = data['tripReceiptEnabled'] != false;
        _tripTitleCtrl.text = s('tripReceiptTitle', _tripTitleCtrl.text);
        _tripBadgeCtrl.text = s('tripReceiptBadge', _tripBadgeCtrl.text);
        _tripSubjectCtrl.text = s('tripReceiptSubject', _tripSubjectCtrl.text);
        _tripBodyCtrl.text = s('tripReceiptEmailBody', _tripBodyCtrl.text);
        _tripFooterCtrl.text = s('tripReceiptFooterNote', _tripFooterCtrl.text);

        _driverWeeklyEnabled = data['driverWeeklyEnabled'] != false;
        _driverTitleCtrl.text = s('driverWeeklyTitle', _driverTitleCtrl.text);
        _driverSubjectCtrl.text =
            s('driverWeeklySubject', _driverSubjectCtrl.text);
        _driverBodyCtrl.text =
            s('driverWeeklyEmailBody', _driverBodyCtrl.text);
        _driverFooterCtrl.text =
            s('driverWeeklyFooterNote', _driverFooterCtrl.text);

        _customerWeeklyEnabled = data['customerWeeklyEnabled'] != false;
        _customerTitleCtrl.text =
            s('customerWeeklyTitle', _customerTitleCtrl.text);
        _customerSubjectCtrl.text =
            s('customerWeeklySubject', _customerSubjectCtrl.text);
        _customerBodyCtrl.text =
            s('customerWeeklyEmailBody', _customerBodyCtrl.text);
        _customerFooterCtrl.text =
            s('customerWeeklyFooterNote', _customerFooterCtrl.text);
      }

      if (statusRes != null && mounted) {
        final cfg = statusRes.data['configured'] == true;
        final preview =
            (statusRes.data['maskedPreview']?.toString() ?? '').trim();
        _resendConfigured = cfg;
        _resendKeyLock.seedSaved(
          rawOrMasked: preview,
          configured: cfg,
        );
      }
    } catch (e) {
      debugPrint('EmailDocumentsConfigScreen._loadAll error: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _saveResendKey() async {
    final key = (_resendKeyLock.pendingNewKey ?? '').trim();
    if (key.length < 10) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter a valid new Resend API key (re_...).'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    setState(() => _savingKey = true);
    try {
      await FirebaseFunctions.instance
          .httpsCallable('saveResendSecretConfig')
          .call<Map<String, dynamic>>({'apiKey': key});
      if (!mounted) return;
      _resendKeyLock.markSaved(key);
      setState(() => _resendConfigured = true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Resend API Key saved securely to locked vault.'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to save Resend key: $e'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _savingKey = false);
    }
  }

  Future<void> _saveTemplates() async {
    setState(() => _savingTemplates = true);
    try {
      await FirebaseFirestore.instance.doc('system_config/email_documents').set({
        'senderName': _senderNameCtrl.text.trim(),
        'senderEmail': _senderEmailCtrl.text.trim(),
        'replyToEmail': _replyToCtrl.text.trim(),
        'companyName': _companyNameCtrl.text.trim(),
        'rcNumber': _rcNumberCtrl.text.trim(),
        'website': _websiteCtrl.text.trim(),
        'tagline': _taglineCtrl.text.trim(),
        'tripReceiptEnabled': _tripReceiptEnabled,
        'tripReceiptTitle': _tripTitleCtrl.text.trim(),
        'tripReceiptBadge': _tripBadgeCtrl.text.trim(),
        'tripReceiptSubject': _tripSubjectCtrl.text.trim(),
        'tripReceiptEmailBody': _tripBodyCtrl.text.trim(),
        'tripReceiptFooterNote': _tripFooterCtrl.text.trim(),
        'driverWeeklyEnabled': _driverWeeklyEnabled,
        'driverWeeklyTitle': _driverTitleCtrl.text.trim(),
        'driverWeeklySubject': _driverSubjectCtrl.text.trim(),
        'driverWeeklyEmailBody': _driverBodyCtrl.text.trim(),
        'driverWeeklyFooterNote': _driverFooterCtrl.text.trim(),
        'customerWeeklyEnabled': _customerWeeklyEnabled,
        'customerWeeklyTitle': _customerTitleCtrl.text.trim(),
        'customerWeeklySubject': _customerSubjectCtrl.text.trim(),
        'customerWeeklyEmailBody': _customerBodyCtrl.text.trim(),
        'customerWeeklyFooterNote': _customerFooterCtrl.text.trim(),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Email & PDF document templates saved.'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to save templates: $e'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _savingTemplates = false);
    }
  }

  Future<void> _sendTest(String type, String label) async {
    final to = _testRecipientCtrl.text.trim();
    if (to.isEmpty || !to.contains('@')) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a valid recipient email for the test.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    setState(() => _sendingTestType = type);
    try {
      final res = await FirebaseFunctions.instance
          .httpsCallable(
            'sendTestEmailDocument',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 30)),
          )
          .call<Map<String, dynamic>>({
        'type': type,
        'recipientEmail': to,
      });
      final pages = res.data['pageCount'] ?? 1;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('$label sent to $to ($pages-page PDF).'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Test send failed: $e'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _sendingTestType = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Email & PDF Statements'),
        actions: [
          if (_savingTemplates)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            IconButton(
              icon: const Icon(Icons.save_outlined),
              tooltip: 'Save All Templates',
              onPressed: _saveTemplates,
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                // ── 1. Secure Resend API Key Vault ────────────────────────
                _sectionCard(
                  context,
                  title: 'Resend API Key (Locked Server Vault)',
                  subtitle:
                      'Stored exclusively in secure_secrets/resend_config. Never readable by sese_ride users and never logged to audit logs.',
                  trailing: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: _resendConfigured
                          ? Colors.green.withValues(alpha: 0.14)
                          : Colors.orange.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      _resendConfigured ? 'Configured ✓' : 'Not Set',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: _resendConfigured
                            ? Colors.green.shade800
                            : Colors.orange.shade900,
                      ),
                    ),
                  ),
                  children: [
                    LockedApiKeyField(
                      key: const Key('email_docs_resend_key_field'),
                      lockController: _resendKeyLock,
                      labelText: _resendConfigured
                          ? 'Resend API Key (Locked — First-4 / Last-4 Preview)'
                          : 'Enter Resend API Key (re_...)',
                      hintText: 're_...',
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
                        icon: _savingKey
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                    strokeWidth: 2, color: Colors.white),
                              )
                            : const Icon(Icons.lock_outline),
                        label: Text(
                            _savingKey ? 'Saving Key...' : 'Save Resend API Key'),
                        onPressed: _savingKey ? null : _saveResendKey,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // ── 2. Live Corporate Letterhead Preview ──────────────────
                _buildLetterheadPreview(context),
                const SizedBox(height: 16),

                // ── 3. Live Test Email Triggers ───────────────────────────
                _sectionCard(
                  context,
                  title: 'Send Live 1-Page PDF Test Emails',
                  subtitle:
                      'Verify all 3 branded PDF documents directly in your inbox.',
                  children: [
                    TextField(
                      controller: _testRecipientCtrl,
                      keyboardType: TextInputType.emailAddress,
                      decoration: InputDecoration(
                        labelText: 'Test Recipient Email',
                        filled: true,
                        fillColor: scheme.surfaceContainerHighest,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _testBtn('trip_receipt', 'Send Test Trip Receipt'),
                        _testBtn('driver_weekly', 'Send Test Driver Weekly PDF'),
                        _testBtn(
                            'customer_weekly', 'Send Test Customer Weekly PDF'),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 16),

                // ── 4. Global Sender & Branding ───────────────────────────
                _sectionCard(
                  context,
                  title: 'Global Sender & Corporate Branding',
                  subtitle:
                      'No street address or phone number is ever printed on PDFs.',
                  children: [
                    _field('Sender Name', _senderNameCtrl),
                    _field('Sender Email (From)', _senderEmailCtrl),
                    _field('Reply-To Support Email', _replyToCtrl),
                    _field('Company Legal Name', _companyNameCtrl),
                    _field('RC Number Badge', _rcNumberCtrl),
                    _field('Website', _websiteCtrl),
                    _field('Footer Tagline', _taglineCtrl),
                  ],
                ),
                const SizedBox(height: 16),

                // ── 5. Customer Instant Trip Receipt Template ─────────────
                _sectionCard(
                  context,
                  title: '1. Customer Instant Trip Receipt (1-Page PDF)',
                  subtitle:
                      'Sent ONLY to customer on completed trips. Driver privacy enforced (First Name + ID only).',
                  trailing: Switch(
                    value: _tripReceiptEnabled,
                    onChanged: (v) => setState(() => _tripReceiptEnabled = v),
                  ),
                  children: [
                    _field('PDF Document Title', _tripTitleCtrl),
                    _field('Verification Badge', _tripBadgeCtrl),
                    _field('Email Subject', _tripSubjectCtrl),
                    _field('Email Intro Body', _tripBodyCtrl, maxLines: 3),
                    _field('PDF Footer Note', _tripFooterCtrl, maxLines: 2),
                  ],
                ),
                const SizedBox(height: 16),

                // ── 6. Driver Weekly Statement Template ───────────────────
                _sectionCard(
                  context,
                  title: '2. Driver Weekly Statement (Mon–Sun, 1-Page PDF)',
                  subtitle:
                      'Sent per driver local timezone after Sunday 23:59. Skipped if 0 completed trips.',
                  trailing: Switch(
                    value: _driverWeeklyEnabled,
                    onChanged: (v) => setState(() => _driverWeeklyEnabled = v),
                  ),
                  children: [
                    _field('PDF Document Title', _driverTitleCtrl),
                    _field('Email Subject', _driverSubjectCtrl),
                    _field('Email Intro Body', _driverBodyCtrl, maxLines: 3),
                    _field('PDF Footer Note', _driverFooterCtrl, maxLines: 2),
                  ],
                ),
                const SizedBox(height: 16),

                // ── 7. Customer Weekly Summary Template ───────────────────
                _sectionCard(
                  context,
                  title: '3. Customer Weekly Summary (Mon–Sun, 1-Page PDF)',
                  subtitle:
                      'Sent per customer local timezone after Sunday 23:59. Skipped if 0 completed trips.',
                  trailing: Switch(
                    value: _customerWeeklyEnabled,
                    onChanged: (v) =>
                        setState(() => _customerWeeklyEnabled = v),
                  ),
                  children: [
                    _field('PDF Document Title', _customerTitleCtrl),
                    _field('Email Subject', _customerSubjectCtrl),
                    _field('Email Intro Body', _customerBodyCtrl, maxLines: 3),
                    _field('PDF Footer Note', _customerFooterCtrl, maxLines: 2),
                  ],
                ),
                const SizedBox(height: 20),

                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton.icon(
                    icon: _savingTemplates
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                                strokeWidth: 2, color: Colors.white),
                          )
                        : const Icon(Icons.save_outlined),
                    label: Text(_savingTemplates
                        ? 'Saving Templates...'
                        : 'Save All Email & PDF Templates'),
                    onPressed: _savingTemplates ? null : _saveTemplates,
                  ),
                ),
                const SizedBox(height: 24),
              ],
            ),
    );
  }

  Widget _buildLetterheadPreview(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFF59E0B), width: 1.5),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: const Color(0xFFFFFBEB),
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: AppColors.seseGold, width: 2.5),
                        color: Colors.white,
                      ),
                      alignment: Alignment.center,
                      child: const Text(
                        'SeSe',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFFC2850A),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _companyNameCtrl.text.trim(),
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF111827),
                            ),
                          ),
                          const Text(
                            'Incorporated under the Companies and Allied Matters Act (CAMA), 2020',
                            style: TextStyle(
                              fontSize: 9.5,
                              color: Color(0xFF374151),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: const Color(0xFFF3D37A)),
                      ),
                      child: Text(
                        _rcNumberCtrl.text.trim(),
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFFC2850A),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Email: ${_senderEmailCtrl.text.trim()}  |  Support: ${_replyToCtrl.text.trim()}  |  Web: ${_websiteCtrl.text.trim()}',
                  style: const TextStyle(fontSize: 9.5, color: Color(0xFF4B5563)),
                ),
              ],
            ),
          ),
          const Divider(color: Color(0xFFD4A017), thickness: 2, height: 2),
          Stack(
            alignment: Alignment.center,
            children: [
              IgnorePointer(
                child: Opacity(
                  opacity: 0.13,
                  child: Container(
                    width: 112,
                    height: 112,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: const Color(0xFFFFFBEB),
                      border: Border.all(
                        color: const Color(0xFFD4A017),
                        width: 5,
                      ),
                    ),
                    alignment: Alignment.center,
                    child: const Text(
                      'SeSe',
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.w900,
                        color: Color(0xFFC2850A),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  children: [
                    Text(
                      _tripTitleCtrl.text.trim(),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF111827),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFECFDF5),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: const Color(0xFFA7F3D0)),
                      ),
                      child: Text(
                        '✓ ${_tripBadgeCtrl.text.trim()}',
                        style: const TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF065F46),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: _miniPreviewKpi(
                            'SERVICE',
                            'Ride • Comfort',
                            highlighted: false,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _miniPreviewKpi(
                            'PAYMENT',
                            'Wallet • Paid',
                            highlighted: false,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: _miniPreviewKpi(
                            'TOTAL PAID',
                            '₦6,500.00',
                            highlighted: true,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '${_taglineCtrl.text.trim()} • Inline Email HTML + Attached 1-Page A4 PDF (13% Watermark)',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 9.5,
                        color: Color(0xFF6B7280),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _miniPreviewKpi(
    String label,
    String value, {
    required bool highlighted,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: highlighted
            ? const Color(0xFFFEF3C7).withValues(alpha: 0.9)
            : const Color(0xFFFFFBEB).withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: highlighted
              ? const Color(0xFFD4A017)
              : const Color(0xFFE5E7EB),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 8,
              fontWeight: FontWeight.w700,
              color: highlighted
                  ? const Color(0xFF92400E)
                  : const Color(0xFF4B5563),
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w800,
              color: highlighted
                  ? const Color(0xFFC2850A)
                  : const Color(0xFF111827),
            ),
          ),
        ],
      ),
    );
  }

  Widget _testBtn(String type, String label) {
    final busy = _sendingTestType == type;
    return OutlinedButton.icon(
      icon: busy
          ? const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.send_outlined, size: 16),
      label: Text(label, style: const TextStyle(fontSize: 12)),
      onPressed: _sendingTestType != null ? null : () => _sendTest(type, label),
    );
  }

  Widget _sectionCard(
    BuildContext context, {
    required String title,
    required String subtitle,
    Widget? trailing,
    required List<Widget> children,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                ?trailing,
              ],
            ),
            const SizedBox(height: 12),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _field(String label, TextEditingController ctrl, {int maxLines = 1}) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextField(
        controller: ctrl,
        maxLines: maxLines,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          labelText: label,
          filled: true,
          fillColor: scheme.surfaceContainerHighest,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide.none,
          ),
        ),
      ),
    );
  }
}
