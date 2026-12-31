import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sese_core/sese_core.dart';

import 'roadside_grace_helpers.dart';

/// Bottom sheet / full-height modal opened from **Menu → Driver Profile**
/// for **strictly personal identity verification** (zero vehicle fields).
///
/// - Personal details: First Name, Last Name, Date of Birth (full-width so
///   `YYYY-MM-DD` never clips), Phone, Email, Home / Residential Address.
/// - Government-Issued ID: NIN, Driver's License, Voter's Card, or
///   International Passport + ID Number + Front Photo.
/// - Back Photo and Separate Driver's License sections remain intact in code
///   but are gated live behind `platformConfig/driverOnboardingConfig`
///   (`requireIdBackPhoto`, `requireSeparateDriverLicense`, both OFF by default).
class DriverDocumentsSubmissionSheet extends StatefulWidget {
  final String driverId;
  final Map<String, dynamic> initialDriverData;

  /// Optional test seam overriding the live Hub onboarding config stream.
  final DriverOnboardingConfig? onboardingConfig;

  const DriverDocumentsSubmissionSheet({
    super.key,
    required this.driverId,
    required this.initialDriverData,
    this.onboardingConfig,
  });

  static Future<void> show(
    BuildContext context, {
    required String driverId,
    Map<String, dynamic>? initialDriverData,
    DriverOnboardingConfig? onboardingConfig,
  }) async {
    Map<String, dynamic> data = initialDriverData ?? {};
    if (data.isEmpty) {
      try {
        final snap = await FirebaseFirestore.instance
            .collection('drivers')
            .doc(driverId)
            .get();
        data = snap.data() ?? {};
      } catch (_) {}
    }
    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => DriverDocumentsSubmissionSheet(
        driverId: driverId,
        initialDriverData: data,
        onboardingConfig: onboardingConfig,
      ),
    );
  }

  @override
  State<DriverDocumentsSubmissionSheet> createState() =>
      _DriverDocumentsSubmissionSheetState();
}

