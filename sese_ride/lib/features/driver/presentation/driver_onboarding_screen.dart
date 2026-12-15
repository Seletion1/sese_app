import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';

import '../../auth/login_page.dart';
import '../../home/customer_home_shell.dart';
import '../../home/driver_home_shell.dart';
import '../../permissions/permission_onboarding_gate.dart';
import '../../settings/role_controller.dart';
import '../../../core/services/user_session_state_service.dart';
import '../../../widgets/location_picker_map.dart';

/// Step 2 of driver registration: Driver Personal Information Form.
///
/// Reached immediately after driver "Create Account" (email/password or
/// Google) with `drivers/{uid}.verificationStatus == 'pending_onboarding'`.
///
/// Sections:
/// 1. Personal information — first/last name, phone, date of birth
///    (18+ age verification), gender.
/// 2. Home address — Google Places autocomplete + interactive map view
///    (search, tap to pin) producing `latitude/longitude`.
/// 3. Government ID — country-aware document type (Nigeria: NIN / Driver's
///    License / Voter's Card / International Passport; other countries:
///    Government Issued ID / Passport), front + back uploads, and a
///    camera-only live selfie (no gallery) for face verification, plus
///    emergency (next of kin) contact details.
/// 4. Submission writes `drivers/{driverId}` with
///    `verificationStatus: 'pending'`, `isProfileVerified: false`,
///    `isVehicleVerified: false`, `canGoOnline: false`, then routes to
///    Driver Home (persistent pending-verification banner).
class DriverOnboardingScreen extends StatefulWidget {
  final AppUser user;
  final AuthRepository auth;

  /// Injectable seams for tests / offline previews.
  final DriverOnboardingService? onboardingService;
  final ImagePicker? imagePicker;

  const DriverOnboardingScreen({
    super.key,
    required this.user,
    required this.auth,
    this.onboardingService,
    this.imagePicker,
  });

  @override
  State<DriverOnboardingScreen> createState() => _DriverOnboardingScreenState();
}

class _DriverOnboardingScreenState extends State<DriverOnboardingScreen> {
  final _formKey = GlobalKey<FormState>();

  late final TextEditingController _firstName;
  late final TextEditingController _lastName;
  late final TextEditingController _phone;
  late final TextEditingController _address;
  late final TextEditingController _idNumber;
  late final TextEditingController _driversLicenseNumber;
  late final TextEditingController _kinName;
  late final TextEditingController _kinRelationship;
  late final TextEditingController _kinRelationshipOther;
  late final TextEditingController _kinPhone;

  static const List<String> _kinRelationshipOptions = [
    'Spouse (Wife / Husband)',
    'Parent (Mother / Father)',
    'Sibling (Brother / Sister)',
    'Sponsor / Employer',
    'Child',
    'Relative / Extended Family',
    'Other',
  ];
  String? _selectedKinRelationship;

  DateTime? _dob;
  String _gender = 'Male';
  String _country = 'Nigeria';
  String? _stateOrRegion; // Dynamically dependent on _country
  String _idType = 'NIN';
  String _vehicleType = 'Car / Sedan';

  static const List<String> _vehicleTypeOptions = [
    'Motorcycle',
    'Tricycle (Keke)',
    'Car / Sedan',
    'Mini Van',
    'Cargo Van / Truck',
    'Bicycle',
  ];

  static const _nigeriaIdTypes = [
    'NIN',
    "Driver's License",
    "Voter's Card",
    'International Passport',
  ];
  static const _otherIdTypes = ['Government Issued ID', 'Passport'];
  static const _nonExpiringIdTypes = {'NIN', "Voter's Card"};

  String get _effectiveKinRelationship {
    if (_selectedKinRelationship == 'Other') {
      return _kinRelationshipOther.text.trim().isNotEmpty
          ? _kinRelationshipOther.text.trim()
          : 'Other';
    }
    return _selectedKinRelationship ?? _kinRelationship.text.trim();
  }

  List<String> get _idOptions =>
      _country == 'Nigeria' ? _nigeriaIdTypes : _otherIdTypes;

  // Map pin state (default: Lagos).
  LatLng _pin = const LatLng(6.5244, 3.3792);

  // Google Places autocomplete state (predictions resolve on tap).
  List<PlacePrediction> _suggestions = [];
  Timer? _debounce;
  bool _searching = false;

  /// True when the user selected a verified autocomplete suggestion AND
  /// coordinates were resolved from it. Clears whenever the address field
  /// changes again (user modified the text after selecting).
  ///
  /// Used to decide whether the "Pin Home Location" map step is mandatory:
  /// - `true` → coordinates are already resolved; map pin is optional.
  /// - `false` → coordinates are unverified; map pinning is required.
  bool _suggestionConfirmed = false;

  XFile? _idFront;
  XFile? _idBack;
  XFile? _selfie;

  bool _submitting = false;

  late final DriverOnboardingService _service;

  String _phoneNumberE164 = '';
  Timer? _autoSaveTimer;

  @override
  void initState() {
    super.initState();
    final parts = widget.user.fullName.trim().split(RegExp(r'\s+'));
    _firstName = TextEditingController(
        text: parts.isEmpty ? '' : parts.first);
    _lastName = TextEditingController(
        text: parts.length < 2 ? '' : parts.sublist(1).join(' '));
    final initialClean = SesePhoneSanitizer.cleanPhoneNumber(
      widget.user.phoneNumber,
      SesePhoneSanitizer.getDialCode('NG'),
    );
    _phone = TextEditingController(text: initialClean);
    _address = TextEditingController();
    _idNumber = TextEditingController();
    _driversLicenseNumber = TextEditingController();
    _kinName = TextEditingController();
    _kinRelationship = TextEditingController();
    _kinRelationshipOther = TextEditingController();
    _kinPhone = TextEditingController();
    _kinAddress = TextEditingController();
    _idExpiry = TextEditingController();
    _service = widget.onboardingService ?? DriverOnboardingService();

    // Attach listeners for persistent draft autosaving
    _firstName.addListener(_scheduleAutoSave);
    _lastName.addListener(_scheduleAutoSave);
    _phone.addListener(_scheduleAutoSave);
    _address.addListener(_scheduleAutoSave);
    _idNumber.addListener(_scheduleAutoSave);
    _kinName.addListener(_scheduleAutoSave);
    _kinRelationship.addListener(_scheduleAutoSave);
    _kinRelationshipOther.addListener(_scheduleAutoSave);
    _kinPhone.addListener(_scheduleAutoSave);
    _kinAddress.addListener(_scheduleAutoSave);
    _idExpiry.addListener(_scheduleAutoSave);

    // Restore draft and recover from potential Android process death
    _restoreDraftAndRecover();
  }

