import 'dart:async';
import 'dart:typed_data';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sese_core/sese_core.dart';
import '../../services/hub_onboarding_service.dart';

/// Multi-Step Registration & Provisioning Wizard Dialog for Sese Hub admins.
class OnboardingWizardDialog extends StatefulWidget {
  final String? initialIdentifier;
  final OnboardingLookupResult? lookupResult;
  final HubOnboardingService? service;
  final int initialStep;

  const OnboardingWizardDialog({
    super.key,
    this.initialIdentifier,
    this.lookupResult,
    this.service,
    this.initialStep = 0,
  });

  static Future<bool?> show(
    BuildContext context, {
    String? initialIdentifier,
    OnboardingLookupResult? lookupResult,
  }) {
    return showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680, maxHeight: 820),
          child: OnboardingWizardDialog(
            initialIdentifier: initialIdentifier,
            lookupResult: lookupResult,
          ),
        ),
      ),
    );
  }

  @override
  State<OnboardingWizardDialog> createState() => _OnboardingWizardDialogState();
}

class _VehicleUploadState {
  XFile? file;
  Uint8List? bytes;
  String? url;
  bool uploading = false;
  String? error;
}

class _OnboardingWizardDialogState extends State<OnboardingWizardDialog> {
  static const List<String> _nigeriaIdTypes = [
    'NIN',
    "Driver's License",
    "Voter's Card",
    'International Passport',
  ];
  static const List<String> _otherIdTypes = [
    'Government Issued ID',
    'Passport',
  ];
  static const List<String> _customerIdTypes = [
    'NIN',
    "Voter's Card",
    'International Passport',
    "Driver's License",
    'Government Issued ID',
  ];
  static const Set<String> _nonExpiringIdTypes = {'NIN', "Voter's Card"};
  static const List<String> _driverGenders = ['Male', 'Female', 'Other'];
  static const List<String> _customerGenders = [
    'Male',
    'Female',
    'Prefer not to say',
  ];
  static const List<String> _kinRelationshipOptions = [
    'Spouse (Wife / Husband)',
    'Parent (Mother / Father)',
    'Sibling (Brother / Sister)',
    'Sponsor / Employer',
    'Child',
    'Relative / Extended Family',
    'Other',
  ];

  late final HubOnboardingService _service =
      widget.service ?? HubOnboardingService();
  final _picker = ImagePicker();
  final _profileFormKey = GlobalKey<FormState>();
  final _vehicleFormKey = GlobalKey<FormState>();

  late int _currentStep = widget.initialStep.clamp(0, 3);
  bool _isLoading = false;
  String? _errorMessage;

  // Step 1 Controllers, Timer & State
  late final TextEditingController _identifierCtrl;
  final _otpCtrl = TextEditingController();
  bool _otpSent = false;
  bool _otpVerified = false;
  String? _devOtpHint;
  OnboardingLookupResult? _lookupResult;
  Timer? _otpTimer;
  int _otpTimerSeconds = 0;

  // Step 2 Role & Shared Profile (mirrors DriverOnboardingScreen / CustomerVerificationScreen)
  String _selectedRole = 'driver'; // 'customer' | 'driver'
  final _firstNameCtrl = TextEditingController();
  final _lastNameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  String _phoneE164 = '';
  final _emailCtrl = TextEditingController();
  DateTime? _dob;
  String _gender = 'Male';
  String _country = 'Nigeria';
  String _countryCode = 'NG';
  String? _stateOrRegion;
  final _addressCtrl = TextEditingController();

  // Customer-specific fields
  final _occupationCtrl = TextEditingController();
  final _orgNameCtrl = TextEditingController();
  final _orgAddressCtrl = TextEditingController();
  XFile? _proofOfAddressFile;
  String? _proofOfAddressUrl;
  bool _uploadingProofOfAddress = false;

  // Shared Government ID & Live Selfie
  String _idType = 'NIN';
  final _idNumberCtrl = TextEditingController();
  final _idExpiryCtrl = TextEditingController();
  DateTime? _idExpiryDate;
  XFile? _idFrontFile;
  String? _idFrontUrl;
  bool _uploadingIdFront = false;
  XFile? _idBackFile;
  String? _idBackUrl;
  bool _uploadingIdBack = false;
  XFile? _liveSelfieFile;
  String? _liveSelfieUrl;
  bool _uploadingSelfie = false;

  // Driver Next of Kin
  final _kinNameCtrl = TextEditingController();
  String? _selectedKinRelationship;
  final _kinRelationshipOtherCtrl = TextEditingController();
  final _kinPhoneCtrl = TextEditingController();
  String _kinPhoneE164 = '';
  final _kinAddressCtrl = TextEditingController();

  // Step 3 Vehicle Setup (mirrors VehicleRegistrationForm)
  VehicleCategory _selectedCategory = VehicleCategory.car;
  String? _vMake;
  String? _vModel;
  String? _vColor;
  int? _vYear;
  bool _vYearOther = false;
  final _vMakeCustomCtrl = TextEditingController();
  final _vModelCustomCtrl = TextEditingController();
  final _vColorCustomCtrl = TextEditingController();
  final _vYearCustomCtrl = TextEditingController();
  final _vPlateCtrl = TextEditingController();
  final Map<String, _VehicleUploadState> _vehicleUploads = {};
  final Map<String, DateTime> _vehicleExpiries = {};

  @override
  void initState() {
    super.initState();
    _identifierCtrl =
        TextEditingController(text: widget.initialIdentifier ?? '');
    _lookupResult = widget.lookupResult;

    if (_lookupResult != null && _lookupResult!.exists) {
      _prefillFromLookup(_lookupResult!);
    }
  }

  void _prefillFromLookup(OnboardingLookupResult lookup) {
    final u = lookup.userData;
    final d = lookup.driverData;
    final source = <String, dynamic>{
      ...?u,
      ...?d,
    };
    if (source.isEmpty) return;

    final roleVal = u?['role']?.toString();
    if (roleVal == 'customer' || roleVal == 'driver') {
      _selectedRole = roleVal!;
    }

    final first = source['firstName']?.toString().trim() ?? '';
    final last = source['lastName']?.toString().trim() ?? '';
    final full = source['fullName']?.toString().trim() ?? '';
    if (_firstNameCtrl.text.isEmpty) {
      if (first.isNotEmpty) {
        _firstNameCtrl.text = first;
      } else if (full.isNotEmpty) {
        _firstNameCtrl.text = full.split(RegExp(r'\s+')).first;
      }
    }
    if (_lastNameCtrl.text.isEmpty) {
      if (last.isNotEmpty) {
        _lastNameCtrl.text = last;
      } else if (full.isNotEmpty) {
        final parts = full.split(RegExp(r'\s+'));
        if (parts.length > 1) {
          _lastNameCtrl.text = parts.sublist(1).join(' ');
        }
      }
    }

    final phone = source['phoneNumberE164']?.toString().trim() ??
        source['phoneNumber']?.toString().trim() ??
        source['phone']?.toString().trim() ??
        '';
    if (_phoneCtrl.text.isEmpty && phone.isNotEmpty) {
      _phoneCtrl.text = phone;
      _phoneE164 = SesePhoneSanitizer.normalize(phone);
    }

    final email = source['email']?.toString().trim() ?? '';
    if (_emailCtrl.text.isEmpty && email.isNotEmpty) {
      _emailCtrl.text = email;
    }

    final address = source['homeAddress']?.toString().trim() ??
        source['address']?.toString().trim() ??
        '';
    if (_addressCtrl.text.isEmpty && address.isNotEmpty) {
      _addressCtrl.text = address;
    }

    final existingIdType = source['idType']?.toString().trim() ?? '';
    if (existingIdType.isNotEmpty && _idOptions.contains(existingIdType)) {
      _idType = existingIdType;
    }
    final existingIdNum = source['idNumber']?.toString().trim() ??
        source['ninNumber']?.toString().trim() ??
        '';
    if (_idNumberCtrl.text.isEmpty && existingIdNum.isNotEmpty) {
      _idNumberCtrl.text = existingIdNum;
    }
  }

