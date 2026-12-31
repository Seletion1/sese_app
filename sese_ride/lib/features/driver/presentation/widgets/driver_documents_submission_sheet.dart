import 'dart:io';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sese_core/sese_core.dart';

import 'guided_photo_sample_illustration.dart';
import 'roadside_grace_helpers.dart';

enum _ProfileWizardStep {
  basicInfo,
  contactAddress,
  liveSelfie,
  selectIdType,
  enterIdNumber,
  idFrontPhoto,
  idBackPhoto,
  separateDriverLicense,
  reviewSubmit,
}

/// Full-screen, step-by-step **Driver Profile Identity Wizard** (one
/// requirement per screen) with bold vector sample guides before camera
/// capture. Strictly personal identity — zero vehicle fields.
///
/// Respects all live switches from `platformConfig/driverOnboardingConfig`
/// (`requireIdBackPhoto`, `requireSeparateDriverLicense`) and skips any step
/// whose switch is `false`.
class DriverDocumentsSubmissionSheet extends StatefulWidget {
  final String driverId;
  final Map<String, dynamic> initialDriverData;

  /// Optional test seam overriding the live Hub onboarding config stream.
  final DriverOnboardingConfig? onboardingConfig;

  /// Optional test seam for camera capture.
  final ImagePicker? imagePicker;

  /// Optional callback invoked when the driver taps Done after submission.
  /// Defaults to popping the wizard route.
  final VoidCallback? onCompleted;

  /// Optional callback invoked when the driver taps Close or Back on step 1.
  /// Defaults to popping the wizard route.
  final VoidCallback? onClose;

  const DriverDocumentsSubmissionSheet({
    super.key,
    required this.driverId,
    required this.initialDriverData,
    this.onboardingConfig,
    this.imagePicker,
    this.onCompleted,
    this.onClose,
  });

  /// Opens the wizard as a full-screen route (clean on phones, tablets, and iPad).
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
    await Navigator.of(context, rootNavigator: true).push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => DriverDocumentsSubmissionSheet(
          driverId: driverId,
          initialDriverData: data,
          onboardingConfig: onboardingConfig,
        ),
      ),
    );
  }

  @override
  State<DriverDocumentsSubmissionSheet> createState() =>
      _DriverDocumentsSubmissionSheetState();
}