  late final TextEditingController _kinAddress;
  late final TextEditingController _idExpiry;
  DateTime? _idExpiryDate;

  void _scheduleAutoSave() {
    if (_submitting) return;
    _autoSaveTimer?.cancel();
    _autoSaveTimer = Timer(const Duration(milliseconds: 300), _saveDraftNow);
  }

  Future<void> _saveDraftNow() async {
    if (!mounted) return;
    final draft = DriverOnboardingDraft(
      firstName: _firstName.text.trim(),
      lastName: _lastName.text.trim(),
      phone: _phone.text.trim(),
      dob: _dob != null
          ? '${_dob!.year.toString().padLeft(4, '0')}-${_dob!.month.toString().padLeft(2, '0')}-${_dob!.day.toString().padLeft(2, '0')}'
          : '',
      gender: _gender,
      country: _country,
      stateOrRegion: _stateOrRegion,
      address: _address.text.trim(),
      addressLat: _pin.latitude,
      addressLng: _pin.longitude,
      idType: _idType,
      idNumber: _idNumber.text.trim(),
      idExpiryDate: _idExpiryDate != null ? _idExpiry.text.trim() : null,
      kinName: _kinName.text.trim(),
      kinRelationship: _effectiveKinRelationship,
      kinRelationshipOther: _kinRelationshipOther.text.trim(),
      kinPhone: _kinPhone.text.trim(),
      kinAddress: _kinAddress.text.trim(),
      idFrontPath: _idFront?.path,
      idBackPath: _idBack?.path,
      selfiePath: _selfie?.path,
      updatedAt: DateTime.now(),
    );
    await FormDraftManager.instance
        .saveDriverOnboardingDraft(widget.user.uid, draft);
    await FormDraftManager.instance
        .setPendingRestoreRoute(widget.user.uid, 'driver_onboarding');
  }