class _DriverDocumentsSubmissionSheetState
    extends State<DriverDocumentsSubmissionSheet> {
  final _formKey = GlobalKey<FormState>();
  final _picker = ImagePicker();

  late final TextEditingController _firstNameCtrl;
  late final TextEditingController _lastNameCtrl;
  late final TextEditingController _dobCtrl;
  late final TextEditingController _phoneCtrl;
  late final TextEditingController _emailCtrl;
  late final TextEditingController _addressCtrl;
  late final TextEditingController _ninCtrl;
  late final TextEditingController _licenseNoCtrl;

  String _idType = 'NIN';
  String? _idFrontUrl;
  String? _idBackUrl;
  String? _driversLicenseFrontUrl;
  String? _driversLicenseBackUrl;

  bool _uploading = false;
  bool _submitting = false;
  String? _error;

  Map<String, dynamic>? _submissionResult;

  @override
  void initState() {
    super.initState();
    final d = widget.initialDriverData;
    _firstNameCtrl = TextEditingController(
      text: (d['firstName'] ?? '').toString().trim(),
    );
    _lastNameCtrl = TextEditingController(
      text: (d['lastName'] ?? '').toString().trim(),
    );
    _dobCtrl = TextEditingController(
      text: (d['dateOfBirth'] ?? '').toString().trim(),
    );
    _phoneCtrl = TextEditingController(
      text: (d['phoneNumber'] ?? d['phone'] ?? '').toString().trim(),
    );
    _emailCtrl = TextEditingController(
      text: (d['email'] ?? '').toString().trim(),
    );
    _addressCtrl = TextEditingController(
      text: (d['homeAddress'] ?? d['residentialAddress'] ?? '')
          .toString()
          .trim(),
    );
    _ninCtrl = TextEditingController(
      text: (d['nationalIdentificationNumber'] ?? d['idNumber'] ?? '')
          .toString()
          .trim(),
    );
    _licenseNoCtrl = TextEditingController(
      text: (d['driversLicenseNumber'] ?? d['licenseNo'] ?? '')
          .toString()
          .trim(),
    );
    final rawIdType = (d['idType'] ?? '').toString().trim();
    if (rawIdType.isNotEmpty) _idType = rawIdType;
    _idFrontUrl = _nonEmptyStr(d['idFrontUrl']);
    _idBackUrl = _nonEmptyStr(d['idBackUrl']);
    _driversLicenseFrontUrl = _nonEmptyStr(
      d['driversLicenseFrontUrl'] ??
          d['driverLicenseFrontUrl'] ??
          d['driverLicenseUrl'],
    );
    _driversLicenseBackUrl = _nonEmptyStr(
      d['driversLicenseBackUrl'] ?? d['driverLicenseBackUrl'],
    );
  }

  String? _nonEmptyStr(dynamic v) {
    final s = (v ?? '').toString().trim();
    return s.isEmpty ? null : s;
  }

  @override
  void dispose() {
    _firstNameCtrl.dispose();
    _lastNameCtrl.dispose();
    _dobCtrl.dispose();
    _phoneCtrl.dispose();
    _emailCtrl.dispose();
    _addressCtrl.dispose();
    _ninCtrl.dispose();
    _licenseNoCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickAndUploadDoc(
    String slotKey,
    ValueChanged<String> onUploaded, {
    ImageSource source = ImageSource.camera,
  }) async {
    if (_uploading || _submitting) return;
    try {
      final picked = await _picker.pickImage(
        source: source,
        imageQuality: 85,
        maxWidth: 1600,
      );
      if (picked == null) return;
      setState(() {
        _uploading = true;
        _error = null;
      });
      final Uint8List bytes = await picked.readAsBytes();
      final ts = DateTime.now().millisecondsSinceEpoch;
      final ref = FirebaseStorage.instance.ref(
        'driver_documents/${widget.driverId}/${slotKey}_$ts.jpg',
      );
      await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
      final url = await ref.getDownloadURL();
      if (!mounted) return;
      setState(() => onUploaded(url));
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Failed to upload image. Please try again.');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _selectDob() async {
    final now = DateTime.now();
    final initial = DateTime.tryParse(_dobCtrl.text.trim()) ??
        DateTime(now.year - 25, now.month, now.day);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(1930),
      lastDate: DateTime(now.year - 18, now.month, now.day),
    );
    if (picked != null && mounted) {
      setState(() {
        _dobCtrl.text =
            '${picked.year}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
      });
    }
  }

  Future<void> _submit(DriverOnboardingConfig cfg) async {
    if (_submitting || _uploading) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    if (_idFrontUrl == null || _idFrontUrl!.isEmpty) {
      setState(() =>
          _error = 'Please upload a clear front photo of your $_idType.');
      return;
    }
    if (cfg.requireIdBackPhoto &&
        (_idBackUrl == null || _idBackUrl!.isEmpty)) {
      setState(() =>
          _error = 'Please upload a clear back photo of your $_idType.');
      return;
    }

    final askSeparateLicense = cfg.shouldAskSeparateDriverLicense(_idType);
    if (askSeparateLicense) {
      final hasLicenseNo = _licenseNoCtrl.text.trim().isNotEmpty;
      final hasLicenseFront = _driversLicenseFrontUrl != null &&
          _driversLicenseFrontUrl!.isNotEmpty;
      final hasLicenseBack = _driversLicenseBackUrl != null &&
          _driversLicenseBackUrl!.isNotEmpty;
      if (!hasLicenseNo || !hasLicenseFront || !hasLicenseBack) {
        setState(() {
          _error =
              "Please enter your Driver's License number and upload both Front and Back photos.";
        });
        return;
      }
    }

    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final callable = FirebaseFunctions.instance.httpsCallable(
        'submitDriverVerificationDocuments',
        options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
      );
      final response = await callable.call<Map<String, dynamic>>({
        'driverId': widget.driverId,
        'firstName': _firstNameCtrl.text.trim(),
        'lastName': _lastNameCtrl.text.trim(),
        'dateOfBirth': _dobCtrl.text.trim(),
        if (_phoneCtrl.text.trim().isNotEmpty)
          'phoneNumber': _phoneCtrl.text.trim(),
        if (_emailCtrl.text.trim().isNotEmpty) 'email': _emailCtrl.text.trim(),
        if (_addressCtrl.text.trim().isNotEmpty)
          'homeAddress': _addressCtrl.text.trim(),
        'idType': _idType,
        'nationalIdentificationNumber': _ninCtrl.text.trim(),
        'idNumber': _ninCtrl.text.trim(),
        'idFrontUrl': _idFrontUrl,
        if (cfg.requireIdBackPhoto && _idBackUrl != null)
          'idBackUrl': _idBackUrl,
        if (askSeparateLicense && _licenseNoCtrl.text.trim().isNotEmpty)
          'driversLicenseNumber': _licenseNoCtrl.text.trim().toUpperCase(),
        if (askSeparateLicense && _driversLicenseFrontUrl != null)
          'driversLicenseFrontUrl': _driversLicenseFrontUrl,
        if (askSeparateLicense && _driversLicenseBackUrl != null)
          'driversLicenseBackUrl': _driversLicenseBackUrl,
      });

      if (!mounted) return;
      setState(() {
        _submissionResult = Map<String, dynamic>.from(response.data);
      });
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = FriendlyErrorMapper.format(
          e,
          fallback: 'Could not submit identity verification. Please try again.',
        );
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'Network error submitting verification. Please try again.';
      });
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onboardingConfig != null) {
      return _buildWithConfig(context, widget.onboardingConfig!);
    }
    return StreamBuilder<DriverOnboardingConfig>(
      stream: DriverOnboardingConfigService.instance.streamConfig(),
      initialData: DriverOnboardingConfigService.instance.currentConfig,
      builder: (context, snap) {
        final cfg = snap.data ?? DriverOnboardingConfig.defaults;
        return _buildWithConfig(context, cfg);
      },
    );
  }

  Widget _buildWithConfig(BuildContext context, DriverOnboardingConfig cfg) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final tt = theme.textTheme;

    if (_submissionResult != null) {
      return _buildResultView(context, _submissionResult!);
    }

    final existingStatus =
        (widget.initialDriverData[DriverVerification.fieldStatus] ?? '')
            .toString()
            .toLowerCase();
    final rejectionReason =
        (widget.initialDriverData[DriverVerification.fieldRejectionReason] ??
                widget.initialDriverData[
                    DriverVerification.fieldProfileRejectionReason] ??
                '')
            .toString()
            .trim();
    final reviewGraceUsed =
        widget.initialDriverData[DriverVerification.fieldReviewGraceGranted] ==
            true;
    final showSeparateLicense = cfg.shouldAskSeparateDriverLicense(_idType);

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.9,
        maxChildSize: 0.95,
        minChildSize: 0.6,
        builder: (ctx, scrollCtrl) => SingleChildScrollView(
          controller: scrollCtrl,
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: cs.onSurfaceVariant.withValues(alpha: 0.3),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Icon(Icons.verified_user_outlined, color: cs.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Personal Identity Verification',
                        style: tt.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Confirm your personal details and upload a clear photo of your Government ID. '
                  'Matching details are verified automatically in seconds.',
                  style: tt.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
                if ((existingStatus ==
                            DriverVerification.rejectedAwaitingApproval ||
                        existingStatus == DriverVerification.rejected) &&
                    rejectionReason.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: cs.errorContainer,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Hub Review Note — Update & Resubmit',
                          style: tt.labelLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: cs.onErrorContainer,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          rejectionReason,
                          style: tt.bodySmall?.copyWith(
                            color: cs.onErrorContainer,
                          ),
                        ),
                        if (reviewGraceUsed) ...[
                          const SizedBox(height: 6),
                          Text(
                            'Your one-time 24h review grace has already been used. '
                            'Matching details will auto-verify immediately; otherwise our team will review.',
                            style: tt.bodySmall?.copyWith(
                              color:
                                  cs.onErrorContainer.withValues(alpha: 0.85),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: cs.errorContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      _error!,
                      style: tt.bodySmall?.copyWith(
                        color: cs.onErrorContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                Text(
                  '1. Personal Details',
                  style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextFormField(
                        key: const Key('identity_first_name_field'),
                        controller: _firstNameCtrl,
                        textCapitalization: TextCapitalization.words,
                        decoration: const InputDecoration(
                          labelText: 'First Name',
                        ),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'Required' : null,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextFormField(
                        key: const Key('identity_last_name_field'),
                        controller: _lastNameCtrl,
                        textCapitalization: TextCapitalization.words,
                        decoration: const InputDecoration(
                          labelText: 'Last Name',
                        ),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'Required' : null,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // Full-width Date of Birth so YYYY-MM-DD never clips.
                TextFormField(
                  key: const Key('identity_dob_field'),
                  controller: _dobCtrl,
                  readOnly: true,
                  onTap: _selectDob,
                  decoration: const InputDecoration(
                    labelText: 'Date of Birth',
                    hintText: 'YYYY-MM-DD',
                    suffixIcon: Icon(Icons.calendar_today_outlined, size: 18),
                  ),
                  validator: (v) =>
                      (v == null || v.trim().isEmpty) ? 'Required' : null,
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('identity_phone_field'),
                  controller: _phoneCtrl,
                  keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(
                    labelText: 'Phone Number',
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('identity_email_field'),
                  controller: _emailCtrl,
                  keyboardType: TextInputType.emailAddress,
                  decoration: const InputDecoration(
                    labelText: 'Email',
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('identity_address_field'),
                  controller: _addressCtrl,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(
                    labelText: 'Home / Residential Address',
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  '2. Government-Issued ID',
                  style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  key: const Key('identity_id_type_dropdown'),
                  initialValue: _idType,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'ID Type',
                  ),
                  items: const [
                    DropdownMenuItem(value: 'NIN', child: Text('NIN')),
                    DropdownMenuItem(
                      value: "Driver's License",
                      child: Text("Driver's License"),
                    ),
                    DropdownMenuItem(
                      value: "Voter's Card",
                      child: Text("Voter's Card"),
                    ),
                    DropdownMenuItem(
                      value: 'International Passport',
                      child: Text('International Passport'),
                    ),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _idType = v);
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  key: const Key('identity_id_number_field'),
                  controller: _ninCtrl,
                  decoration: InputDecoration(
                    labelText: '$_idType Number',
                  ),
                  validator: (v) => (v == null || v.trim().length < 5)
                      ? 'Enter a valid ID number'
                      : null,
                ),
                const SizedBox(height: 12),
                _DocUploadTile(
                  tileKey: const Key('identity_id_front_upload'),
                  label: '$_idType Front Photo (Required)',
                  uploadedUrl: _idFrontUrl,
                  busy: _uploading,
                  onCamera: () => _pickAndUploadDoc(
                    'id_front',
                    (u) => _idFrontUrl = u,
                    source: ImageSource.camera,
                  ),
                  onGallery: () => _pickAndUploadDoc(
                    'id_front',
                    (u) => _idFrontUrl = u,
                    source: ImageSource.gallery,
                  ),
                ),
                // Gated behind Hub switch `requireIdBackPhoto` (OFF by default).
                if (cfg.requireIdBackPhoto) ...[
                  const SizedBox(height: 8),
                  _DocUploadTile(
                    tileKey: const Key('identity_id_back_upload'),
                    label: '$_idType Back Photo (Required)',
                    uploadedUrl: _idBackUrl,
                    busy: _uploading,
                    onCamera: () => _pickAndUploadDoc(
                      'id_back',
                      (u) => _idBackUrl = u,
                      source: ImageSource.camera,
                    ),
                    onGallery: () => _pickAndUploadDoc(
                      'id_back',
                      (u) => _idBackUrl = u,
                      source: ImageSource.gallery,
                    ),
                  ),
                ],
                // Gated behind Hub switch `requireSeparateDriverLicense` (OFF by default)
                // and suppressed automatically when ID Type is already Driver's License.
                if (showSeparateLicense) ...[
                  const SizedBox(height: 20),
                  Text(
                    "3. Driver's License",
                    style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 10),
                  TextFormField(
                    key: const Key('identity_separate_license_no_field'),
                    controller: _licenseNoCtrl,
                    textCapitalization: TextCapitalization.characters,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: "Driver's License Number",
                    ),
                  ),
                  const SizedBox(height: 10),
                  _DocUploadTile(
                    tileKey: const Key('identity_separate_license_front_upload'),
                    label: "Driver's License Front Photo (Required)",
                    uploadedUrl: _driversLicenseFrontUrl,
                    busy: _uploading,
                    onCamera: () => _pickAndUploadDoc(
                      'drivers_license_front',
                      (u) => _driversLicenseFrontUrl = u,
                      source: ImageSource.camera,
                    ),
                    onGallery: () => _pickAndUploadDoc(
                      'drivers_license_front',
                      (u) => _driversLicenseFrontUrl = u,
                      source: ImageSource.gallery,
                    ),
                  ),
                  const SizedBox(height: 8),
                  _DocUploadTile(
                    tileKey: const Key('identity_separate_license_back_upload'),
                    label: "Driver's License Back Photo (Required)",
                    uploadedUrl: _driversLicenseBackUrl,
                    busy: _uploading,
                    onCamera: () => _pickAndUploadDoc(
                      'drivers_license_back',
                      (u) => _driversLicenseBackUrl = u,
                      source: ImageSource.camera,
                    ),
                    onGallery: () => _pickAndUploadDoc(
                      'drivers_license_back',
                      (u) => _driversLicenseBackUrl = u,
                      source: ImageSource.gallery,
                    ),
                  ),
                ],
                const SizedBox(height: 24),
                FilledButton(
                  key: const Key('submit_driver_verification_docs_btn'),
                  onPressed:
                      (_submitting || _uploading) ? null : () => _submit(cfg),
                  child: _submitting
                      ? SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: cs.onPrimary,
                          ),
                        )
                      : const Text('Submit for Instant Verification'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildResultView(BuildContext context, Map<String, dynamic> res) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final status = (res['verificationStatus'] ?? '').toString().toLowerCase();
    final isVerified = status == DriverVerification.verified ||
        status == DriverVerification.approved;
    final isUnderReviewGrace = status == DriverVerification.underReviewGrace;
    final reviewGraceExpiresAt =
        parseServerDateTime(res['reviewGraceExpiresAt']);
    final flags = (res['aiVerificationFlags'] is List)
        ? (res['aiVerificationFlags'] as List)
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : const <String>[];

    final IconData icon;
    final Color accent;
    final String title;
    final String subtitle;

    if (isVerified) {
      icon = Icons.check_circle_rounded;
      accent = cs.primary;
      title = 'Identity Verified!';
      subtitle =
          'Your personal details and Government ID matched automatically. Full driver access is unlocked immediately.';
    } else if (isUnderReviewGrace) {
      final remaining = reviewGraceExpiresAt != null
          ? formatGraceRemaining(reviewGraceExpiresAt)
          : '24h';
      icon = Icons.hourglass_top_rounded;
      accent = cs.secondary;
      title = 'Forwarded to Our Review Team';
      subtitle =
          'Our review desk is double-checking your ID submission. Your one-time 24-hour review grace is active ($remaining).';
    } else {
      icon = Icons.support_agent_rounded;
      accent = cs.primary;
      title = 'Sent to Human Review Desk';
      subtitle =
          'Your Government ID is with our review team. We will notify you as soon as your profile is approved.';
    }

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, color: accent, size: 44),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              textAlign: TextAlign.center,
              style: tt.titleLarge?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 10),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: tt.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            if (!isVerified && flags.isNotEmpty) ...[
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Items our team is double-checking:',
                      style: tt.labelLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final f in flags.take(5))
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('• ', style: TextStyle(color: cs.primary)),
                            Expanded(
                              child: Text(f, style: tt.bodySmall),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 22),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }
}

class _DocUploadTile extends StatelessWidget {
  final Key? tileKey;
  final String label;
  final String? uploadedUrl;
  final bool busy;
  final VoidCallback onCamera;
  final VoidCallback onGallery;

  const _DocUploadTile({
    this.tileKey,
    required this.label,
    required this.uploadedUrl,
    required this.busy,
    required this.onCamera,
    required this.onGallery,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final hasFile = uploadedUrl != null && uploadedUrl!.isNotEmpty;
    return Container(
      key: tileKey,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: hasFile
            ? cs.primary.withValues(alpha: 0.12)
            : cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(
            hasFile ? Icons.check_circle_rounded : Icons.upload_file_outlined,
            color: hasFile ? cs.primary : cs.onSurfaceVariant,
            size: 22,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                Text(
                  hasFile ? 'Uploaded — tap to replace' : 'Not uploaded yet',
                  style: tt.bodySmall?.copyWith(
                    color: hasFile ? cs.primary : cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Take Photo',
            onPressed: busy ? null : onCamera,
            icon: const Icon(Icons.camera_alt_outlined, size: 20),
          ),
          IconButton(
            tooltip: 'Choose from Gallery',
            onPressed: busy ? null : onGallery,
            icon: const Icon(Icons.photo_library_outlined, size: 20),
          ),
        ],
      ),
    );
  }
}