class _DriverDocumentsSubmissionSheetState
    extends State<DriverDocumentsSubmissionSheet> {
  late final ImagePicker _picker;

  late final TextEditingController _firstNameCtrl;
  late final TextEditingController _lastNameCtrl;
  late final TextEditingController _dobCtrl;
  late final TextEditingController _phoneCtrl;
  late final TextEditingController _emailCtrl;
  late final TextEditingController _addressCtrl;
  late final TextEditingController _idNumberCtrl;
  late final TextEditingController _licenseNoCtrl;

  String _idType = 'NIN';
  String? _selfieUrl;
  String? _selfieLocalPath;
  String? _idFrontUrl;
  String? _idFrontLocalPath;
  String? _idBackUrl;
  String? _idBackLocalPath;
  String? _driversLicenseFrontUrl;
  String? _driversLicenseBackUrl;

  int _stepIndex = 0;
  bool _uploading = false;
  bool _submitting = false;
  String? _error;
  Map<String, dynamic>? _submissionResult;

  static const List<({String id, String title, String subtitle, String hint, IconData icon})>
      _idTypes = [
    (
      id: 'NIN',
      title: 'NIN',
      subtitle: 'National Identification Number (11 digits)',
      hint: 'e.g. 12345678901',
      icon: Icons.badge_outlined,
    ),
    (
      id: "Driver's License",
      title: "Driver's License",
      subtitle: 'Official FRSC / government driver license',
      hint: 'e.g. ABC12345DE67',
      icon: Icons.credit_card_outlined,
    ),
    (
      id: "Voter's Card",
      title: "Voter's Card",
      subtitle: 'Permanent Voter Card (PVC)',
      hint: 'e.g. 90F5B12345678901234',
      icon: Icons.how_to_vote_outlined,
    ),
    (
      id: 'International Passport',
      title: 'International Passport',
      subtitle: 'Valid passport bio-data page',
      hint: 'e.g. A12345678',
      icon: Icons.menu_book_outlined,
    ),
  ];

  @override
  void initState() {
    super.initState();
    _picker = widget.imagePicker ?? ImagePicker();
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
    _idNumberCtrl = TextEditingController(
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
    // Never treat a generic OAuth/Google profile avatar (`photoUrl`) as a
    // captured live selfie — only accept an explicit `selfieUrl` from a real
    // camera capture.
    final rawSelfie = _nonEmptyStr(d['selfieUrl']);
    _selfieUrl = (rawSelfie != null &&
            !rawSelfie.toLowerCase().contains('googleusercontent.com'))
        ? rawSelfie
        : null;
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
    _idNumberCtrl.dispose();
    _licenseNoCtrl.dispose();
    super.dispose();
  }

  List<_ProfileWizardStep> _stepsFor(DriverOnboardingConfig cfg) => [
        _ProfileWizardStep.basicInfo,
        _ProfileWizardStep.contactAddress,
        _ProfileWizardStep.liveSelfie,
        _ProfileWizardStep.selectIdType,
        _ProfileWizardStep.enterIdNumber,
        _ProfileWizardStep.idFrontPhoto,
        if (cfg.requireIdBackPhoto) _ProfileWizardStep.idBackPhoto,
        if (cfg.shouldAskSeparateDriverLicense(_idType))
          _ProfileWizardStep.separateDriverLicense,
        _ProfileWizardStep.reviewSubmit,
      ];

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
        _error = null;
      });
    }
  }

  Future<void> _captureAndUpload({
    required String slotKey,
    required void Function(String url, String localPath) onUploaded,
    ImageSource source = ImageSource.camera,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
  }) async {
    if (_uploading || _submitting) return;
    try {
      final picked = await _picker.pickImage(
        source: source,
        preferredCameraDevice: preferredCameraDevice,
        imageQuality: 85,
        maxWidth: 1600,
      );
      if (picked == null) return;
      setState(() {
        _uploading = true;
        _error = null;
      });
      final Uint8List rawBytes = await picked.readAsBytes();
      final Uint8List bytes = await ImageCompressionService.compressBytes(
        rawBytes,
      );
      final ts = DateTime.now().millisecondsSinceEpoch;
      final path = 'driver_documents/${widget.driverId}/${slotKey}_$ts.jpg';
      final ref = FirebaseStorage.instance.ref(path);
      await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
      final url = await ref.getDownloadURL();
      if (!mounted) return;
      setState(() => onUploaded(url, picked.path));
    } on FirebaseException catch (e, st) {
      debugPrint(
        'DriverDocumentsSubmissionSheet._captureAndUpload($slotKey) '
        'FirebaseException(${e.code}): ${e.message}\n$st',
      );
      if (!mounted) return;
      setState(() {
        _error = e.code == 'unauthorized' || e.code == 'permission-denied'
            ? 'Upload permission error. Please sign out and back in, then try again.'
            : 'Could not upload photo (${e.code}). Please try again.';
      });
    } catch (e, st) {
      debugPrint(
        'DriverDocumentsSubmissionSheet._captureAndUpload($slotKey) error: $e\n$st',
      );
      if (!mounted) return;
      setState(() => _error = 'Failed to capture or upload image. Please try again.');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  String? _validateStep(_ProfileWizardStep step) {
    switch (step) {
      case _ProfileWizardStep.basicInfo:
        if (_firstNameCtrl.text.trim().isEmpty ||
            _lastNameCtrl.text.trim().isEmpty) {
          return 'Please enter your First Name and Last Name.';
        }
        if (_dobCtrl.text.trim().isEmpty) {
          return 'Please select your Date of Birth.';
        }
        return null;
      case _ProfileWizardStep.contactAddress:
        if (_phoneCtrl.text.trim().isEmpty) {
          return 'Please enter your Phone Number.';
        }
        if (_addressCtrl.text.trim().isEmpty) {
          return 'Please enter your Home / Residential Address.';
        }
        return null;
      case _ProfileWizardStep.liveSelfie:
        if (_selfieUrl == null || _selfieUrl!.isEmpty) {
          return 'Please take a clear live selfie using your camera.';
        }
        return null;
      case _ProfileWizardStep.selectIdType:
        return null;
      case _ProfileWizardStep.enterIdNumber:
        if (_idNumberCtrl.text.trim().length < 5) {
          return 'Please enter a valid $_idType number.';
        }
        return null;
      case _ProfileWizardStep.idFrontPhoto:
        if (_idFrontUrl == null || _idFrontUrl!.isEmpty) {
          return 'Please capture a clear front photo of your $_idType.';
        }
        return null;
      case _ProfileWizardStep.idBackPhoto:
        if (_idBackUrl == null || _idBackUrl!.isEmpty) {
          return 'Please capture a clear back photo of your $_idType.';
        }
        return null;
      case _ProfileWizardStep.separateDriverLicense:
        if (_licenseNoCtrl.text.trim().isEmpty ||
            _driversLicenseFrontUrl == null ||
            _driversLicenseBackUrl == null) {
          return "Please enter your Driver's License number and capture both front and back photos.";
        }
        return null;
      case _ProfileWizardStep.reviewSubmit:
        return null;
    }
  }

  Future<void> _submit(DriverOnboardingConfig cfg) async {
    if (_submitting || _uploading) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    final askSeparateLicense = cfg.shouldAskSeparateDriverLicense(_idType);
    try {
      final callable = FirebaseFunctions.instance.httpsCallable(
        'submitDriverVerificationDocuments',
        options: HttpsCallableOptions(timeout: const Duration(seconds: 25)),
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
        if (_selfieUrl != null && _selfieUrl!.isNotEmpty)
          'selfieUrl': _selfieUrl,
        'idType': _idType,
        'nationalIdentificationNumber': _idNumberCtrl.text.trim(),
        'idNumber': _idNumberCtrl.text.trim(),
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
      return _buildWizard(context, widget.onboardingConfig!);
    }
    return StreamBuilder<DriverOnboardingConfig>(
      stream: DriverOnboardingConfigService.instance.streamConfig(),
      initialData: DriverOnboardingConfigService.instance.currentConfig,
      builder: (context, snap) => _buildWizard(
        context,
        snap.data ?? DriverOnboardingConfig.defaults,
      ),
    );
  }

  Widget _buildWizard(BuildContext context, DriverOnboardingConfig cfg) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    if (_submissionResult != null) {
      return Scaffold(
        backgroundColor: cs.surface,
        body: _buildResultView(context, _submissionResult!),
      );
    }

    final steps = _stepsFor(cfg);
    final idx = _stepIndex.clamp(0, steps.length - 1);
    final step = steps[idx];
    final progress = (idx + 1) / steps.length;

    void goBack() {
      setState(() => _error = null);
      if (idx > 0) {
        setState(() => _stepIndex = idx - 1);
      } else if (widget.onClose != null) {
        widget.onClose!();
      } else {
        Navigator.of(context).pop();
      }
    }

    Future<void> onPrimaryPressed() async {
      // Photo guide steps open the camera directly when no photo is captured yet
      if (step == _ProfileWizardStep.liveSelfie &&
          (_selfieUrl == null || _selfieUrl!.isEmpty)) {
        await _captureAndUpload(
          slotKey: 'selfie',
          preferredCameraDevice: CameraDevice.front,
          onUploaded: (u, p) {
            _selfieUrl = u;
            _selfieLocalPath = p;
          },
        );
        return;
      }
      if (step == _ProfileWizardStep.idFrontPhoto &&
          (_idFrontUrl == null || _idFrontUrl!.isEmpty)) {
        await _captureAndUpload(
          slotKey: 'id_front',
          onUploaded: (u, p) {
            _idFrontUrl = u;
            _idFrontLocalPath = p;
          },
        );
        return;
      }
      if (step == _ProfileWizardStep.idBackPhoto &&
          (_idBackUrl == null || _idBackUrl!.isEmpty)) {
        await _captureAndUpload(
          slotKey: 'id_back',
          onUploaded: (u, p) {
            _idBackUrl = u;
            _idBackLocalPath = p;
          },
        );
        return;
      }
      if (step == _ProfileWizardStep.reviewSubmit) {
        await _submit(cfg);
        return;
      }

      final err = _validateStep(step);
      if (err != null) {
        setState(() => _error = err);
        return;
      }
      setState(() {
        _error = null;
        if (idx < steps.length - 1) _stepIndex = idx + 1;
      });
    }

    final String primaryLabel;
    if (step == _ProfileWizardStep.reviewSubmit) {
      primaryLabel = _submitting ? 'Verifying…' : 'Submit for Verification';
    } else if ((step == _ProfileWizardStep.liveSelfie &&
            _hasValidCapture(_selfieUrl, _selfieLocalPath)) ||
        (step == _ProfileWizardStep.idFrontPhoto &&
            _hasValidCapture(_idFrontUrl, _idFrontLocalPath)) ||
        (step == _ProfileWizardStep.idBackPhoto &&
            _hasValidCapture(_idBackUrl, _idBackLocalPath))) {
      primaryLabel = 'Use Photo';
    } else {
      primaryLabel = _uploading ? 'Uploading…' : 'Continue';
    }

    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Top bar: Back (left), Step X of Y (center), Close (right)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 12, 4),
                  child: Row(
                    children: [
                      IconButton(
                        key: const Key('profile_wizard_back_btn'),
                        onPressed: _submitting ? null : goBack,
                        icon: const Icon(Icons.arrow_back),
                      ),
                      Expanded(
                        child: Text(
                          'Step ${idx + 1} of ${steps.length}',
                          textAlign: TextAlign.center,
                          style: tt.labelLarge?.copyWith(
                            color: cs.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton(
                        key: const Key('profile_wizard_close_btn'),
                        onPressed: _submitting
                            ? null
                            : () {
                                if (widget.onClose != null) {
                                  widget.onClose!();
                                } else {
                                  Navigator.of(context).pop();
                                }
                              },
                        child: const Text('Close'),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 4,
                      backgroundColor: cs.surfaceContainerHighest,
                      valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                    ),
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_error != null) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: 14),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: cs.errorContainer,
                              borderRadius: BorderRadius.circular(14),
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
                        _buildStepContent(context, step, cfg),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                  child: FilledButton(
                    key: const Key('submit_driver_verification_docs_btn'),
                    onPressed:
                        (_uploading || _submitting) ? null : onPrimaryPressed,
                    child: (_uploading || _submitting)
                        ? SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: cs.onPrimary,
                            ),
                          )
                        : Text(primaryLabel),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStepContent(
    BuildContext context,
    _ProfileWizardStep step,
    DriverOnboardingConfig cfg,
  ) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    switch (step) {
      case _ProfileWizardStep.basicInfo:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Basic information',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Enter your legal name and date of birth exactly as printed on your Government ID.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 22),
            TextFormField(
              key: const Key('identity_first_name_field'),
              controller: _firstNameCtrl,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(labelText: 'First Name'),
            ),
            const SizedBox(height: 14),
            TextFormField(
              key: const Key('identity_last_name_field'),
              controller: _lastNameCtrl,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(labelText: 'Last Name'),
            ),
            const SizedBox(height: 14),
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
            ),
          ],
        );

      case _ProfileWizardStep.contactAddress:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Contact & address',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Confirm your phone number, email, and home address.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 22),
            TextFormField(
              key: const Key('identity_phone_field'),
              controller: _phoneCtrl,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(labelText: 'Phone Number'),
            ),
            const SizedBox(height: 14),
            TextFormField(
              key: const Key('identity_email_field'),
              controller: _emailCtrl,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: 'Email'),
            ),
            const SizedBox(height: 14),
            TextFormField(
              key: const Key('identity_address_field'),
              controller: _addressCtrl,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Home / Residential Address',
              ),
            ),
          ],
        );

      case _ProfileWizardStep.liveSelfie:
        return _buildPhotoGuideStep(
          context,
          title: 'Live selfie',
          tip:
              'Hold your phone at eye level in good light with your full face clearly visible.',
          kind: GuidedSampleKind.liveSelfie,
          uploadedUrl: _selfieUrl,
          localPath: _selfieLocalPath,
          onRetakeCamera: () => _captureAndUpload(
            slotKey: 'selfie',
            preferredCameraDevice: CameraDevice.front,
            onUploaded: (u, p) {
              _selfieUrl = u;
              _selfieLocalPath = p;
            },
          ),
          onGallery: null,
        );

      case _ProfileWizardStep.selectIdType:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Select Government ID',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Choose one valid government-issued ID to verify your identity.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            for (final item in _idTypes) ...[
              _SelectableOptionCard(
                title: item.title,
                subtitle: item.subtitle,
                icon: item.icon,
                selected: _idType == item.id,
                onTap: () => setState(() => _idType = item.id),
              ),
              const SizedBox(height: 10),
            ],
          ],
        );

      case _ProfileWizardStep.enterIdNumber:
        final meta = _idTypes.firstWhere(
          (e) => e.id == _idType,
          orElse: () => _idTypes.first,
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Enter $_idType number',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              meta.subtitle,
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 22),
            TextFormField(
              key: const Key('identity_id_number_field'),
              controller: _idNumberCtrl,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(
                labelText: '$_idType Number',
                hintText: meta.hint,
              ),
            ),
          ],
        );

      case _ProfileWizardStep.idFrontPhoto:
        return _buildPhotoGuideStep(
          context,
          title: '$_idType front photo',
          tip:
              'Place your ID flat in good light with your Name, DOB, and photo clearly visible.',
          kind: GuidedSampleKind.idFront,
          uploadedUrl: _idFrontUrl,
          localPath: _idFrontLocalPath,
          onRetakeCamera: () => _captureAndUpload(
            slotKey: 'id_front',
            onUploaded: (u, p) {
              _idFrontUrl = u;
              _idFrontLocalPath = p;
            },
          ),
          onGallery: () => _captureAndUpload(
            slotKey: 'id_front',
            source: ImageSource.gallery,
            onUploaded: (u, p) {
              _idFrontUrl = u;
              _idFrontLocalPath = p;
            },
          ),
        );

      case _ProfileWizardStep.idBackPhoto:
        return _buildPhotoGuideStep(
          context,
          title: '$_idType back photo',
          tip: 'Place the back of your ID flat in good light with no glare.',
          kind: GuidedSampleKind.idBack,
          uploadedUrl: _idBackUrl,
          localPath: _idBackLocalPath,
          onRetakeCamera: () => _captureAndUpload(
            slotKey: 'id_back',
            onUploaded: (u, p) {
              _idBackUrl = u;
              _idBackLocalPath = p;
            },
          ),
          onGallery: () => _captureAndUpload(
            slotKey: 'id_back',
            source: ImageSource.gallery,
            onUploaded: (u, p) {
              _idBackUrl = u;
              _idBackLocalPath = p;
            },
          ),
        );

      case _ProfileWizardStep.separateDriverLicense:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              "Driver's License",
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              "Enter your Driver's License number and upload clear front & back photos.",
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _licenseNoCtrl,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: "Driver's License Number",
              ),
            ),
            const SizedBox(height: 14),
            _CompactCaptureRow(
              label: "Driver's License Front",
              uploaded: _driversLicenseFrontUrl != null,
              onTap: () => _captureAndUpload(
                slotKey: 'drivers_license_front',
                onUploaded: (u, _) => _driversLicenseFrontUrl = u,
              ),
            ),
            const SizedBox(height: 10),
            _CompactCaptureRow(
              label: "Driver's License Back",
              uploaded: _driversLicenseBackUrl != null,
              onTap: () => _captureAndUpload(
                slotKey: 'drivers_license_back',
                onUploaded: (u, _) => _driversLicenseBackUrl = u,
              ),
            ),
          ],
        );

      case _ProfileWizardStep.reviewSubmit:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Review & submit',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Check your personal details before submitting for instant AI verification.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _SummaryRow(
                    label: 'Full Name',
                    value:
                        '${_firstNameCtrl.text.trim()} ${_lastNameCtrl.text.trim()}',
                  ),
                  _SummaryRow(
                    label: 'Date of Birth',
                    value: _dobCtrl.text.trim(),
                  ),
                  _SummaryRow(
                    label: 'Phone',
                    value: _phoneCtrl.text.trim(),
                  ),
                  if (_emailCtrl.text.trim().isNotEmpty)
                    _SummaryRow(
                      label: 'Email',
                      value: _emailCtrl.text.trim(),
                    ),
                  _SummaryRow(
                    label: 'Address',
                    value: _addressCtrl.text.trim(),
                  ),
                  _SummaryRow(
                    label: _idType,
                    value: _idNumberCtrl.text.trim(),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                if (_selfieUrl != null)
                  _ThumbnailBadge(
                    label: 'Live Selfie',
                    localPath: _selfieLocalPath,
                  ),
                if (_idFrontUrl != null)
                  _ThumbnailBadge(
                    label: '$_idType Front',
                    localPath: _idFrontLocalPath,
                  ),
                if (cfg.requireIdBackPhoto && _idBackUrl != null)
                  _ThumbnailBadge(
                    label: '$_idType Back',
                    localPath: _idBackLocalPath,
                  ),
              ],
            ),
          ],
        );
    }
  }

  bool _hasValidCapture(String? uploadedUrl, String? localPath) {
    if (uploadedUrl == null || uploadedUrl.trim().isEmpty) return false;
    if (localPath != null && File(localPath).existsSync()) return true;
    return uploadedUrl.startsWith('http://') ||
        uploadedUrl.startsWith('https://');
  }

  Widget _buildPhotoGuideStep(
    BuildContext context, {
    required String title,
    required String tip,
    required GuidedSampleKind kind,
    required String? uploadedUrl,
    required String? localPath,
    required VoidCallback onRetakeCamera,
    VoidCallback? onGallery,
  }) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final hasLocalFile = localPath != null && File(localPath).existsSync();
    final hasPhoto = _hasValidCapture(uploadedUrl, localPath);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 10),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.check, size: 18, color: cs.onSurface),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                tip,
                style: tt.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.35,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 24),
        if (hasPhoto && !_uploading) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(18),
            child: hasLocalFile
                ? Image.file(
                    File(localPath),
                    height: 240,
                    width: double.infinity,
                    fit: BoxFit.cover,
                  )
                : Image.network(
                    uploadedUrl!,
                    height: 240,
                    width: double.infinity,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) =>
                        GuidedPhotoSampleIllustration(kind: kind, height: 250),
                  ),
          ),
          const SizedBox(height: 12),
          Center(
            child: TextButton.icon(
              onPressed: _uploading ? null : onRetakeCamera,
              icon: const Icon(Icons.refresh),
              label: const Text('Retake Photo'),
            ),
          ),
        ] else ...[
          GuidedPhotoSampleIllustration(kind: kind, height: 250),
          if (onGallery != null) ...[
            const SizedBox(height: 12),
            Center(
              child: TextButton(
                onPressed: _uploading ? null : onGallery,
                child: const Text('Or choose from gallery'),
              ),
            ),
          ],
        ],
      ],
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
    final String title;
    final String subtitle;

    if (isVerified) {
      icon = Icons.check_circle_rounded;
      title = 'Identity Verified!';
      subtitle =
          'Your personal details and Government ID matched automatically. Full driver access is unlocked immediately.';
    } else if (isUnderReviewGrace) {
      final remaining = reviewGraceExpiresAt != null
          ? formatGraceRemaining(reviewGraceExpiresAt)
          : '24h';
      icon = Icons.hourglass_top_rounded;
      title = 'Forwarded to Our Review Team';
      subtitle =
          'Our review desk is double-checking your ID submission. Your one-time 24-hour review grace is active ($remaining).';
    } else {
      icon = Icons.support_agent_rounded;
      title = 'Sent to Human Review Desk';
      subtitle =
          'Your Government ID is with our review team. We will notify you as soon as your profile is approved.';
    }

    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 28),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: cs.primary.withValues(alpha: 0.14),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(icon, color: cs.primary, size: 48),
                  ),
                ),
                const SizedBox(height: 18),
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
                  const SizedBox(height: 18),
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
                            child: Text('• $f', style: tt.bodySmall),
                          ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: () {
                    if (widget.onCompleted != null) {
                      widget.onCompleted!();
                    } else {
                      Navigator.of(context).pop();
                    }
                  },
                  child: const Text('Done'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SelectableOptionCard extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _SelectableOptionCard({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Material(
      color: selected
          ? cs.primary.withValues(alpha: 0.16)
          : cs.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(icon, color: selected ? cs.primary : cs.onSurfaceVariant),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Icon(
                selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompactCaptureRow extends StatelessWidget {
  final String label;
  final bool uploaded;
  final VoidCallback onTap;

  const _CompactCaptureRow({
    required this.label,
    required this.uploaded,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Material(
      color: uploaded
          ? cs.primary.withValues(alpha: 0.14)
          : cs.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Icon(
                uploaded ? Icons.check_circle_rounded : Icons.camera_alt_outlined,
                color: uploaded ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              Text(
                uploaded ? 'Retake' : 'Capture',
                style: tt.labelLarge?.copyWith(
                  color: cs.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SummaryRow extends StatelessWidget {
  final String label;
  final String value;

  const _SummaryRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? '—' : value,
              style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _ThumbnailBadge extends StatelessWidget {
  final String label;
  final String? localPath;

  const _ThumbnailBadge({required this.label, this.localPath});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Container(
      width: 112,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: localPath != null && File(localPath!).existsSync()
                ? Image.file(
                    File(localPath!),
                    height: 64,
                    width: 96,
                    fit: BoxFit.cover,
                  )
                : SizedBox(
                    height: 64,
                    width: 96,
                    child: Icon(Icons.check_circle_rounded, color: cs.primary),
                  ),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: tt.labelSmall?.copyWith(fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}