  Future<void> _restoreDraftAndRecover() async {
    try {
      await FormDraftManager.instance
          .checkAndRecoverLostData(picker: widget.imagePicker);
    } catch (_) {}

    final draft = await FormDraftManager.instance
        .loadDriverOnboardingDraft(widget.user.uid);
    if (!mounted || draft == null) return;

    setState(() {
      if (draft.firstName.isNotEmpty) _firstName.text = draft.firstName;
      if (draft.lastName.isNotEmpty) _lastName.text = draft.lastName;
      if (draft.phone.isNotEmpty) _phone.text = draft.phone;
      if (draft.dob.isNotEmpty) {
        _dob = DateTime.tryParse(draft.dob);
      }
      if (draft.gender.isNotEmpty) _gender = draft.gender;
      if (draft.country.isNotEmpty) _country = draft.country;
      if (draft.stateOrRegion != null && draft.stateOrRegion!.isNotEmpty) {
        _stateOrRegion = draft.stateOrRegion;
      }
      if (draft.address.isNotEmpty) _address.text = draft.address;
      if (draft.addressLat != null && draft.addressLng != null) {
        _pin = LatLng(draft.addressLat!, draft.addressLng!);
        // Treat a saved draft with coordinates as a confirmed address so the
        // "Pin Home Location" step is not shown as mandatory on resume.
        _suggestionConfirmed = true;
      }
      if (draft.idType.isNotEmpty) _idType = draft.idType;
      if (draft.idNumber.isNotEmpty) _idNumber.text = draft.idNumber;
      if (draft.idExpiryDate != null && draft.idExpiryDate!.isNotEmpty) {
        _idExpiry.text = draft.idExpiryDate!;
        _idExpiryDate = DateTime.tryParse(draft.idExpiryDate!);
      }
      if (draft.kinName.isNotEmpty) _kinName.text = draft.kinName;
      if (draft.kinRelationship.isNotEmpty) {
        if (_kinRelationshipOptions.contains(draft.kinRelationship)) {
          _selectedKinRelationship = draft.kinRelationship;
        } else {
          _selectedKinRelationship = 'Other';
          _kinRelationshipOther.text = draft.kinRelationship;
        }
      }
      if (draft.kinPhone.isNotEmpty) _kinPhone.text = draft.kinPhone;
      if (draft.kinAddress.isNotEmpty) _kinAddress.text = draft.kinAddress;

      if (draft.idFrontPath != null) {
        _idFront = XFile(draft.idFrontPath!);
      }
      if (draft.idBackPath != null) {
        _idBack = XFile(draft.idBackPath!);
      }
      if (draft.selfiePath != null) {
        _selfie = XFile(draft.selfiePath!);
      }
    });

    if (draft.address.isNotEmpty ||
        _idFront != null ||
        _selfie != null ||
        draft.idNumber.isNotEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Restored your saved registration draft.'),
            duration: Duration(seconds: 2),
          ),
        );
      }
    }
  }

  @override
  void dispose() {
    _autoSaveTimer?.cancel();
    _debounce?.cancel();
    _firstName.removeListener(_scheduleAutoSave);
    _lastName.removeListener(_scheduleAutoSave);
    _phone.removeListener(_scheduleAutoSave);
    _address.removeListener(_scheduleAutoSave);
    _idNumber.removeListener(_scheduleAutoSave);
    _kinName.removeListener(_scheduleAutoSave);
    _kinRelationship.removeListener(_scheduleAutoSave);
    _kinRelationshipOther.removeListener(_scheduleAutoSave);
    _kinPhone.removeListener(_scheduleAutoSave);
    _kinAddress.removeListener(_scheduleAutoSave);
    _idExpiry.removeListener(_scheduleAutoSave);

    _firstName.dispose();
    _lastName.dispose();
    _phone.dispose();
    _address.dispose();
    _idNumber.dispose();
    _driversLicenseNumber.dispose();
    _kinName.dispose();
    _kinRelationship.dispose();
    _kinRelationshipOther.dispose();
    _kinPhone.dispose();
    _kinAddress.dispose();
    _idExpiry.dispose();
    super.dispose();
  }

  // ─── Address search (Google Places via proxy) ────────────────────────────

  void _onAddressChanged(String query) {
    _debounce?.cancel();
    // Any manual edit after a confirmed suggestion clears the verified state,
    // making map pinning mandatory again until a new suggestion is selected.
    if (_suggestionConfirmed) {
      setState(() => _suggestionConfirmed = false);
    }
    if (query.trim().length < 3) {
      setState(() {
        _suggestions = [];
        _searching = false;
      });
      return;
    }
    setState(() => _searching = true);
    _debounce = Timer(const Duration(milliseconds: 500), () async {
      try {
        final results =
            await _service.searchPlacePredictions(query.trim());
        if (!mounted) return;
        setState(() {
          _suggestions = results;
          _searching = false;
        });
      } catch (_) {
        if (!mounted) return;
        setState(() {
          _suggestions = [];
          _searching = false;
        });
      }
    });
  }

  /// Resolves one Details call for the tapped prediction, then pins it.
  /// A failed resolve keeps the typed text (never blocks onboarding).
  Future<void> _selectSuggestion(PlacePrediction prediction) async {
    setState(() => _searching = true);
    try {
      final details =
          await _service.resolvePlaceDetails(prediction.placeId);
      if (!mounted) return;
      setState(() {
        _address.text = details.displayAddress.isNotEmpty
            ? details.displayAddress
            : prediction.description;
        _pin = LatLng(details.lat, details.lng);
        _suggestions = [];
        _searching = false;
        _suggestionConfirmed = true; // Coordinates verified — map pin optional.
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        // Keep the typed text; the map pin still refines via GPS/reverse.
        _suggestions = [];
        _searching = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not resolve that address. Try another.'),
        ),
      );
    }
  }

  // ─── Image capture ───────────────────────────────────────────────────────

  Future<void> _pickIdDocument(bool isFront) async {
    final source = await showDialog<ImageSource>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(isFront ? 'ID document — front' : 'ID document — back'),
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
    if (source == null) return;
    // Runtime permission handshake BEFORE the native picker.
    final permission = await MediaPermissionService.ensureFor(source);
    if (!mounted) return;
    if (permission != MediaPermissionOutcome.granted) {
      await MediaPermissionService.promptIfPermanentlyDenied(context);
      return;
    }

    // Save draft before native intent
    await _saveDraftNow();

    final file = await ImageCompressionService.pickAndCompressImage(
      source: source,
      picker: widget.imagePicker,
      maxDimension: 1600,
      quality: 85,
      preferredCameraDevice: CameraDevice.rear,
      targetScreen: 'driver_onboarding',
      targetField: isFront ? 'id_front' : 'id_back',
      userId: widget.user.uid,
    );
    if (file == null || !mounted) return;
    setState(() {
      if (isFront) {
        _idFront = file;
      } else {
        _idBack = file;
      }
    });
    await _saveDraftNow();
  }

  /// Live selfie is camera-only by policy (no gallery upload) so hub
  /// reviewers get a genuine face-verification capture.
  Future<void> _captureSelfie() async {
    // Runtime permission handshake BEFORE the native picker.
    final permission =
        await MediaPermissionService.ensureFor(ImageSource.camera);
    if (!mounted) return;
    if (permission != MediaPermissionOutcome.granted) {
      await MediaPermissionService.promptIfPermanentlyDenied(context);
      return;
    }

    // Save draft before native intent
    await _saveDraftNow();

    final file = await ImageCompressionService.pickAndCompressImage(
      source: ImageSource.camera,
      picker: widget.imagePicker,
      maxDimension: 1600,
      quality: 85,
      preferredCameraDevice: CameraDevice.front,
      targetScreen: 'driver_onboarding',
      targetField: 'live_selfie',
      userId: widget.user.uid,
    );
    if (file == null || !mounted) return;
    setState(() => _selfie = file);
    await _saveDraftNow();
  }

  Future<void> _pickIdExpiry() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: now.add(const Duration(days: 365)),
      firstDate: now,
      lastDate: now.add(const Duration(days: 365 * 10)),
      helpText: 'Select Document Expiry Date',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _idExpiryDate = picked;
      _idExpiry.text =
          '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
    });
    _scheduleAutoSave();
  }

  // ─── Submit ──────────────────────────────────────────────────────────────

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (_dob == null) {
      _snack('Select your date of birth.', isError: true);
      return;
    }
    if (!AgeVerificationRules.isDriverEligible(_dob!)) {
      _snack(AgeVerificationRules.driverUnderageMessage, isError: true);
      return;
    }
    // Require map pin when the address was typed manually without selecting a
    // verified autocomplete suggestion. The default Lagos fallback coordinates
    // are only used when nothing has been pinned or confirmed yet.
    if (!_suggestionConfirmed) {
      _snack(
        'Please tap the map to pin your exact home location.',
        isError: true,
      );
      return;
    }
    if (!_nonExpiringIdTypes.contains(_idType) && _idExpiryDate == null) {
      _snack('Select the expiry date for your $_idType.', isError: true);
      return;
    }
    if (_idFront == null) {
      _snack('Upload the front photo of your $_idType.', isError: true);
      return;
    }
    if (_selfie == null) {
      _snack('Capture a live selfie for face verification.',
          isError: true);
      return;
    }
    setState(() => _submitting = true);
    try {
      final dial = SesePhoneSanitizer.getDialCode(_country == 'Nigeria' ? 'NG' : 'US');
      final cleanDigits = SesePhoneSanitizer.cleanPhoneNumber(_phone.text.trim(), dial);
      final normalizedPhone = _phoneNumberE164.isNotEmpty
          ? _phoneNumberE164
          : SesePhoneSanitizer.normalize(cleanDigits, defaultIsoCode: _country == 'Nigeria' ? 'NG' : 'US');

      await _service.submitOnboarding(
        driverId: widget.user.uid,
        firstName: _firstName.text.trim(),
        lastName: _lastName.text.trim(),
        phone: normalizedPhone,
        dateOfBirth: _dob!,
        gender: _gender,
        country: _country,
        stateOrRegion: _stateOrRegion,
        homeAddress: _address.text.trim(),
        latitude: _pin.latitude,
        longitude: _pin.longitude,
        idType: _idType,
        idNumber: _idNumber.text.trim(),
        driversLicenseNumber: _driversLicenseNumber.text.trim().toUpperCase(),
        vehicleType: _vehicleType,
        idExpiryDate: _nonExpiringIdTypes.contains(_idType) ? null : _idExpiryDate,
        idFront: _idFront,
        idBack: _idBack,
        selfie: _selfie,
        kinName: _kinName.text.trim(),
        kinRelationship: _effectiveKinRelationship,
        kinPhone: SesePhoneSanitizer.normalize(_kinPhone.text.trim()),
        kinAddress: _kinAddress.text.trim(),
      );

      // Clean up local draft on successful submission
      await FormDraftManager.instance
          .clearDriverOnboardingDraft(widget.user.uid);
      await FormDraftManager.instance
          .clearPendingRestoreRoute(widget.user.uid);

      if (!mounted) return;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.green, size: 28),
              SizedBox(width: 10),
              Expanded(child: Text('Submission Successful')),
            ],
          ),
          content: const Text(
            'Your driver profile details and verification documents have been submitted.\n\n'
            'Our team will review your submission. You will be notified once your profile is verified.',
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Continue to Home'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      unawaited(RoleController.instance.activateMode(widget.user.uid, UserRole.driver));
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => PermissionOnboardingGate.wrap(
            user: widget.user,
            role: UserRole.driver,
            auth: widget.auth,
            child: DriverHomeShell(
              user: widget.user,
              auth: widget.auth,
            ),
          ),
        ),
      );
    } on DriverOnboardingException catch (e) {
      _snack(e.userMessage, isError: true);
    } on FirebaseException catch (e) {
      final message = e.code == 'permission-denied'
          ? 'Unable to save profile details. Please try again or contact support.'
          : 'Submission failed. Please check your network connection.';
      _snack(message, isError: true);
    } catch (e) {
      _snack('Submission failed. Please check your network connection.', isError: true);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _snack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.red.shade700 : null,
      ),
    );
  }

  Future<void> _pickDob() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime(now.year - 20, now.month, now.day),
      firstDate: DateTime(now.year - 100),
      lastDate: now,
    );
    if (picked != null && mounted) {
      setState(() => _dob = picked);
      _scheduleAutoSave();
    }
  }

  Future<void> _handleBackToAuth([BuildContext? ctx]) async {
    final choice = await showDialog<String>(
      context: ctx ?? context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Exit Registration?'),
        content: const Text(
          'Your entered details will remain saved. What would you like to do?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('cancel'),
            child: const Text('Continue Registration'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop('customer'),
            child: const Text('Switch to Customer Mode'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop('sign_out'),
            style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
            child: const Text('Sign Out'),
          ),
        ],
      ),
    );

    if (!mounted || choice == null || choice == 'cancel') return;
    await _saveDraftNow();
    if (!mounted) return;

    if (choice == 'customer') {
      // Module 2: double-confirmation before switching modes (second
      // confirm — the exit dialog above was only the first step).
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (confirmCtx) => AlertDialog(
          title: const Text('Confirm Switch'),
          content: const Text(
            'Are you sure you want to switch to Customer Mode?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(confirmCtx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(confirmCtx).pop(true),
              child: const Text('Confirm'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
      await RoleController.instance.activateMode(
        widget.user.uid,
        UserRole.customer,
      );
      if (!mounted) return;
      final customerUser = widget.user.copyWith(role: UserRole.customer);
      final nav = Navigator.of(context);
      if (nav.canPop()) {
        nav.pop();
      } else {
        nav.pushAndRemoveUntil(
          MaterialPageRoute(
            builder: (_) => PermissionOnboardingGate.wrap(
              user: customerUser,
              role: UserRole.customer,
              auth: widget.auth,
              child: CustomerHomeShell(user: customerUser, auth: widget.auth),
            ),
          ),
          (route) => false,
        );
      }
    } else if (choice == 'sign_out') {
      await UserSessionStateService.instance.performInteractiveSignOut(
        userId: widget.user.uid,
        unmountAuthenticatedUi: () {
          PushNotificationService.cancelOnlineAlert();
          if (!mounted) return;
          final rootNav = Navigator.of(context, rootNavigator: true);
          if (rootNav.canPop()) {
            rootNav.popUntil((route) => route.isFirst);
          } else {
            rootNav.pushAndRemoveUntil(
              MaterialPageRoute(
                builder: (_) => LoginPage(auth: widget.auth),
              ),
              (route) => false,
            );
          }
        },
        authSignOut: () async {
          try {
            await widget.auth.signOut().timeout(const Duration(seconds: 10));
          } catch (e) {
            debugPrint('DriverOnboardingScreen signOut error: $e');
          }
        },
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          _handleBackToAuth(context);
        }
      },
      child: Scaffold(
        appBar: SeseAppBar(
          title: 'Step 2: Personal Information',
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => _handleBackToAuth(context),
          ),
          actions: [
            TextButton(
              onPressed: () => _handleBackToAuth(context),
              child: const Text('Cancel'),
            ),
          ],
        ),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              _sectionHeader('1 · Personal information', Icons.person_outline),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _firstName,
                      decoration: const InputDecoration(
                        labelText: 'First Name',
                      ),
                      validator: (v) =>
                          (v == null || v.trim().isEmpty) ? 'Required' : null,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextFormField(
                      controller: _lastName,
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
              SesePhoneInputField(
                controller: _phone,
                labelText: 'Phone Number',
                initialValue: _phone.text,
                onChanged: (e164) {
                  _phoneNumberE164 = e164;
                },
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
                      onPressed: _submitting ? null : _pickDob,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      initialValue: _gender,
                      decoration: const InputDecoration(
                        labelText: 'Gender',
                      ),
                      items: const ['Male', 'Female', 'Other']
                          .map((g) => DropdownMenuItem(
                                value: g,
                                child: Text(g),
                              ))
                          .toList(),
                      onChanged: (v) {
                        setState(() => _gender = v ?? _gender);
                        _scheduleAutoSave();
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              _sectionHeader(
                  '2 · Home address (search or tap map)', Icons.map_outlined),
              TextFormField(
                controller: _address,
                decoration: InputDecoration(
                  labelText: 'Address',
                  hintText: 'Search street, area, city…',
                  suffixIcon: _searching
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox(
                            width: 16,
                            height: 16,
                            child:
                                CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : const Icon(Icons.search),
                ),
                onChanged: _onAddressChanged,
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Required' : null,
              ),
              if (_suggestions.isNotEmpty)
                Card(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final s in _suggestions)
                        ListTile(
                          dense: true,
                          leading: const Icon(Icons.place_outlined),
                          title: Text(
                            s.mainText.isNotEmpty
                                ? s.mainText
                                : s.description,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                          subtitle: s.secondaryText.isNotEmpty
                              ? Text(
                                  s.secondaryText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11),
                                )
                              : null,
                          onTap: () => _selectSuggestion(s),
                        ),
                    ],
                  ),
                ),
              const SizedBox(height: 8),
              GestureDetector(
                onTap: () async {
                  final result = await Navigator.push<LocationResult>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => FullScreenLocationPickerScreen(
                        initialCenter: _pin,
                        initialAddress: _address.text,
                        user: widget.user,
                        role: UserRole.driver,
                      ),
                    ),
                  );
                  if (result != null) {
                    setState(() {
                      _address.text = result.address;
                      _pin = result.latLng;
                      _suggestionConfirmed = true; // Explicit pin = confirmed.
                    });
                  }
                },
                child: AbsorbPointer(
                  child: Stack(
                    children: [
                      SizedBox(
                        height: 180,
                        child: LocationPickerMap(
                          initialCenter: _pin,
                          initialZoom: 13,
                          initialAddress:
                              _address.text.isNotEmpty ? _address.text : null,
                          user: widget.user,
                          role: UserRole.driver,
                        ),
                      ),
                      Positioned.fill(
                        child: Container(
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.05),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          alignment: Alignment.center,
                          child: _suggestionConfirmed
                              ? Chip(
                                  avatar: const Icon(
                                    Icons.check_circle_outline,
                                    size: 18,
                                    color: Colors.green,
                                  ),
                                  label: const Text('Location confirmed — tap to adjust'),
                                  backgroundColor: Theme.of(context)
                                      .colorScheme
                                      .surface
                                      .withValues(alpha: 0.92),
                                )
                              : Chip(
                                  avatar: Icon(
                                    Icons.touch_app,
                                    size: 18,
                                    color: Colors.orange.shade800,
                                  ),
                                  label: Text(
                                    'Required — tap to pin exact location',
                                    style: TextStyle(
                                      color: Colors.orange.shade900,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  backgroundColor: Colors.orange.withValues(alpha: 0.15),
                                  side: BorderSide(
                                    color: Colors.orange.withValues(alpha: 0.5),
                                  ),
                                ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              _sectionHeader(
                  '3 · Government ID & photo verification',
                  Icons.badge_outlined),
              Row(
                children: [
                  Expanded(
                    child: SeseCountryDropdownFormField(
                      initialValue: _country,
                      labelText: 'Country',
                      decoration: const InputDecoration(
                        labelText: 'Country',
                        contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                      ),
                      onChanged: (info) {
                        final v = info?.countryName;
                        if (v == null) return;
                        setState(() {
                          _country = v;
                          _stateOrRegion = null; // reset when country changes
                          _idType =
                              v == 'Nigeria' ? 'NIN' : 'Government Issued ID';
                        });
                        _scheduleAutoSave();
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButtonFormField<String>(
                      initialValue: _idType,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: 'ID Document',
                        contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 12),
                      ),
                      items: _idOptions
                          .map((t) => DropdownMenuItem(
                                value: t,
                                child: Text(
                                  t,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12.5),
                                ),
                              ))
                          .toList(),
                      onChanged: (v) {
                        setState(() => _idType = v ?? _idType);
                        _scheduleAutoSave();
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // State / Region — dynamically populated from selected country.
              Builder(builder: (context) {
                final iso = SeseCountryCatalog.allCountries
                    .firstWhere(
                      (c) => c.countryName == _country,
                      orElse: () => SeseCountryCatalog.allCountries.first,
                    )
                    .countryCode;
                return SeseStateDropdownFormField(
                  countryCode: iso,
                  value: _stateOrRegion,
                  labelText: 'State / Region',
                  onChanged: (v) {
                    setState(() => _stateOrRegion = v);
                    _scheduleAutoSave();
                  },
                );
              }),
              const SizedBox(height: 12),
              TextFormField(
                controller: _idNumber,
                decoration: InputDecoration(
                  labelText: '$_idType Number',
                ),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Required' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const Key('onboarding_drivers_license_number'),
                controller: _driversLicenseNumber,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(
                  labelText: "Driver's License No *",
                  hintText: 'e.g. ABC12345AA01',
                  prefixIcon: Icon(Icons.badge_outlined),
                ),
                onChanged: (v) {
                  final upper = v.toUpperCase();
                  if (upper != v) {
                    _driversLicenseNumber.value = _driversLicenseNumber.value
                        .copyWith(
                      text: upper,
                      selection: TextSelection.collapsed(offset: upper.length),
                    );
                  }
                },
                validator: (v) => (v == null || v.trim().isEmpty)
                    ? "Driver's License Number is required"
                    : null,
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                key: const Key('onboarding_vehicle_type'),
                initialValue: _vehicleType,
                decoration: const InputDecoration(
                  labelText: 'Registered Vehicle Type *',
                  prefixIcon: Icon(Icons.directions_car_outlined),
                ),
                items: _vehicleTypeOptions
                    .map(
                      (t) => DropdownMenuItem<String>(
                        value: t,
                        child: Text(t),
                      ),
                    )
                    .toList(),
                onChanged: _submitting
                    ? null
                    : (v) {
                        if (v != null) setState(() => _vehicleType = v);
                      },
                validator: (v) => (v == null || v.trim().isEmpty)
                    ? 'Select your registered vehicle type'
                    : null,
              ),
              if (!_nonExpiringIdTypes.contains(_idType)) ...[
                const SizedBox(height: 12),
                TextFormField(
                  controller: _idExpiry,
                  readOnly: true,
                  onTap: _pickIdExpiry,
                  decoration: InputDecoration(
                    labelText: '$_idType Expiry Date *',
                    suffixIcon: const Icon(Icons.calendar_today_outlined),
                  ),
                  validator: (v) {
                    if (_nonExpiringIdTypes.contains(_idType)) return null;
                    if (v == null || v.trim().isEmpty || _idExpiryDate == null) {
                      return 'Select your $_idType expiry date';
                    }
                    return null;
                  },
                ),
              ],
              const SizedBox(height: 12),
              Column(
                children: [
                  DocumentUploadCard(
                    label: 'ID Front',
                    file: _idFront,
                    placeholderIcon: Icons.badge_outlined,
                    disabled: _submitting,
                    onPick: () => _pickIdDocument(true),
                    onRetake: () => _pickIdDocument(true),
                  ),
                  const SizedBox(height: 12),
                  DocumentUploadCard(
                    label: 'ID Back',
                    file: _idBack,
                    placeholderIcon: Icons.badge_outlined,
                    disabled: _submitting,
                    onPick: () => _pickIdDocument(false),
                    onRetake: () => _pickIdDocument(false),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              DocumentUploadCard(
                label: 'Live Selfie',
                file: _selfie,
                placeholderIcon: Icons.camera_alt_outlined,
                isCameraOnly: true,
                disabled: _submitting,
                onPick: _captureSelfie,
                onRetake: _captureSelfie,
              ),
              const SizedBox(height: 4),
              Text(
                'Selfie must be taken with the camera now — gallery uploads are not accepted.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 20),
              _sectionHeader(
                  '4 · Emergency contact (next of kin)',
                  Icons.contact_phone_outlined),
              TextFormField(
                controller: _kinName,
                decoration: const InputDecoration(
                  labelText: 'Next of Kin Name',
                ),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Required' : null,
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: _selectedKinRelationship,
                decoration: const InputDecoration(
                  labelText: 'Relationship',
                ),
                items: _kinRelationshipOptions
                    .map((r) => DropdownMenuItem(
                          value: r,
                          child: Text(r, overflow: TextOverflow.ellipsis),
                        ))
                    .toList(),
                onChanged: (v) {
                  setState(() {
                    _selectedKinRelationship = v;
                    _kinRelationship.text = v ?? '';
                  });
                  _scheduleAutoSave();
                },
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Please select a relationship' : null,
              ),
              if (_selectedKinRelationship == 'Other') ...[
                const SizedBox(height: 12),
                TextFormField(
                  controller: _kinRelationshipOther,
                  decoration: const InputDecoration(
                    labelText: 'Specify Relationship',
                  ),
                  validator: (v) =>
                      (_selectedKinRelationship == 'Other' && (v == null || v.trim().isEmpty))
                          ? 'Please specify relationship'
                          : null,
                ),
              ],
              const SizedBox(height: 12),
              TextFormField(
                controller: _kinPhone,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(
                  labelText: 'Phone Number',
                ),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Required' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _kinAddress,
                decoration: const InputDecoration(
                  labelText: 'Residential Address',
                ),
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? 'Required' : null,
              ),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: _submitting ? null : _submit,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(56),
                ),
                child: _submitting
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text(
                        'Submit for Verification',
                        style: TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 16),
                      ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    ),
  );
}

  Widget _sectionHeader(String title, IconData icon) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          Icon(icon, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                  fontWeight: FontWeight.bold, fontSize: 15),
            ),
          ),
        ],
      ),
    );
  }
}

class DriverOnboardingException implements Exception {
  final String code;
  final String userMessage;

  const DriverOnboardingException(this.code, this.userMessage);

  @override
  String toString() => 'DriverOnboardingException($code): $userMessage';
}

/// Writes the Step 2 onboarding payload to `drivers/{driverId}`.
class DriverOnboardingService {
  final FirebaseFirestore? _firestore;
  final FirebaseStorage? _storage;
  final GoogleMapsService _maps;

  /// Test seam: replaces the storage upload (returns a download URL).
  final Future<String> Function(XFile file, String path)? uploadOverride;

  /// Test seam: when set, skips the [MapConfigController] provider check
  /// in [searchPlacePredictions] and [resolvePlaceDetails], routing directly
  /// through the Google Maps service. Set to [MapProviderType.google] in
  /// tests that exercise autocomplete/details parsing without a live Hub config.
  @visibleForTesting
  static MapProviderType? debugGeocodingProviderOverride;

  DriverOnboardingService(
      {this._firestore,
      this._storage,
      GoogleMapsService? mapsService,
      this.uploadOverride})
      : _maps = mapsService ?? GoogleMapsService();

  FirebaseFirestore? get _db {
    try {
      return _firestore ?? FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  /// Minimum-age rule: drivers must be at least 18 years old.
  static bool isAdult(DateTime dob, {DateTime? now}) {
    final today = now ?? DateTime.now();
    var age = today.year - dob.year;
    if (today.month < dob.month ||
        (today.month == dob.month && today.day < dob.day)) {
      age--;
    }
    return age >= 18;
  }

  /// Address autocomplete via the active Hub geocoding provider
  /// (Google Places or Mapbox). Returns empty on unconfigured/miss/offline.
  ///
  /// When [debugGeocodingProviderOverride] is set (test environment),
  /// the [MapConfigController] provider check is bypassed so unit tests can
  /// exercise the prediction parsing logic without a live Hub config.
  Future<List<PlacePrediction>> searchPlacePredictions(String query) async {
    final provider = debugGeocodingProviderOverride ??
        MapConfigController.instance
            .providerTypeForFeatureOrNull(MapFeature.geocoding);
    if (provider == null) return [];
    try {
      if (provider == MapProviderType.mapbox) {
        return await const MapboxService().autocomplete(query);
      }
      return await _maps.autocomplete(query);
    } catch (_) {
      return [];
    }
  }

  /// Resolves a prediction to coordinates + formatted address via the active
  /// Hub geocoding provider.
  ///
  /// When [debugGeocodingProviderOverride] is set (test environment),
  /// the [MapConfigController] provider check is bypassed so unit tests can
  /// exercise the details resolution logic without a live Hub config.
  Future<PlaceDetails> resolvePlaceDetails(String placeId) async {
    final provider = debugGeocodingProviderOverride ??
        MapConfigController.instance
            .providerTypeForFeatureOrNull(MapFeature.geocoding);
    if (provider == null) {
      throw const GoogleMapsException(
        'unconfigured',
        'Address search is temporarily unavailable. Please check your connection.',
      );
    }
    if (provider == MapProviderType.mapbox) {
      final mb = await const MapboxService().geocode(placeId);
      if (mb != null) return mb;
      throw const GoogleMapsException('not-found', 'Address not found.');
    }
    return _maps.details(placeId);
  }

  Future<String> _upload(XFile file, String path) async {
    if (uploadOverride != null) return uploadOverride!(file, path);
    try {
      final storage = _storage ?? FirebaseStorage.instance;
      final rawData = await file.readAsBytes();
      final data = await ImageCompressionService.compressBytes(rawData);
      final ref = storage.ref().child(path);
      await ref.putData(data, SettableMetadata(contentType: 'image/jpeg'));
      return await ref.getDownloadURL();
    } catch (_) {
      throw const DriverOnboardingException(
        'upload-failed',
        'Unable to upload document. Please check your network connection and try again.',
      );
    }
  }

  /// Submits Step 2: uploads ID/selfie captures (when provided) and merges
  /// the personal-info payload into `drivers/{driverId}` with
  /// `verificationStatus: 'pending'`, `isProfileVerified: false`,
  /// `isVehicleVerified: false`, `canGoOnline: false`.
  Future<void> submitOnboarding({
    required String driverId,
    required String firstName,
    required String lastName,
    required String phone,
    required DateTime dateOfBirth,
    required String gender,
    required String country,
    String? stateOrRegion,
    required String homeAddress,
    required double latitude,
    required double longitude,
    required String idType,
    required String idNumber,
    String driversLicenseNumber = '',
    String vehicleType = '',
    DateTime? idExpiryDate,
    XFile? idFront,
    XFile? idBack,
    XFile? selfie,
    required String kinName,
    required String kinRelationship,
    required String kinPhone,
    String kinAddress = '',
  }) async {
    if (driverId.isEmpty) {
      throw const DriverOnboardingException(
          'invalid-driver', 'Missing driver account reference.');
    }
    if (!AgeVerificationRules.isDriverEligible(dateOfBirth)) {
      throw const DriverOnboardingException(
          'underage', AgeVerificationRules.driverUnderageMessage);
    }
    if (selfie == null) {
      throw const DriverOnboardingException(
          'selfie-required', 'A live camera selfie is required.');
    }

    final stamp = DateTime.now().millisecondsSinceEpoch;
    String idFrontUrl = '';
    String idBackUrl = '';
    String selfieUrl = '';
    try {
      if (idFront != null) {
        idFrontUrl = await _upload(
            idFront, 'driver_onboarding/$driverId/id_front_$stamp.jpg');
      }
      if (idBack != null) {
        idBackUrl = await _upload(
            idBack, 'driver_onboarding/$driverId/id_back_$stamp.jpg');
      }
      selfieUrl = await _upload(
          selfie, 'driver_onboarding/$driverId/selfie_$stamp.jpg');
    } on DriverOnboardingException {
      rethrow;
    }

    final db = _db;
    if (db == null) {
      throw const DriverOnboardingException(
          'firestore-unavailable', 'Could not reach the database.');
    }
    final fullName = '$firstName $lastName'.trim();
    final payload = <String, dynamic>{
      'fullName': fullName,
      'firstName': firstName,
      'lastName': lastName,
      'phoneNumber': phone,
      'phoneNumberE164': phone,
      'dateOfBirth': dateOfBirth.toIso8601String(),
      'gender': gender,
      'country': country,
      'stateOrRegion': stateOrRegion,
      'homeAddress': homeAddress,
      'address': homeAddress,
      'latitude': latitude,
      'longitude': longitude,
      'idType': idType,
      'idNumber': idNumber,
      if (driversLicenseNumber.trim().isNotEmpty) ...{
        'driversLicenseNumber': driversLicenseNumber.trim().toUpperCase(),
        'licenseNo': driversLicenseNumber.trim().toUpperCase(),
      },
      if (vehicleType.trim().isNotEmpty) ...{
        'vehicleType': vehicleType.trim(),
        'initialVehicleType': vehicleType.trim(),
      },
      if (idExpiryDate != null)
        'idExpiryDate': idExpiryDate.toIso8601String(),
      if (idExpiryDate != null &&
          idType.toLowerCase().contains('license'))
        'licenseExpiry': idExpiryDate.toIso8601String(),
      'idFrontUrl': idFrontUrl,
      'idBackUrl': idBackUrl,
      'selfieUrl': selfieUrl,
      if (selfieUrl.isNotEmpty) 'photoUrl': selfieUrl,
      'emergencyContact': {
        'name': kinName,
        'relationship': kinRelationship,
        'phone': kinPhone,
        'address': kinAddress,
      },
      'profileStatus': 'pending_verification',
      'verificationStatus': DriverVerification.pending,
      'isPendingReview': true,
      DriverVerification.fieldProfileVerified: false,
      DriverVerification.fieldVehicleVerified: false,
      DriverVerification.fieldCanGoOnline: false,
      'isActive': false,
      'onboardingStep2CompletedAt': DateTime.now().toIso8601String(),
      'updatedAt': DateTime.now().toIso8601String(),
    };

    final inTest = _firestore != null ||
        uploadOverride != null ||
        DriverOnboardingService.debugGeocodingProviderOverride != null;

    if (!inTest) {
      try {
        await FirebaseFunctions.instance
            .httpsCallable(
              'submitDriverOnboarding',
              options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
            )
            .call<Map<String, dynamic>>({
          'driverId': driverId,
          'firstName': firstName,
          'lastName': lastName,
          'phone': phone,
          'dateOfBirth': dateOfBirth.toIso8601String(),
          'gender': gender,
          'country': country,
          'stateOrRegion': stateOrRegion,
          'homeAddress': homeAddress,
          'latitude': latitude,
          'longitude': longitude,
          'idType': idType,
          'idNumber': idNumber,
          if (driversLicenseNumber.trim().isNotEmpty)
            'driversLicenseNumber': driversLicenseNumber.trim().toUpperCase(),
          if (vehicleType.trim().isNotEmpty) 'vehicleType': vehicleType.trim(),
          if (idExpiryDate != null)
            'idExpiryDate': idExpiryDate.toIso8601String(),
          'idFrontUrl': idFrontUrl,
          'idBackUrl': idBackUrl,
          'selfieUrl': selfieUrl,
          'kinName': kinName,
          'kinRelationship': kinRelationship,
          'kinPhone': kinPhone,
          'kinAddress': kinAddress,
        });
        await _syncSelfiePhoto(driverId, selfieUrl);
        return;
      } on FirebaseFunctionsException catch (e) {
        if (e.code == 'already-exists') {
          throw const DriverOnboardingException(
            'already-exists',
            'Check your documents and try again',
          );
        }
        throw DriverOnboardingException(
          e.code,
          e.message?.isNotEmpty == true
              ? e.message!
              : 'Could not submit onboarding details. Please try again.',
        );
      } on DriverOnboardingException {
        rethrow;
      } catch (_) {
        throw const DriverOnboardingException(
          'submit-failed',
          'Could not reach the verification server. Please check your connection and try again.',
        );
      }
    }

    await db.collection('drivers').doc(driverId).set(
      payload,
      SetOptions(merge: true),
    );

    try {
      await db.collection('users').doc(driverId).set(
        payload,
        SetOptions(merge: true),
      );
    } catch (_) {
      // Fallback if users collection is inaccessible or unused
    }
    await _syncSelfiePhoto(driverId, selfieUrl);
  }

  Future<void> _syncSelfiePhoto(String uid, String selfieUrl) async {
    if (selfieUrl.trim().isEmpty) return;
    try {
      await fb.FirebaseAuth.instance.currentUser?.updatePhotoURL(selfieUrl);
    } catch (_) {}
    try {
      await PublicProfileAvatarService.instance.syncOwnPublicProfile(
        uid: uid,
        photoUrl: selfieUrl,
      );
    } catch (_) {}
  }
}

/// Result returned from [FullScreenLocationPickerScreen].
class LocationResult {
  final LatLng latLng;
  final String address;

  const LocationResult(this.latLng, this.address);
}

/// Fullscreen interactive location picker screen.
class FullScreenLocationPickerScreen extends StatefulWidget {
  final LatLng initialCenter;
  final String initialAddress;
  final AppUser? user;
  final UserRole? role;

  const FullScreenLocationPickerScreen({
    super.key,
    required this.initialCenter,
    required this.initialAddress,
    this.user,
    this.role,
  });

  @override
  State<FullScreenLocationPickerScreen> createState() =>
      _FullScreenLocationPickerScreenState();
}

class _FullScreenLocationPickerScreenState
    extends State<FullScreenLocationPickerScreen> {
  late LatLng _selectedCenter;
  late String _selectedAddress;

  @override
  void initState() {
    super.initState();
    _selectedCenter = widget.initialCenter;
    _selectedAddress = widget.initialAddress;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Pin Home Location'),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(
                context,
                LocationResult(_selectedCenter, _selectedAddress),
              );
            },
            child: const Text(
              'Done',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
      body: Stack(
        children: [
          LocationPickerMap(
            initialCenter: _selectedCenter,
            initialZoom: 15,
            initialAddress: _selectedAddress,
            user: widget.user,
            role: widget.role,
            onLocationChanged: (pos, addr) {
              setState(() {
                _selectedCenter = pos;
                if (addr.isNotEmpty) _selectedAddress = addr;
              });
            },
          ),
          Positioned(
            left: 16,
            right: 16,
            bottom: 24,
            child: FilledButton.icon(
              icon: const Icon(Icons.check_circle_outline),
              label: const Text(
                'Confirm Selected Location',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(52),
              ),
              onPressed: () {
                Navigator.pop(
                  context,
                  LocationResult(_selectedCenter, _selectedAddress),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
