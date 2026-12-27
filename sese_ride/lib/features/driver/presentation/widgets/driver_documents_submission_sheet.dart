import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sese_core/sese_core.dart';

import 'roadside_grace_helpers.dart';

/// Bottom sheet / full-height modal for **Settings → Profile & Documents**
/// allowing a driver to upload/update their remaining required documents
/// (NIN / Government ID + Vehicle Documents) and confirm their Name, DOB, and
/// manual Plate Number before triggering server-side AI verification.
class DriverDocumentsSubmissionSheet extends StatefulWidget {
  final String driverId;
  final Map<String, dynamic> initialDriverData;

  const DriverDocumentsSubmissionSheet({
    super.key,
    required this.driverId,
    required this.initialDriverData,
  });

  static Future<void> show(
    BuildContext context, {
    required String driverId,
    Map<String, dynamic>? initialDriverData,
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
  late final TextEditingController _plateCtrl;
  late final TextEditingController _ninCtrl;
  late final TextEditingController _licenseNoCtrl;

  String _idType = 'NIN';
  String? _idFrontUrl;
  String? _idBackUrl;
  String? _driversLicenseFrontUrl;
  String? _driversLicenseBackUrl;
  String? _vehicleLicenseUrl;
  String? _insuranceUrl;
  String? _roadworthinessUrl;

  bool _uploading = false;
  bool _submitting = false;
  String? _error;

  // Server AI outcome after submission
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
    _plateCtrl = TextEditingController(
      text: (d['plateNumber'] ?? d['activeVehiclePlateNumber'] ?? '')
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
    _plateCtrl.dispose();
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
    } catch (e) {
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

  Future<void> _submit() async {
    if (_submitting || _uploading) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    if (_idFrontUrl == null || _idFrontUrl!.isEmpty) {
      setState(() => _error = 'Please upload a clear photo of your NIN / Government ID.');
      return;
    }

    final hasLicenseNumber = _licenseNoCtrl.text.trim().isNotEmpty;
    final hasLicenseFront =
        _driversLicenseFrontUrl != null && _driversLicenseFrontUrl!.isNotEmpty;
    final hasLicenseBack =
        _driversLicenseBackUrl != null && _driversLicenseBackUrl!.isNotEmpty;

    if (hasLicenseNumber && (!hasLicenseFront || !hasLicenseBack)) {
      setState(() {
        _error =
            "Please upload both the Front and Back photos of your Driver's License.";
      });
      return;
    }
    if ((hasLicenseFront && !hasLicenseBack) ||
        (!hasLicenseFront && hasLicenseBack)) {
      setState(() {
        _error =
            "Please upload both sides (Front and Back) of your Driver's License.";
      });
      return;
    }

    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final vehicleDocs = <String, String>{
        'Vehicle License': ?_vehicleLicenseUrl,
        'Insurance': ?_insuranceUrl,
        'Roadworthiness': ?_roadworthinessUrl,
      };

      final callable = FirebaseFunctions.instance
          .httpsCallable('submitDriverVerificationDocuments', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
      final response = await callable.call<Map<String, dynamic>>({
        'driverId': widget.driverId,
        'firstName': _firstNameCtrl.text.trim(),
        'lastName': _lastNameCtrl.text.trim(),
        'dateOfBirth': _dobCtrl.text.trim(),
        'plateNumber': _plateCtrl.text.trim().toUpperCase(),
        'idType': _idType,
        'nationalIdentificationNumber': _ninCtrl.text.trim(),
        'idNumber': _ninCtrl.text.trim(),
        'idFrontUrl': _idFrontUrl,
        if (_idBackUrl != null) 'idBackUrl': _idBackUrl,
        if (_licenseNoCtrl.text.trim().isNotEmpty)
          'driversLicenseNumber': _licenseNoCtrl.text.trim().toUpperCase(),
        if (_driversLicenseFrontUrl != null)
          'driversLicenseFrontUrl': _driversLicenseFrontUrl,
        if (_driversLicenseBackUrl != null)
          'driversLicenseBackUrl': _driversLicenseBackUrl,
        if (vehicleDocs.isNotEmpty) 'vehicleDocuments': vehicleDocs,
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
          fallback: 'Could not submit documents. Please try again.',
        );
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Network error submitting documents. Please try again.';
      });
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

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
                      color: Colors.grey.withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    const Icon(Icons.verified_user, color: AppColors.seseGold),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Profile & Documents Verification',
                        style: TextStyle(
                          fontSize: 18,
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
                  'Confirm your profile details and upload your NIN & vehicle documents. '
                  'Clean, matching documents are verified automatically in seconds.',
                  style: TextStyle(
                    fontSize: 13,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
                if ((existingStatus == DriverVerification.rejectedAwaitingApproval ||
                        existingStatus == DriverVerification.rejected) &&
                    rejectionReason.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.red.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.red.withValues(alpha: 0.35)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Hub Review Note — Update & Resubmit',
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: Colors.red,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(rejectionReason, style: const TextStyle(fontSize: 13)),
                        if (reviewGraceUsed) ...[
                          const SizedBox(height: 6),
                          Text(
                            'Your one-time 24h review grace has already been used. '
                            'If all details match cleanly, AI will verify you immediately; '
                            'otherwise you will wait for human approval.',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: isDark ? Colors.white70 : Colors.black54,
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
                      color: Colors.red.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      _error!,
                      style: const TextStyle(color: Colors.red, fontSize: 13),
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                const Text(
                  '1. Verify Profile Details',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextFormField(
                        controller: _firstNameCtrl,
                        decoration: const InputDecoration(
                          labelText: 'First Name',
                          border: OutlineInputBorder(),
                        ),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'Required' : null,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextFormField(
                        controller: _lastNameCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Last Name',
                          border: OutlineInputBorder(),
                        ),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'Required' : null,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextFormField(
                        controller: _dobCtrl,
                        readOnly: true,
                        onTap: _selectDob,
                        decoration: const InputDecoration(
                          labelText: 'Date of Birth',
                          border: OutlineInputBorder(),
                          suffixIcon: Icon(Icons.calendar_today, size: 18),
                        ),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'Required' : null,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextFormField(
                        controller: _plateCtrl,
                        textCapitalization: TextCapitalization.characters,
                        decoration: const InputDecoration(
                          labelText: 'Plate Number',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                const Text(
                  '2. NIN / Government ID',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: _idType,
                  decoration: const InputDecoration(
                    labelText: 'ID Type',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'NIN', child: Text('NIN')),
                    DropdownMenuItem(
                        value: "Driver's License",
                        child: Text("Driver's License")),
                    DropdownMenuItem(
                        value: "Voter's Card", child: Text("Voter's Card")),
                    DropdownMenuItem(
                        value: 'International Passport',
                        child: Text('International Passport')),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _idType = v);
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _ninCtrl,
                  decoration: InputDecoration(
                    labelText: '$_idType Number',
                    border: const OutlineInputBorder(),
                  ),
                  validator: (v) =>
                      (v == null || v.trim().length < 5) ? 'Enter a valid ID/NIN number' : null,
                ),
                const SizedBox(height: 12),
                _DocUploadTile(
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
                const SizedBox(height: 8),
                _DocUploadTile(
                  label: '$_idType Back Photo (Optional)',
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
                const SizedBox(height: 20),
                const Text(
                  '3. Vehicle Documents',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                ),
                const SizedBox(height: 10),
                TextFormField(
                  controller: _licenseNoCtrl,
                  textCapitalization: TextCapitalization.characters,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    labelText: "Driver's License Number",
                    helperText:
                        "Optional — if entered, upload both front & back photos.",
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                _DocUploadTile(
                  label: _licenseNoCtrl.text.trim().isNotEmpty
                      ? "Driver's License Front Photo (Required)"
                      : "Driver's License Front Photo",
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
                  label: _licenseNoCtrl.text.trim().isNotEmpty
                      ? "Driver's License Back Photo (Required)"
                      : "Driver's License Back Photo",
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
                const SizedBox(height: 8),
                _DocUploadTile(
                  label: 'Vehicle License',
                  uploadedUrl: _vehicleLicenseUrl,
                  busy: _uploading,
                  onCamera: () => _pickAndUploadDoc(
                    'vehicle_license',
                    (u) => _vehicleLicenseUrl = u,
                    source: ImageSource.camera,
                  ),
                  onGallery: () => _pickAndUploadDoc(
                    'vehicle_license',
                    (u) => _vehicleLicenseUrl = u,
                    source: ImageSource.gallery,
                  ),
                ),
                const SizedBox(height: 8),
                _DocUploadTile(
                  label: 'Vehicle Insurance',
                  uploadedUrl: _insuranceUrl,
                  busy: _uploading,
                  onCamera: () => _pickAndUploadDoc(
                    'vehicle_insurance',
                    (u) => _insuranceUrl = u,
                    source: ImageSource.camera,
                  ),
                  onGallery: () => _pickAndUploadDoc(
                    'vehicle_insurance',
                    (u) => _insuranceUrl = u,
                    source: ImageSource.gallery,
                  ),
                ),
                const SizedBox(height: 8),
                _DocUploadTile(
                  label: 'Roadworthiness Certificate',
                  uploadedUrl: _roadworthinessUrl,
                  busy: _uploading,
                  onCamera: () => _pickAndUploadDoc(
                    'roadworthiness',
                    (u) => _roadworthinessUrl = u,
                    source: ImageSource.camera,
                  ),
                  onGallery: () => _pickAndUploadDoc(
                    'roadworthiness',
                    (u) => _roadworthinessUrl = u,
                    source: ImageSource.gallery,
                  ),
                ),
                const SizedBox(height: 24),
                FilledButton(
                  key: const Key('submit_driver_verification_docs_btn'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.seseGold,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: (_submitting || _uploading) ? null : _submit,
                  child: _submitting
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.black,
                          ),
                        )
                      : const Text(
                          'Submit for Instant Verification',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildResultView(BuildContext context, Map<String, dynamic> res) {
    final status = (res['verificationStatus'] ?? '').toString().toLowerCase();
    final isVerified =
        status == DriverVerification.verified || status == DriverVerification.approved;
    final isUnderReviewGrace = status == DriverVerification.underReviewGrace;
    final reviewGraceExpiresAt = parseServerDateTime(res['reviewGraceExpiresAt']);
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
      icon = Icons.check_circle;
      accent = Colors.green;
      title = 'You Are Verified!';
      subtitle =
          'Your documents passed automated verification. Full driver access is unlocked immediately with no restrictions.';
    } else if (isUnderReviewGrace) {
      final remaining = reviewGraceExpiresAt != null
          ? formatGraceRemaining(reviewGraceExpiresAt)
          : '24h';
      icon = Icons.hourglass_top_rounded;
      accent = Colors.amber.shade800;
      title = 'Forwarded to Our Review Team';
      subtitle =
          'Our review desk is double-checking your submission. Your one-time 24-hour review grace is active ($remaining) so you can keep accepting orders while we review.';
    } else {
      icon = Icons.support_agent_rounded;
      accent = Colors.blue.shade700;
      title = 'Sent to Human Review Desk';
      subtitle =
          'Your documents are with our review team. You can stay online, and we will notify you as soon as your profile is approved to accept orders.';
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
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 10),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14, height: 1.45),
            ),
            if (!isVerified && flags.isNotEmpty) ...[
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: accent.withValues(alpha: 0.3)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Items our team is double-checking:',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                        color: accent,
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final f in flags.take(5))
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('• ', style: TextStyle(color: accent)),
                            Expanded(
                              child: Text(f, style: const TextStyle(fontSize: 12.5)),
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
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: () => Navigator.of(context).pop(),
              child: const Text(
                'Done',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DocUploadTile extends StatelessWidget {
  final String label;
  final String? uploadedUrl;
  final bool busy;
  final VoidCallback onCamera;
  final VoidCallback onGallery;

  const _DocUploadTile({
    required this.label,
    required this.uploadedUrl,
    required this.busy,
    required this.onCamera,
    required this.onGallery,
  });

  @override
  Widget build(BuildContext context) {
    final hasFile = uploadedUrl != null && uploadedUrl!.isNotEmpty;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: hasFile
              ? Colors.green.withValues(alpha: 0.5)
              : Colors.grey.withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          Icon(
            hasFile ? Icons.check_circle : Icons.upload_file_outlined,
            color: hasFile ? Colors.green : Colors.grey,
            size: 22,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  hasFile ? 'Uploaded — tap to replace' : 'Not uploaded yet',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: hasFile ? Colors.green : Colors.grey,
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