  @override
  void dispose() {
    _otpTimer?.cancel();
    _identifierCtrl.dispose();
    _otpCtrl.dispose();
    _firstNameCtrl.dispose();
    _lastNameCtrl.dispose();
    _phoneCtrl.dispose();
    _emailCtrl.dispose();
    _addressCtrl.dispose();
    _occupationCtrl.dispose();
    _orgNameCtrl.dispose();
    _orgAddressCtrl.dispose();
    _idNumberCtrl.dispose();
    _idExpiryCtrl.dispose();
    _kinNameCtrl.dispose();
    _kinRelationshipOtherCtrl.dispose();
    _kinPhoneCtrl.dispose();
    _kinAddressCtrl.dispose();
    _vMakeCustomCtrl.dispose();
    _vModelCustomCtrl.dispose();
    _vColorCustomCtrl.dispose();
    _vYearCustomCtrl.dispose();
    _vPlateCtrl.dispose();
    super.dispose();
  }

  // ── Step 1 Handlers & Countdown Timer ────────────────────────────────────

  void _startOtpCountdown([int seconds = 300]) {
    _otpTimer?.cancel();
    setState(() {
      _otpTimerSeconds = seconds;
    });
    _otpTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_otpTimerSeconds <= 1) {
        timer.cancel();
        setState(() {
          _otpTimerSeconds = 0;
        });
      } else {
        setState(() {
          _otpTimerSeconds--;
        });
      }
    });
  }

  String _formatTimerString(int totalSeconds) {
    final minutes = (totalSeconds ~/ 60).toString().padLeft(2, '0');
    final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  Future<void> _onSendOtp() async {
    if (_otpTimerSeconds > 0) return; // Disallow tap during active countdown

    final identifier = _identifierCtrl.text.trim();
    if (identifier.isEmpty) {
      setState(() => _errorMessage = 'Please enter an email or phone number.');
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final lookup = await _service.lookupAccount(identifier);
      final otpRes = await _service.sendOtp(identifier);

      _startOtpCountdown(300); // 5-minute descending timer

      setState(() {
        _lookupResult = lookup;
        _otpSent = true;
        _devOtpHint = otpRes.devOtpHint;

        if (lookup.exists && lookup.userData != null) {
          _prefillFromLookup(lookup);
        } else {
          if (identifier.contains('@')) {
            if (_emailCtrl.text.isEmpty) _emailCtrl.text = identifier;
          } else {
            if (_phoneCtrl.text.isEmpty) {
              _phoneCtrl.text = identifier;
              _phoneE164 = SesePhoneSanitizer.normalize(identifier);
            }
          }
        }
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('OTP code dispatched to $identifier.'),
            backgroundColor: Colors.green.shade700,
          ),
        );
      }
    } catch (e) {
      debugPrint('OnboardingWizard sendOtp error: $e');
      String msg = 'Unable to send verification code. Please check connection and try again.';
      if (e is FirebaseFunctionsException && e.message != null && e.message!.isNotEmpty) {
        msg = e.message!;
      }
      setState(() => _errorMessage = msg);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _onVerifyOtp() async {
    final identifier = _identifierCtrl.text.trim();
    final otp = _otpCtrl.text.trim();

    if (otp.length < 6) {
      setState(() => _errorMessage = 'Please enter a valid 6-digit OTP.');
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final verified = await _service.verifyOtp(identifier, otp);
      if (verified) {
        setState(() {
          _otpVerified = true;
          _currentStep = 1;
        });
      } else {
        setState(() => _errorMessage = 'OTP verification failed.');
      }
    } catch (e) {
      debugPrint('OnboardingWizard verifyOtp error: $e');
      String msg = 'Verification failed. Please check the code and try again.';
      if (e is FirebaseFunctionsException && e.message != null && e.message!.isNotEmpty) {
        msg = e.message!;
      }
      setState(() => _errorMessage = msg);
    } finally {
      setState(() => _isLoading = false);
    }
  }

  // ── Shared Registration State Getters & Pickers ───────────────────────────

  List<String> get _idOptions => _selectedRole == 'customer'
      ? _customerIdTypes
      : (_country == 'Nigeria' ? _nigeriaIdTypes : _otherIdTypes);

  bool get _idRequiresExpiry =>
      _selectedRole == 'driver' && !_nonExpiringIdTypes.contains(_idType);

  List<String> get _genderOptions =>
      _selectedRole == 'customer' ? _customerGenders : _driverGenders;

  String get _effectiveKinRelationship {
    if (_selectedKinRelationship == 'Other') {
      return _kinRelationshipOtherCtrl.text.trim().isNotEmpty
          ? _kinRelationshipOtherCtrl.text.trim()
          : 'Other';
    }
    return _selectedKinRelationship ?? '';
  }

  String get _resolvedPhone {
    if (_phoneE164.isNotEmpty) return _phoneE164;
    final raw = _phoneCtrl.text.trim();
    return raw.isEmpty ? '' : SesePhoneSanitizer.normalize(raw);
  }

  String get _resolvedKinPhone {
    if (_kinPhoneE164.isNotEmpty) return _kinPhoneE164;
    final raw = _kinPhoneCtrl.text.trim();
    return raw.isEmpty ? '' : SesePhoneSanitizer.normalize(raw);
  }

  String get _fullName =>
      '${_firstNameCtrl.text.trim()} ${_lastNameCtrl.text.trim()}'.trim();

  VehicleDocumentRequirements get _vehicleReq =>
      VehicleDocumentRequirements.forCategory(_selectedCategory);

  List<String> get _makes =>
      catalogMakes[catalogGroupFor(_selectedCategory)] ?? const [];

  bool get _makeIsOther => _vMake == otherOption;

  List<String>? get _models =>
      (_vMake == null || _makeIsOther) ? null : catalogModels[_vMake];

  bool get _modelIsOther => _vModel == otherOption;

  bool get _colorIsOther => _vColor == otherOption;

  String get _effectiveMake =>
      _makeIsOther ? _vMakeCustomCtrl.text.trim() : (_vMake ?? '');

  String get _effectiveModel {
    final models = _models;
    if (models == null || _modelIsOther) {
      return _vModelCustomCtrl.text.trim();
    }
    return _vModel ?? '';
  }

  String get _effectiveColor =>
      _colorIsOther ? _vColorCustomCtrl.text.trim() : (_vColor ?? '');

  int? get _effectiveYear => _vYearOther
      ? int.tryParse(_vYearCustomCtrl.text.trim())
      : _vYear;

  RideTier? get _previewCarTier {
    final year = _effectiveYear;
    if (_selectedCategory != VehicleCategory.car || year == null) return null;
    return const VehicleTierClassifier().classify(
      category: _selectedCategory,
      manufactureYear: year,
    );
  }

  String _formatDateIso(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  Future<void> _pickDob() async {
    final now = DateTime.now();
    final minAge = _selectedRole == 'driver' ? 18 : 16;
    final latest = DateTime(now.year - minAge, now.month, now.day);
    final initial = _dob ?? DateTime(now.year - 25, now.month, now.day);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial.isAfter(latest) ? latest : initial,
      firstDate: DateTime(1930),
      lastDate: latest,
      helpText: 'Date of Birth',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _dob = picked;
      _errorMessage = null;
    });
  }

  Future<void> _pickIdExpiry() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _idExpiryDate != null && _idExpiryDate!.isAfter(now)
          ? _idExpiryDate!
          : now.add(const Duration(days: 365)),
      firstDate: now,
      lastDate: now.add(const Duration(days: 365 * 15)),
      helpText: '$_idType Expiry Date',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _idExpiryDate = picked;
      _idExpiryCtrl.text = _formatDateIso(picked);
      _errorMessage = null;
    });
  }

  Future<ImageSource?> _chooseImageSource(String title, {required bool cameraOnly}) async {
    if (cameraOnly) return ImageSource.camera;
    return showDialog<ImageSource>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(title),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, ImageSource.camera),
            child: const Row(
              children: [
                Icon(Icons.photo_camera_outlined),
                SizedBox(width: 12),
                Text('Take photo'),
              ],
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, ImageSource.gallery),
            child: const Row(
              children: [
                Icon(Icons.photo_library_outlined),
                SizedBox(width: 12),
                Text('Choose from gallery'),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _pickAndUploadProfileDoc({
    required String slotKey,
    required String title,
    required bool cameraOnly,
    required void Function(XFile file, bool uploading, String? url) onState,
  }) async {
    final source = await _chooseImageSource(title, cameraOnly: cameraOnly);
    if (source == null || !mounted) return;

    try {
      final XFile? photo = await ImageCompressionService.pickAndCompressImage(
        source: source,
        picker: _picker,
        preferredCameraDevice:
            cameraOnly ? CameraDevice.front : CameraDevice.rear,
        maxDimension: cameraOnly ? 1280 : 1600,
        quality: 85,
      );
      if (photo == null || !mounted) return;
      final bytes = await photo.readAsBytes();
      onState(photo, true, null);
      setState(() => _errorMessage = null);

      final folder = _selectedRole == 'driver' ? 'drivers' : 'customers';
      final path =
          '$folder/admin_onboarding/${slotKey}_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final url =
          await _service.uploadVerificationPhoto(path: path, bytes: bytes);
      if (!mounted) return;
      onState(photo, false, url);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uploadingIdFront = false;
        _uploadingIdBack = false;
        _uploadingSelfie = false;
        _uploadingProofOfAddress = false;
        _errorMessage = '$title upload failed: $e';
      });
    }
  }

  Future<void> _pickVehicleSlot(VehicleDocSlot slot) async {
    final source = await _chooseImageSource(slot.label, cameraOnly: false);
    if (source == null || !mounted) return;
    final up = _vehicleUploads.putIfAbsent(slot.key, () => _VehicleUploadState());
    try {
      final XFile? photo = await ImageCompressionService.pickAndCompressImage(
        source: source,
        picker: _picker,
        preferredCameraDevice: CameraDevice.rear,
        maxDimension: 1600,
        quality: 85,
      );
      if (photo == null || !mounted) return;
      final bytes = await photo.readAsBytes();
      setState(() {
        up.file = photo;
        up.bytes = bytes;
        up.uploading = true;
        up.error = null;
        _errorMessage = null;
      });

      final path =
          'drivers/admin_onboarding/vehicle_${slot.key}_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final url =
          await _service.uploadVerificationPhoto(path: path, bytes: bytes);
      if (!mounted) return;
      setState(() {
        up.url = url;
        up.uploading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        up.uploading = false;
        up.error = 'Upload failed';
        _errorMessage = '${slot.label} upload failed: $e';
      });
    }
  }

  Future<void> _pickVehicleExpiry(VehicleDocSlot slot) async {
    final now = DateTime.now();
    final current = _vehicleExpiries[slot.key];
    final picked = await showDatePicker(
      context: context,
      initialDate: current != null && current.isAfter(now)
          ? current
          : now.add(const Duration(days: 365)),
      firstDate: now,
      lastDate: now.add(const Duration(days: 365 * 10)),
      helpText: '${slot.label} Expiry Date',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _vehicleExpiries[slot.key] = picked;
      _errorMessage = null;
    });
  }

  // ── Final Submission ──────────────────────────────────────────────────────

  Future<void> _submitRegistration() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final isDriver = _selectedRole == 'driver';
      final effectiveYear = _effectiveYear ?? DateTime.now().year;
      final vehicleDocs = <String, String>{
        for (final slot in _vehicleReq.slots)
          if (_vehicleUploads[slot.key]?.url != null)
            slot.label: _vehicleUploads[slot.key]!.url!,
      };
      final vehicleExpiriesIso = <String, String>{
        for (final entry in _vehicleExpiries.entries)
          entry.key: entry.value.toIso8601String(),
      };

      final payload = AdminRegistrationPayload(
        role: _selectedRole,
        fullName: _fullName,
        firstName: _firstNameCtrl.text.trim(),
        lastName: _lastNameCtrl.text.trim(),
        phone: _resolvedPhone,
        email: _emailCtrl.text.trim().isNotEmpty ? _emailCtrl.text.trim() : null,
        address: _addressCtrl.text.trim().isNotEmpty
            ? _addressCtrl.text.trim()
            : null,
        dateOfBirth: _dob != null ? _formatDateIso(_dob!) : null,
        gender: _gender,
        country: _country,
        stateOrRegion: _stateOrRegion,
        ninNumber: _idType == 'NIN' && _idNumberCtrl.text.trim().isNotEmpty
            ? _idNumberCtrl.text.trim()
            : null,
        idType: _idType,
        idNumber: _idNumberCtrl.text.trim().isNotEmpty
            ? _idNumberCtrl.text.trim()
            : null,
        idExpiryDate: _idExpiryDate?.toIso8601String(),
        idFrontUrl: _idFrontUrl,
        idBackUrl: _idBackUrl,
        proofOfAddressUrl: !isDriver ? _proofOfAddressUrl : null,
        occupation: !isDriver && _occupationCtrl.text.trim().isNotEmpty
            ? _occupationCtrl.text.trim()
            : null,
        orgName: !isDriver && _orgNameCtrl.text.trim().isNotEmpty
            ? _orgNameCtrl.text.trim()
            : null,
        orgAddress: !isDriver && _orgAddressCtrl.text.trim().isNotEmpty
            ? _orgAddressCtrl.text.trim()
            : null,
        nextOfKin: isDriver
            ? {
                'name': _kinNameCtrl.text.trim(),
                'relationship': _effectiveKinRelationship,
                'phone': _resolvedKinPhone,
                'address': _kinAddressCtrl.text.trim(),
              }
            : null,
        driverDetails: isDriver
            ? {
                if (_idType.toLowerCase().contains('license') &&
                    _idNumberCtrl.text.trim().isNotEmpty)
                  'licenseNumber': _idNumberCtrl.text.trim(),
                if (_idType.toLowerCase().contains('license') &&
                    _idExpiryDate != null)
                  'licenseExpiry': _idExpiryDate!.toIso8601String(),
              }
            : null,
        vehicleDetails: isDriver && _effectiveMake.isNotEmpty
            ? {
                'category': _selectedCategory.name,
                'make': _effectiveMake,
                'model': _effectiveModel,
                'year': effectiveYear,
                'licensePlate': _vehicleReq.requiresLicensePlate
                    ? _vPlateCtrl.text.trim().toUpperCase()
                    : '',
                'color': _effectiveColor,
                if (_previewCarTier != null) 'tier': _previewCarTier!.name,
                'documents': vehicleDocs,
                if (vehicleExpiriesIso.isNotEmpty)
                  'documentExpiries': vehicleExpiriesIso,
              }
            : null,
        livePhotoUrl: _liveSelfieUrl,
      );

      final res = await _service.registerUser(payload);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(res['message']?.toString() ?? 'User registered successfully!'),
            backgroundColor: Colors.green.shade700,
          ),
        );
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      debugPrint('OnboardingWizard register error: $e');
      String msg = 'Unable to complete registration. Please check your details and try again.';
      if (e is FirebaseFunctionsException) {
        if (e.code == 'already-exists') {
          msg = 'Please check your details and try again.';
        } else if (e.message != null && e.message!.isNotEmpty) {
          msg = e.message!;
        }
      }
      setState(() => _errorMessage = msg);
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // ── UI Render ─────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Admin Onboarding & Registration'),
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () => Navigator.of(context).pop(false),
        ),
      ),
      body: Column(
        children: [
          // Step Progress Bar
          LinearProgressIndicator(
            value: (_currentStep + 1) / 4,
            backgroundColor: theme.colorScheme.surfaceContainerHighest,
          ),
          Padding(
            padding: const EdgeInsets.all(12.0),
            child: Row(
              children: [
                Expanded(child: _stepHeader(0, '1. Lookup & OTP')),
                Expanded(child: _stepHeader(1, '2. Profile')),
                Expanded(child: _stepHeader(2, '3. Vehicle')),
                Expanded(child: _stepHeader(3, '4. Review')),
              ],
            ),
          ),
          const Divider(height: 1),

          if (_errorMessage != null)
            Container(
              width: double.infinity,
              color: Colors.red.shade50,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.error_outline, color: Colors.red, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _errorMessage!,
                      style: TextStyle(color: Colors.red.shade900, fontSize: 13),
                    ),
                  ),
                ],
              ),
            ),

          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: _buildCurrentStepView(),
            ),
          ),

          // Bottom Action Bar
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: theme.colorScheme.surface,
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.05),
                  blurRadius: 4,
                  offset: const Offset(0, -2),
                ),
              ],
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                if (_currentStep > 0)
                  OutlinedButton.icon(
                    onPressed: _isLoading ? null : () => setState(() => _currentStep--),
                    icon: const Icon(Icons.arrow_back),
                    label: const Text('Back'),
                  )
                else
                  const SizedBox.shrink(),
                _buildNextOrSubmitButton(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stepHeader(int step, String title) {
    final active = _currentStep == step;
    final done = _currentStep > step;
    return Column(
      children: [
        CircleAvatar(
          radius: 12,
          backgroundColor: done
              ? Colors.green
              : active
                  ? Theme.of(context).colorScheme.primary
                  : Colors.grey.shade400,
          child: done
              ? const Icon(Icons.check, size: 14, color: Colors.white)
              : Text(
                  '${step + 1}',
                  style: const TextStyle(fontSize: 11, color: Colors.white),
                ),
        ),
        const SizedBox(height: 4),
        Text(
          title,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 11,
            fontWeight: active ? FontWeight.bold : FontWeight.normal,
            color: active ? Theme.of(context).colorScheme.primary : Colors.grey.shade700,
          ),
        ),
      ],
    );
  }

  Widget _buildCurrentStepView() {
    switch (_currentStep) {
      case 0:
        return _buildStep1LookupAndOtp();
      case 1:
        return _buildStep2ProfileDetails();
      case 2:
        return _buildStep3VehicleSetup();
      case 3:
        return _buildStep4ReviewAndSubmit();
      default:
        return const SizedBox.shrink();
    }
  }

  // ── Step 1 UI ─────────────────────────────────────────────────────────────

  Widget _buildStep1LookupAndOtp() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Step 1: Lookup & OTP Verification',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        const Text(
          'Search for an existing user account or start a new registration by entering their phone number or email address.',
          style: TextStyle(color: Colors.grey, fontSize: 13),
        ),
        const SizedBox(height: 20),
        TextField(
          controller: _identifierCtrl,
          decoration: InputDecoration(
            labelText: 'Email Address or Phone Number',
            hintText: 'e.g., driver@sese.app or +2348012345678',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              icon: const Icon(Icons.search),
              onPressed: (_isLoading || _otpTimerSeconds > 0) ? null : _onSendOtp,
            ),
          ),
        ),
        const SizedBox(height: 12),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: (_isLoading || _otpTimerSeconds > 0) ? null : _onSendOtp,
            icon: Icon(
              _otpTimerSeconds > 0
                  ? Icons.timer_outlined
                  : (_otpSent ? Icons.refresh_rounded : Icons.send_rounded),
            ),
            label: Text(
              _otpTimerSeconds > 0
                  ? 'Resend OTP in ${_formatTimerString(_otpTimerSeconds)}'
                  : (_otpSent ? 'Resend OTP Code' : 'Send OTP Code'),
            ),
          ),
        ),

        if (_lookupResult != null) ...[
          const SizedBox(height: 20),
          Card(
            color: _lookupResult!.exists ? Colors.blue.shade50 : Colors.green.shade50,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Icon(
                    _lookupResult!.exists ? Icons.person_search : Icons.person_add,
                    color: _lookupResult!.exists ? Colors.blue : Colors.green,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _lookupResult!.exists ? 'Existing Account Found' : 'New Account',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        Text(
                          _lookupResult!.message ?? '',
                          style: const TextStyle(fontSize: 12),
                        ),
                        if (_lookupResult!.missingSteps.isNotEmpty)
                          Text(
                            'Missing Steps: ${_lookupResult!.missingSteps.join(", ")}',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.orange),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],

        if (_otpSent) ...[
          const SizedBox(height: 24),
          const Divider(),
          const SizedBox(height: 12),
          const Text(
            'Enter Received 6-Digit OTP Code',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _otpCtrl,
            keyboardType: TextInputType.number,
            maxLength: 6,
            decoration: InputDecoration(
              labelText: '6-Digit OTP Code',
              hintText: '123456',
              border: const OutlineInputBorder(),
              helperText: _devOtpHint != null ? 'Dev Mode OTP Hint: $_devOtpHint' : null,
              helperStyle: const TextStyle(color: Colors.purple, fontWeight: FontWeight.bold),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _isLoading ? null : _onVerifyOtp,
              icon: const Icon(Icons.verified),
              label: const Text('Verify OTP & Proceed'),
            ),
          ),
        ],
      ],
    );
  }

  // ── Step 2 UI (Matches DriverOnboardingScreen & CustomerVerificationScreen) ─

  Widget _sectionHeader(String title, IconData icon) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Icon(icon, size: 18, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Text(
            title,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }

  Widget _buildStep2ProfileDetails() {
    final isDriver = _selectedRole == 'driver';
    final effectiveGender = _genderOptions.contains(_gender)
        ? _gender
        : _genderOptions.first;
    final effectiveIdType = _idOptions.contains(_idType)
        ? _idType
        : _idOptions.first;

    return Form(
      key: _profileFormKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isDriver
                ? 'Step 2: Personal Information'
                : 'Step 2: Identity Verification',
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          const Text(
            'Select Account Role:',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(
                value: 'customer',
                label: Text('Customer'),
                icon: Icon(Icons.person),
              ),
              ButtonSegment(
                value: 'driver',
                label: Text('Driver'),
                icon: Icon(Icons.directions_car),
              ),
            ],
            selected: {_selectedRole},
            onSelectionChanged: (val) => setState(() {
              _selectedRole = val.first;
              _errorMessage = null;
              if (!_genderOptions.contains(_gender)) {
                _gender = _genderOptions.first;
              }
              if (!_idOptions.contains(_idType)) {
                _idType = _idOptions.first;
              }
            }),
          ),
          const SizedBox(height: 20),
          _sectionHeader('1 · Personal information', Icons.person_outline),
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
              const SizedBox(width: 12),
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
          SesePhoneInputField(
            controller: _phoneCtrl,
            labelText: 'Phone Number',
            initialValue: _phoneCtrl.text,
            autoValidateMode: AutovalidateMode.onUserInteraction,
            onChanged: (e164) => _phoneE164 = e164,
            validator: (v) {
              if (v == null || v.trim().isEmpty) return 'Phone is required';
              final normalized = SesePhoneSanitizer.normalize(v);
              if (!SesePhoneSanitizer.isValidE164(normalized)) {
                return 'Enter a valid international phone number';
              }
              return null;
            },
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _emailCtrl,
            keyboardType: TextInputType.emailAddress,
            decoration: const InputDecoration(
              labelText: 'Email Address (optional)',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.cake_outlined),
                  label: Text(
                    _dob == null
                        ? 'Date of Birth'
                        : '${_dob!.day}/${_dob!.month}/${_dob!.year}',
                  ),
                  onPressed: _isLoading ? null : _pickDob,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: DropdownButtonFormField<String>(
                  key: ValueKey('gender_${_selectedRole}_$effectiveGender'),
                  initialValue: effectiveGender,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Gender',
                    border: OutlineInputBorder(),
                  ),
                  items: _genderOptions
                      .map((g) => DropdownMenuItem(value: g, child: Text(g)))
                      .toList(),
                  onChanged: (v) =>
                      setState(() => _gender = v ?? effectiveGender),
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          _sectionHeader(
            isDriver ? '2 · Home address' : '2 · Residential address',
            Icons.map_outlined,
          ),
          Row(
            children: [
              Expanded(
                child: SeseCountryDropdownFormField(
                  initialValue: _country,
                  labelText: 'Country',
                  decoration: const InputDecoration(
                    labelText: 'Country',
                    border: OutlineInputBorder(),
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 10, vertical: 14),
                  ),
                  onChanged: (info) {
                    if (info == null) return;
                    setState(() {
                      _country = info.countryName;
                      _countryCode = info.countryCode;
                      _stateOrRegion = null;
                      if (isDriver) {
                        _idType = _country == 'Nigeria'
                            ? 'NIN'
                            : 'Government Issued ID';
                      }
                    });
                  },
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: SeseStateDropdownFormField(
                  countryCode: _countryCode,
                  value: _stateOrRegion,
                  onChanged: (val) => setState(() => _stateOrRegion = val),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _addressCtrl,
            maxLines: isDriver ? 1 : 2,
            decoration: InputDecoration(
              labelText: isDriver ? 'Address' : 'Full Residential Address',
              border: const OutlineInputBorder(),
            ),
            validator: (v) =>
                (v == null || v.trim().isEmpty) ? 'Required' : null,
          ),
          if (!isDriver) ...[
            const SizedBox(height: 12),
            DocumentUploadCard(
              label: 'Proof of Address (optional)',
              file: _proofOfAddressFile,
              placeholderIcon: Icons.home_outlined,
              helpText: 'Utility bill, tenancy agreement, or bank statement',
              disabled: _uploadingProofOfAddress || _isLoading,
              onPick: () => _pickAndUploadProfileDoc(
                slotKey: 'proof_of_address',
                title: 'Proof of Address',
                cameraOnly: false,
                onState: (file, uploading, url) => setState(() {
                  _proofOfAddressFile = file;
                  _uploadingProofOfAddress = uploading;
                  if (url != null) _proofOfAddressUrl = url;
                }),
              ),
              onRetake: () => _pickAndUploadProfileDoc(
                slotKey: 'proof_of_address',
                title: 'Proof of Address',
                cameraOnly: false,
                onState: (file, uploading, url) => setState(() {
                  _proofOfAddressFile = file;
                  _uploadingProofOfAddress = uploading;
                  if (url != null) _proofOfAddressUrl = url;
                }),
              ),
            ),
            const SizedBox(height: 20),
            _sectionHeader(
              '3 · Employment / Organisation',
              Icons.business_outlined,
            ),
            TextFormField(
              controller: _occupationCtrl,
              decoration: const InputDecoration(
                labelText: 'Occupation / Student Status',
                border: OutlineInputBorder(),
              ),
              validator: (v) =>
                  (v == null || v.trim().isEmpty) ? 'Required' : null,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _orgNameCtrl,
              decoration: const InputDecoration(
                labelText: 'Organisation or Company Name (optional)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _orgAddressCtrl,
              decoration: const InputDecoration(
                labelText: 'Official Work Address (optional)',
                border: OutlineInputBorder(),
              ),
            ),
          ],
          const SizedBox(height: 20),
          _sectionHeader(
            isDriver
                ? '3 · Government ID & photo verification'
                : '4 · Government ID & biometric selfie',
            Icons.badge_outlined,
          ),
          DropdownButtonFormField<String>(
            key: ValueKey('idtype_${_selectedRole}_${_country}_$effectiveIdType'),
            initialValue: effectiveIdType,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'ID Document Type',
              border: OutlineInputBorder(),
            ),
            items: _idOptions
                .map((t) => DropdownMenuItem(value: t, child: Text(t)))
                .toList(),
            onChanged: (v) => setState(() {
              _idType = v ?? effectiveIdType;
              if (!_idRequiresExpiry) {
                _idExpiryDate = null;
                _idExpiryCtrl.clear();
              }
            }),
          ),
          const SizedBox(height: 12),
          TextFormField(
            controller: _idNumberCtrl,
            decoration: InputDecoration(
              labelText: '$effectiveIdType Number',
              border: const OutlineInputBorder(),
            ),
            validator: (v) =>
                (v == null || v.trim().isEmpty) ? 'Required' : null,
          ),
          if (_idRequiresExpiry) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: Icon(
                _idExpiryDate != null
                    ? Icons.event_available
                    : Icons.calendar_today_outlined,
              ),
              label: Text(
                _idExpiryDate != null
                    ? '$effectiveIdType Expiry: ${_formatDateIso(_idExpiryDate!)}'
                    : 'Select $effectiveIdType Expiry Date *',
              ),
              onPressed: _isLoading ? null : _pickIdExpiry,
            ),
          ],
          const SizedBox(height: 12),
          DocumentUploadCard(
            label: 'Government ID (Front) *',
            file: _idFrontFile,
            placeholderIcon: Icons.credit_card_outlined,
            helpText: _uploadingIdFront
                ? 'Uploading ID Front...'
                : _idFrontUrl != null
                    ? 'ID Front uploaded'
                    : 'Take photo or choose from gallery',
            disabled: _uploadingIdFront || _isLoading,
            onPick: () => _pickAndUploadProfileDoc(
              slotKey: 'id_front',
              title: 'Government ID (Front)',
              cameraOnly: false,
              onState: (file, uploading, url) => setState(() {
                _idFrontFile = file;
                _uploadingIdFront = uploading;
                if (url != null) _idFrontUrl = url;
              }),
            ),
            onRetake: () => _pickAndUploadProfileDoc(
              slotKey: 'id_front',
              title: 'Government ID (Front)',
              cameraOnly: false,
              onState: (file, uploading, url) => setState(() {
                _idFrontFile = file;
                _uploadingIdFront = uploading;
                if (url != null) _idFrontUrl = url;
              }),
            ),
          ),
          const SizedBox(height: 8),
          DocumentUploadCard(
            label: 'Government ID (Back) (optional)',
            file: _idBackFile,
            placeholderIcon: Icons.credit_card_outlined,
            helpText: _uploadingIdBack
                ? 'Uploading ID Back...'
                : _idBackUrl != null
                    ? 'ID Back uploaded'
                    : 'Take photo or choose from gallery',
            disabled: _uploadingIdBack || _isLoading,
            onPick: () => _pickAndUploadProfileDoc(
              slotKey: 'id_back',
              title: 'Government ID (Back)',
              cameraOnly: false,
              onState: (file, uploading, url) => setState(() {
                _idBackFile = file;
                _uploadingIdBack = uploading;
                if (url != null) _idBackUrl = url;
              }),
            ),
            onRetake: () => _pickAndUploadProfileDoc(
              slotKey: 'id_back',
              title: 'Government ID (Back)',
              cameraOnly: false,
              onState: (file, uploading, url) => setState(() {
                _idBackFile = file;
                _uploadingIdBack = uploading;
                if (url != null) _idBackUrl = url;
              }),
            ),
          ),
          const SizedBox(height: 8),
          DocumentUploadCard(
            label: 'Live Selfie Verification *',
            file: _liveSelfieFile,
            placeholderIcon: Icons.face_retouching_natural,
            isCameraOnly: true,
            helpText: _uploadingSelfie
                ? 'Uploading Live Selfie...'
                : _liveSelfieUrl != null
                    ? 'Live Selfie uploaded'
                    : 'Camera only — capture user live on site',
            disabled: _uploadingSelfie || _isLoading,
            onPick: () => _pickAndUploadProfileDoc(
              slotKey: 'live_selfie',
              title: 'Live Selfie Verification',
              cameraOnly: true,
              onState: (file, uploading, url) => setState(() {
                _liveSelfieFile = file;
                _uploadingSelfie = uploading;
                if (url != null) _liveSelfieUrl = url;
              }),
            ),
            onRetake: () => _pickAndUploadProfileDoc(
              slotKey: 'live_selfie',
              title: 'Live Selfie Verification',
              cameraOnly: true,
              onState: (file, uploading, url) => setState(() {
                _liveSelfieFile = file;
                _uploadingSelfie = uploading;
                if (url != null) _liveSelfieUrl = url;
              }),
            ),
          ),
          if (isDriver) ...[
            const SizedBox(height: 20),
            _sectionHeader(
              '4 · Next of Kin / Guarantor',
              Icons.family_restroom_outlined,
            ),
            TextFormField(
              controller: _kinNameCtrl,
              decoration: const InputDecoration(
                labelText: 'Next of Kin Full Name',
                border: OutlineInputBorder(),
              ),
              validator: (v) =>
                  (v == null || v.trim().isEmpty) ? 'Required' : null,
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _selectedKinRelationship,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Relationship',
                border: OutlineInputBorder(),
              ),
              items: _kinRelationshipOptions
                  .map((r) => DropdownMenuItem(value: r, child: Text(r)))
                  .toList(),
              onChanged: (v) =>
                  setState(() => _selectedKinRelationship = v),
              validator: (v) =>
                  (v == null || v.isEmpty) ? 'Please select relationship' : null,
            ),
            if (_selectedKinRelationship == 'Other') ...[
              const SizedBox(height: 12),
              TextFormField(
                controller: _kinRelationshipOtherCtrl,
                decoration: const InputDecoration(
                  labelText: 'Specify Relationship',
                  border: OutlineInputBorder(),
                ),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Required' : null,
              ),
            ],
            const SizedBox(height: 12),
            SesePhoneInputField(
              controller: _kinPhoneCtrl,
              labelText: 'Next of Kin Phone Number',
              initialValue: _kinPhoneCtrl.text,
              onChanged: (e164) => _kinPhoneE164 = e164,
              validator: (v) {
                if (v == null || v.trim().isEmpty) return 'Phone is required';
                final normalized = SesePhoneSanitizer.normalize(v);
                if (!SesePhoneSanitizer.isValidE164(normalized)) {
                  return 'Enter a valid international phone number';
                }
                return null;
              },
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _kinAddressCtrl,
              decoration: const InputDecoration(
                labelText: 'Next of Kin Residential Address',
                border: OutlineInputBorder(),
              ),
              validator: (v) =>
                  (v == null || v.trim().isEmpty) ? 'Required' : null,
            ),
          ],
        ],
      ),
    );
  }

  // ── Step 3 UI (Matches VehicleRegistrationForm) ───────────────────────────

  Widget _buildStep3VehicleSetup() {
    if (_selectedRole == 'customer') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Step 3: Vehicle Setup (Skipped)',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.grey.shade100,
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Text(
              'Customer accounts do not require vehicle registration. Tap Next to continue.',
            ),
          ),
        ],
      );
    }

    final req = _vehicleReq;
    final previewTier = _previewCarTier;
    final effectiveYear = _effectiveYear;

    return Form(
      key: _vehicleFormKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Register New Vehicle to Fleet',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text(
            'All newly registered vehicles will undergo administrative verification.',
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
          const SizedBox(height: 16),
          DropdownButtonFormField<VehicleCategory>(
            initialValue: _selectedCategory,
            isExpanded: true,
            decoration: const InputDecoration(
              labelText: 'Vehicle Scope Category',
              border: OutlineInputBorder(),
            ),
            items: VehicleCategory.values
                .map(
                  (cat) => DropdownMenuItem(
                    value: cat,
                    child: Text(cat.displayName, overflow: TextOverflow.ellipsis),
                  ),
                )
                .toList(),
            onChanged: (cat) {
              if (cat == null || cat == _selectedCategory) return;
              setState(() {
                _selectedCategory = cat;
                _vMake = null;
                _vModel = null;
                _vMakeCustomCtrl.clear();
                _vModelCustomCtrl.clear();
                _vPlateCtrl.clear();
                _vehicleUploads.clear();
                _vehicleExpiries.clear();
                _errorMessage = null;
              });
            },
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  key: ValueKey('vmake_${_selectedCategory.name}_$_vMake'),
                  initialValue: _vMake,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'Vehicle Make',
                    hintText: 'Select make',
                    border: OutlineInputBorder(),
                  ),
                  items: [
                    for (final m in _makes)
                      DropdownMenuItem(
                        value: m,
                        child: Text(m, overflow: TextOverflow.ellipsis),
                      ),
                    const DropdownMenuItem(
                      value: otherOption,
                      child: Text(otherOption),
                    ),
                  ],
                  onChanged: (v) => setState(() {
                    _vMake = v;
                    _vModel = null;
                    _vModelCustomCtrl.clear();
                  }),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(child: _buildVehicleModelField()),
            ],
          ),
          if (_makeIsOther) ...[
            const SizedBox(height: 12),
            TextFormField(
              controller: _vMakeCustomCtrl,
              decoration: const InputDecoration(
                labelText: 'Custom Make',
                hintText: 'e.g. Innoson',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
          if (_modelIsOther) ...[
            const SizedBox(height: 12),
            TextFormField(
              controller: _vModelCustomCtrl,
              decoration: const InputDecoration(
                labelText: 'Custom Model',
                hintText: 'e.g. Fox RS',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(child: _buildVehicleYearField()),
              const SizedBox(width: 12),
              Expanded(child: _buildVehicleColorField()),
            ],
          ),
          if (_colorIsOther) ...[
            const SizedBox(height: 12),
            TextFormField(
              controller: _vColorCustomCtrl,
              decoration: const InputDecoration(
                labelText: 'Custom Color',
                hintText: 'e.g. Champagne',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
          if (req.requiresLicensePlate) ...[
            const SizedBox(height: 12),
            TextFormField(
              controller: _vPlateCtrl,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: 'License Plate Number',
                hintText: 'e.g. LAG-123-XY',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
          if (_selectedCategory == VehicleCategory.car &&
              previewTier != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.blue.shade50,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  const Icon(Icons.auto_awesome, color: Colors.blue),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Auto-Assigned Ride-Hailing Tier: ${previewTier.defaultDisplayName} (Year $effectiveYear)',
                      style: TextStyle(
                        color: Colors.blue.shade900,
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          const Text(
            'Required Documentation Upload:',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final slot in req.documents) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _buildVehicleDocChip(slot),
                    if (slot.requiresExpiry) _buildVehicleExpiryChip(slot),
                  ],
                ),
                const SizedBox(height: 8),
              ],
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Inspection Photos:',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
              TextButton.icon(
                icon: const Icon(Icons.help_outline, size: 18),
                label: const Text('View Photo Guide'),
                onPressed: _showVehiclePhotoGuide,
              ),
            ],
          ),
          Text(
            '${req.inspections.length} angle${req.inspections.length == 1 ? '' : 's'} required for ${_selectedCategory.displayName}.',
            style: const TextStyle(fontSize: 12, color: Colors.grey),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final slot in req.inspections) _buildVehicleDocChip(slot),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildVehicleModelField() {
    final models = _models;
    if (models == null) {
      if (_vMake == null) {
        return const TextField(
          enabled: false,
          decoration: InputDecoration(
            labelText: 'Vehicle Model',
            hintText: 'Select make first',
            border: OutlineInputBorder(),
          ),
        );
      }
      return TextFormField(
        controller: _vModelCustomCtrl,
        decoration: const InputDecoration(
          labelText: 'Vehicle Model',
          hintText: 'e.g. Fox RS',
          border: OutlineInputBorder(),
        ),
        onChanged: (_) => setState(() {}),
      );
    }
    return DropdownButtonFormField<String>(
      key: ValueKey('vmodel_${_vMake}_$_vModel'),
      initialValue: _vModel,
      isExpanded: true,
      decoration: const InputDecoration(
        labelText: 'Vehicle Model',
        hintText: 'Select model',
        border: OutlineInputBorder(),
      ),
      items: [
        for (final m in models)
          DropdownMenuItem(
            value: m,
            child: Text(m, overflow: TextOverflow.ellipsis),
          ),
        const DropdownMenuItem(value: otherOption, child: Text(otherOption)),
      ],
      onChanged: (v) => setState(() {
        _vModel = v;
        _vModelCustomCtrl.clear();
      }),
    );
  }

  Widget _buildVehicleYearField() {
    final years = catalogYears();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        DropdownButtonFormField<String>(
          initialValue: _vYearOther ? otherOption : _vYear?.toString(),
          isExpanded: true,
          decoration: const InputDecoration(
            labelText: 'Manufacture Year',
            border: OutlineInputBorder(),
          ),
          items: [
            for (final y in years) DropdownMenuItem(value: '$y', child: Text('$y')),
            const DropdownMenuItem(value: otherOption, child: Text(otherOption)),
          ],
          onChanged: (v) => setState(() {
            if (v == otherOption) {
              _vYear = null;
              _vYearOther = true;
            } else {
              _vYear = int.tryParse(v ?? '');
              _vYearOther = false;
              _vYearCustomCtrl.clear();
            }
          }),
        ),
        if (_vYearOther) ...[
          const SizedBox(height: 12),
          TextFormField(
            controller: _vYearCustomCtrl,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'Custom Year',
              hintText: 'e.g. 1990',
              border: OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ],
      ],
    );
  }

  Widget _buildVehicleColorField() {
    return DropdownButtonFormField<String>(
      initialValue: _vColor,
      isExpanded: true,
      decoration: const InputDecoration(
        labelText: 'Color',
        hintText: 'Select color',
        border: OutlineInputBorder(),
      ),
      items: [
        for (final c in catalogColors)
          DropdownMenuItem(value: c, child: Text(c)),
        const DropdownMenuItem(value: otherOption, child: Text(otherOption)),
      ],
      onChanged: (v) => setState(() {
        _vColor = v;
        _vColorCustomCtrl.clear();
      }),
    );
  }

  Widget _buildVehicleDocChip(VehicleDocSlot slot) {
    final up = _vehicleUploads[slot.key];
    final attached = up?.url != null;
    final bytes = up?.bytes;

    return ActionChip(
      avatar: up?.uploading == true
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : bytes != null
              ? ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: Image.memory(
                    bytes,
                    width: 20,
                    height: 20,
                    fit: BoxFit.cover,
                  ),
                )
              : Icon(
                  attached ? Icons.check_circle : Icons.upload_file,
                  color: attached ? Colors.green : Colors.grey,
                  size: 18,
                ),
      label: Text(
        attached
            ? '${slot.label} (Attached)'
            : up?.uploading == true
                ? 'Uploading ${slot.label}…'
                : 'Upload ${slot.label}',
        style: TextStyle(
          color: attached ? Colors.green.shade800 : Colors.black87,
          fontWeight: attached ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      onPressed: up?.uploading == true ? null : () => _pickVehicleSlot(slot),
    );
  }

  Widget _buildVehicleExpiryChip(VehicleDocSlot slot) {
    final exp = _vehicleExpiries[slot.key];
    final hasExp = exp != null;
    final expStr = hasExp ? _formatDateIso(exp) : null;
    return ActionChip(
      avatar: Icon(
        hasExp ? Icons.event_available : Icons.calendar_today_outlined,
        size: 16,
        color: hasExp ? Colors.blue.shade800 : Colors.orange.shade800,
      ),
      label: Text(
        hasExp ? 'Exp: $expStr' : 'Expiry Date * (${slot.label})',
        style: TextStyle(
          fontSize: 12,
          fontWeight: hasExp ? FontWeight.bold : FontWeight.w500,
          color: hasExp ? Colors.blue.shade900 : Colors.orange.shade900,
        ),
      ),
      onPressed: _isLoading ? null : () => _pickVehicleExpiry(slot),
    );
  }

  Future<void> _showVehiclePhotoGuide() async {
    final inspections = _vehicleReq.inspections;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${_selectedCategory.displayName} Photo Guide'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final slot in inspections) ...[
                Text(
                  slot.label,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 2),
                Text(slot.guide, style: const TextStyle(fontSize: 13)),
                const SizedBox(height: 12),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }

  // ── Step 4 UI (Review & Submit) ───────────────────────────────────────────

  Widget _buildStep4ReviewAndSubmit() {
    final isDriver = _selectedRole == 'driver';
    final effectiveYear = _effectiveYear;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Step 4: Review & Submission',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Summary of Account Provisioning:',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const Divider(),
                Text('Role: ${_selectedRole.toUpperCase()}'),
                Text('Full Name: $_fullName'),
                Text('Phone: $_resolvedPhone'),
                if (_emailCtrl.text.trim().isNotEmpty)
                  Text('Email: ${_emailCtrl.text.trim()}'),
                if (_dob != null)
                  Text('Date of Birth: ${_formatDateIso(_dob!)}'),
                Text('Gender: $_gender'),
                Text(
                  'Location: ${_stateOrRegion != null ? '$_stateOrRegion, ' : ''}$_country',
                ),
                Text('Address: ${_addressCtrl.text.trim()}'),
                Text('ID Document: $_idType (${_idNumberCtrl.text.trim()})'),
                Text(
                  'Live Selfie: ${_liveSelfieUrl != null ? 'Captured & Uploaded' : 'Not uploaded'}',
                ),
                if (isDriver && _kinNameCtrl.text.trim().isNotEmpty)
                  Text(
                    'Next of Kin: ${_kinNameCtrl.text.trim()} ($_effectiveKinRelationship)',
                  ),
                if (isDriver && _effectiveMake.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  const Divider(),
                  Text('Vehicle Category: ${_selectedCategory.displayName}'),
                  Text(
                    'Vehicle: ${effectiveYear ?? ''} $_effectiveMake $_effectiveModel ($_effectiveColor)',
                  ),
                  if (_vehicleReq.requiresLicensePlate &&
                      _vPlateCtrl.text.trim().isNotEmpty)
                    Text('Plate Number: ${_vPlateCtrl.text.trim().toUpperCase()}'),
                  Text(
                    'Vehicle Uploads: ${_vehicleUploads.values.where((u) => u.url != null).length}/${_vehicleReq.slots.length} attached',
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.amber.shade50,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.amber.shade700, width: 1.5),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.lock, color: Colors.amber.shade900),
                  const SizedBox(width: 8),
                  Text(
                    'Self-Verification Lock Enforced',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Colors.amber.shade900,
                      fontSize: 15,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                'Zero-Trust Security Rule: Because you are provisioning this account as Admin, backend rules prohibit your admin account from self-approving its verification status. The profile will be submitted in "Pending Verification" state until reviewed by an independent admin account.',
                style: TextStyle(color: Colors.amber.shade900, fontSize: 13),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String? _validateStep2Profile() {
    if (!(_profileFormKey.currentState?.validate() ?? false)) {
      return 'Please complete all required profile fields above.';
    }
    if (_dob == null) {
      return 'Please select the user\'s date of birth.';
    }
    if (_stateOrRegion == null || _stateOrRegion!.isEmpty) {
      return 'Please select a state / region.';
    }
    if (_idRequiresExpiry && _idExpiryDate == null) {
      return 'Please select an expiry date for $_idType.';
    }
    if (_uploadingIdFront || _uploadingIdBack || _uploadingSelfie || _uploadingProofOfAddress) {
      return 'Please wait for pending document uploads to finish.';
    }
    if (_idFrontUrl == null) {
      return 'Please upload the front of the Government ID.';
    }
    if (_liveSelfieUrl == null) {
      return 'A live selfie capture is required for verification.';
    }
    return null;
  }

  String? _validateStep3Vehicle() {
    if (_selectedRole == 'customer') return null;
    if (_effectiveMake.isEmpty ||
        _effectiveModel.isEmpty ||
        _effectiveColor.isEmpty ||
        _effectiveYear == null) {
      return 'Please complete Vehicle Make, Model, Manufacture Year, and Color.';
    }
    final req = _vehicleReq;
    if (req.requiresLicensePlate && _vPlateCtrl.text.trim().isEmpty) {
      return 'Please enter the vehicle License Plate Number.';
    }
    if (_vehicleUploads.values.any((u) => u.uploading)) {
      return 'Please wait for vehicle uploads to finish.';
    }
    for (final slot in req.slots) {
      if (_vehicleUploads[slot.key]?.url == null) {
        return 'Please upload: ${slot.label}.';
      }
      if (slot.requiresExpiry && _vehicleExpiries[slot.key] == null) {
        return 'Please select an expiry date for ${slot.label}.';
      }
    }
    return null;
  }

  void _onNextStepPressed() {
    if (_currentStep == 1) {
      final err = _validateStep2Profile();
      if (err != null) {
        setState(() => _errorMessage = err);
        return;
      }
    } else if (_currentStep == 2) {
      final err = _validateStep3Vehicle();
      if (err != null) {
        setState(() => _errorMessage = err);
        return;
      }
    }
    setState(() {
      _errorMessage = null;
      _currentStep++;
    });
  }

  Widget _buildNextOrSubmitButton() {
    if (_currentStep == 0) {
      return FilledButton.icon(
        onPressed: _otpVerified ? () => setState(() => _currentStep = 1) : null,
        icon: const Icon(Icons.arrow_forward),
        label: const Text('Next'),
      );
    }

    if (_currentStep < 3) {
      return FilledButton.icon(
        onPressed: _isLoading ? null : _onNextStepPressed,
        icon: const Icon(Icons.arrow_forward),
        label: const Text('Next'),
      );
    }

    return FilledButton.icon(
      onPressed: _isLoading ? null : _submitRegistration,
      style: FilledButton.styleFrom(backgroundColor: Colors.green.shade700),
      icon: const Icon(Icons.check_circle),
      label: const Text('Submit & Provision Account'),
    );
  }
}
