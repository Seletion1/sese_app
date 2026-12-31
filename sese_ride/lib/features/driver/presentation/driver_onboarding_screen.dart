import 'dart:async';
import 'dart:typed_data';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sese_core/sese_core.dart';

import '../../../core/services/user_session_state_service.dart';
import '../../auth/login_page.dart';
import '../../home/customer_home_shell.dart';
import '../../home/driver_home_shell.dart';
import '../../permissions/permission_onboarding_gate.dart';
import '../../settings/role_controller.dart';
import 'driver_profile_screen.dart';
import 'widgets/roadside_grace_helpers.dart';

/// Fast Roadside Driver Sign-Up Flow (< 2 minutes).
///
/// Collects only the minimal required fields after Google Sign-In:
/// 1. First Name & Last Name
/// 2. Date of Birth (18+ server-validated)
/// 3. Live Selfie (camera capture)
/// 4. Vehicle Type + Manual Plate Number + Front & Back Vehicle/Plate Photos
///
/// Sends the device's IANA timezone to `completeRoadsideDriverSignup` so the
/// server can compute `00:00` local midnight accurately on the driver's first
/// accepted order. Lands directly on [DriverHomeShell] in `unverified_grace`
/// state, with an optional link to complete the full document checklist anytime.
/// Backward-compatible seam for existing onboarding widget tests.
class DriverOnboardingService {
  const DriverOnboardingService();
}

class DriverOnboardingScreen extends StatefulWidget {
  final AppUser user;
  final AuthRepository auth;

  /// Injectable seams kept for backward compatibility with existing tests.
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

  late final TextEditingController _firstNameCtrl;
  late final TextEditingController _lastNameCtrl;
  late final TextEditingController _plateCtrl;
  late final ImagePicker _picker;

  DateTime? _dob;
  String _vehicleType = 'motorcycle';
  String? _selfieUrl;
  String? _frontPhotoUrl;
  String? _backPhotoUrl;

  bool _uploading = false;
  bool _submitting = false;
  String? _error;

  DriverOnboardingConfig _onboardingConfig =
      DriverOnboardingConfigService.instance.currentConfig;
  StreamSubscription<DriverOnboardingConfig>? _onboardingSub;

  static const List<({String value, String label, IconData icon})> _vehicleTypes = [
    (value: 'motorcycle', label: 'Motorcycle', icon: Icons.two_wheeler),
    (value: 'tricycle', label: 'Tricycle (Keke)', icon: Icons.electric_rickshaw),
    (value: 'car', label: 'Car / Sedan', icon: Icons.directions_car),
    (value: 'van', label: 'Mini Van', icon: Icons.airport_shuttle),
    (value: 'truck', label: 'Cargo Van / Truck', icon: Icons.local_shipping),
    (value: 'bicycle', label: 'Bicycle', icon: Icons.pedal_bike),
  ];

  @override
  void initState() {
    super.initState();
    _picker = widget.imagePicker ?? ImagePicker();
    final parts = widget.user.fullName.trim().split(RegExp(r'\s+'));
    _firstNameCtrl = TextEditingController(text: parts.isEmpty ? '' : parts.first);
    _lastNameCtrl = TextEditingController(
      text: parts.length < 2 ? '' : parts.sublist(1).join(' '),
    );
    _plateCtrl = TextEditingController();
    _onboardingSub =
        DriverOnboardingConfigService.instance.streamConfig().listen((cfg) {
      if (mounted && cfg != _onboardingConfig) {
        setState(() => _onboardingConfig = cfg);
      }
    });
  }

  @override
  void dispose() {
    _onboardingSub?.cancel();
    _firstNameCtrl.dispose();
    _lastNameCtrl.dispose();
    _plateCtrl.dispose();
    super.dispose();
  }

  bool get _isMotorized => _vehicleType != 'bicycle';

  bool get _isTwoOrThreeWheeler =>
      _vehicleType == 'motorcycle' || _vehicleType == 'tricycle';

  /// When `requireFullInspectionPhotos` is OFF, Motorcycles/Tricycles need
  /// Back Photo only; Cars/Vans/Trucks need Front + Back Photos.
  bool get _needsFrontPhoto =>
      _isMotorized &&
      (!_isTwoOrThreeWheeler || _onboardingConfig.requireFullInspectionPhotos);

  Future<void> _pickDob() async {
    final now = DateTime.now();
    final maxDate = DateTime(now.year - 18, now.month, now.day);
    final initial = _dob ?? DateTime(now.year - 25, now.month, now.day);
    final picked = await showDatePicker(
      context: context,
      initialDate: initial.isAfter(maxDate) ? maxDate : initial,
      firstDate: DateTime(1930),
      lastDate: maxDate,
      helpText: 'Select Date of Birth (18+ required)',
    );
    if (picked != null && mounted) {
      setState(() {
        _dob = picked;
        _error = null;
      });
    }
  }

  Future<void> _captureAndUpload({
    required String slot,
    required ValueChanged<String> onUploaded,
    bool cameraOnly = false,
  }) async {
    if (_uploading || _submitting) return;
    try {
      final picked = await _picker.pickImage(
        source: ImageSource.camera,
        preferredCameraDevice:
            slot == 'selfie' ? CameraDevice.front : CameraDevice.rear,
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
        'driver_documents/${widget.user.uid}/roadside_${slot}_$ts.jpg',
      );
      await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
      final url = await ref.getDownloadURL();
      if (!mounted) return;
      setState(() => onUploaded(url));
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Could not capture/upload photo. Please try again.');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _submitRoadsideSignup({bool openFullDocsAfter = false}) async {
    if (_submitting || _uploading) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;

    if (_dob == null) {
      setState(() => _error = 'Please select your date of birth (18+ required).');
      return;
    }
    if (_selfieUrl == null || _selfieUrl!.isEmpty) {
      setState(() => _error = 'Please take a live selfie with your camera.');
      return;
    }
    if (_isMotorized && _plateCtrl.text.trim().isEmpty) {
      setState(() => _error = 'Please enter your vehicle plate number.');
      return;
    }
    if (_needsFrontPhoto && (_frontPhotoUrl == null || _backPhotoUrl == null)) {
      setState(
        () => _error = 'Please capture both Front and Back vehicle/plate photos.',
      );
      return;
    }
    if (!_needsFrontPhoto && _backPhotoUrl == null) {
      setState(
        () => _error = 'Please capture a clear Back vehicle/plate photo.',
      );
      return;
    }

    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final dobIso =
          '${_dob!.year}-${_dob!.month.toString().padLeft(2, '0')}-${_dob!.day.toString().padLeft(2, '0')}';
      final timezone = resolveDeviceIanaTimezone();

      final callable = FirebaseFunctions.instance
          .httpsCallable('completeRoadsideDriverSignup', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
      await callable.call<Map<String, dynamic>>({
        'driverId': widget.user.uid,
        'firstName': _firstNameCtrl.text.trim(),
        'lastName': _lastNameCtrl.text.trim(),
        'dateOfBirth': dobIso,
        'selfieUrl': _selfieUrl,
        'vehicleType': _vehicleType,
        'plateNumber': _plateCtrl.text.trim().toUpperCase(),
        'vehicleFrontPhotoUrl': _frontPhotoUrl ?? '',
        'vehicleBackPhotoUrl': _backPhotoUrl ?? '',
        'timezone': timezone,
        if (widget.user.phoneNumber.trim().isNotEmpty)
          'phoneNumber': widget.user.phoneNumber.trim(),
      });

      if (!mounted) return;

      final updatedUser = widget.user.copyWith(
        fullName: '${_firstNameCtrl.text.trim()} ${_lastNameCtrl.text.trim()}'.trim(),
        role: UserRole.driver,
        photoUrl: _selfieUrl,
      );

      final homeRoute = MaterialPageRoute<void>(
        builder: (_) => PermissionOnboardingGate.wrap(
          user: updatedUser,
          role: UserRole.driver,
          auth: widget.auth,
          child: DriverHomeShell(user: updatedUser, auth: widget.auth),
        ),
      );

      Navigator.of(context).pushAndRemoveUntil(homeRoute, (route) => false);

      if (openFullDocsAfter && mounted) {
        unawaited(
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => DriverProfileScreen(
                user: updatedUser,
                openDocumentsSection: true,
              ),
            ),
          ),
        );
      }
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = FriendlyErrorMapper.format(
          e,
          fallback: 'Could not complete sign-up. Please try again.',
        );
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Network error completing sign-up. Please try again.';
      });
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _handleBackToAuth() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 12),
            ListTile(
              leading: const Icon(Icons.person_outline),
              title: const Text('Switch to Customer Mode'),
              onTap: () => Navigator.of(ctx).pop('customer'),
            ),
            ListTile(
              leading: const Icon(Icons.logout, color: Colors.red),
              title: const Text('Sign Out', style: TextStyle(color: Colors.red)),
              onTap: () => Navigator.of(ctx).pop('sign_out'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'customer') {
      await RoleController.instance.activateMode(
        widget.user.uid,
        UserRole.customer,
      );
      if (!mounted) return;
      final customerUser = widget.user.copyWith(role: UserRole.customer);
      Navigator.of(context).pushAndRemoveUntil(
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
    } else if (choice == 'sign_out') {
      await UserSessionStateService.instance.performInteractiveSignOut(
        userId: widget.user.uid,
        unmountAuthenticatedUi: () {
          PushNotificationService.cancelOnlineAlert();
          if (!mounted) return;
          Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => LoginPage(auth: widget.auth)),
            (route) => false,
          );
        },
        authSignOut: () => widget.auth.signOut(),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final dobText = _dob == null
        ? 'Select Date of Birth (18+)'
        : '${_dob!.year}-${_dob!.month.toString().padLeft(2, '0')}-${_dob!.day.toString().padLeft(2, '0')}';

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBackToAuth();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Quick Driver Setup'),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _handleBackToAuth,
          ),
        ),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: AppColors.seseGold.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: AppColors.seseGold.withValues(alpha: 0.4),
                      ),
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.bolt_rounded, color: AppColors.seseGold),
                        SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Get on the road in under 2 minutes. Upload your NIN & vehicle papers anytime before midnight after your first trip.',
                            style: TextStyle(fontSize: 13, height: 1.35),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.red.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _error!,
                        style: const TextStyle(color: Colors.red, fontSize: 13),
                      ),
                    ),
                  ],
                  const SizedBox(height: 20),
                  const Text(
                    '1. Driver Identity',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: TextFormField(
                          key: const Key('roadside_first_name_field'),
                          controller: _firstNameCtrl,
                          textCapitalization: TextCapitalization.words,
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
                          key: const Key('roadside_last_name_field'),
                          controller: _lastNameCtrl,
                          textCapitalization: TextCapitalization.words,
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
                  InkWell(
                    key: const Key('roadside_dob_picker'),
                    onTap: _pickDob,
                    borderRadius: BorderRadius.circular(12),
                    child: InputDecorator(
                      decoration: const InputDecoration(
                        labelText: 'Date of Birth',
                        border: OutlineInputBorder(),
                        suffixIcon: Icon(Icons.calendar_today_outlined, size: 18),
                      ),
                      child: Text(
                        dobText,
                        style: TextStyle(
                          color: _dob == null
                              ? (isDark ? Colors.white54 : Colors.black54)
                              : null,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _PhotoCaptureCard(
                    key: const Key('roadside_selfie_card'),
                    title: 'Live Selfie (Camera Only)',
                    subtitle: _selfieUrl != null
                        ? 'Selfie captured'
                        : 'Take a clear front-facing photo',
                    icon: Icons.face_retouching_natural,
                    captured: _selfieUrl != null,
                    busy: _uploading,
                    onTap: () => _captureAndUpload(
                      slot: 'selfie',
                      cameraOnly: true,
                      onUploaded: (u) => _selfieUrl = u,
                    ),
                  ),
                  const SizedBox(height: 22),
                  const Text(
                    '2. Vehicle & Plate Photos',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    key: const Key('roadside_vehicle_type_dropdown'),
                    initialValue: _vehicleType,
                    decoration: const InputDecoration(
                      labelText: 'Vehicle Type',
                      border: OutlineInputBorder(),
                    ),
                    items: _vehicleTypes
                        .map(
                          (vt) => DropdownMenuItem(
                            value: vt.value,
                            child: Row(
                              children: [
                                Icon(vt.icon, size: 18),
                                const SizedBox(width: 8),
                                Text(vt.label),
                              ],
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setState(() => _vehicleType = v);
                    },
                  ),
                  if (_isMotorized) ...[
                    const SizedBox(height: 12),
                    TextFormField(
                      key: const Key('roadside_plate_field'),
                      controller: _plateCtrl,
                      textCapitalization: TextCapitalization.characters,
                      decoration: const InputDecoration(
                        labelText: 'Plate Number (e.g. LSD456XY)',
                        border: OutlineInputBorder(),
                        prefixIcon: Icon(Icons.confirmation_number_outlined),
                      ),
                      validator: (v) {
                        if (!_isMotorized) return null;
                        return (v == null || v.trim().length < 3)
                            ? 'Enter your plate number'
                            : null;
                      },
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      if (_needsFrontPhoto) ...[
                        Expanded(
                          child: _PhotoCaptureCard(
                            key: const Key('roadside_front_photo_card'),
                            title: 'Front Vehicle / Plate',
                            subtitle: _frontPhotoUrl != null
                                ? 'Captured'
                                : 'Tap to snap',
                            icon: Icons.directions_car_filled_outlined,
                            captured: _frontPhotoUrl != null,
                            busy: _uploading,
                            onTap: () => _captureAndUpload(
                              slot: 'vehicle_front',
                              onUploaded: (u) => _frontPhotoUrl = u,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Expanded(
                        child: _PhotoCaptureCard(
                          key: const Key('roadside_back_photo_card'),
                          title: 'Back Vehicle / Plate',
                          subtitle: _backPhotoUrl != null
                              ? 'Captured'
                              : 'Tap to snap',
                          icon: Icons.local_taxi_outlined,
                          captured: _backPhotoUrl != null,
                          busy: _uploading,
                          onTap: () => _captureAndUpload(
                            slot: 'vehicle_back',
                            onUploaded: (u) => _backPhotoUrl = u,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 26),
                  FilledButton(
                    key: const Key('roadside_start_driving_btn'),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.seseGold,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(vertical: 15),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                    onPressed: (_submitting || _uploading)
                        ? null
                        : () => _submitRoadsideSignup(openFullDocsAfter: false),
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
                            'Continue to Driver Dashboard',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                  ),
                  const SizedBox(height: 12),
                  TextButton(
                    key: const Key('roadside_complete_full_profile_link'),
                    onPressed: (_submitting || _uploading)
                        ? null
                        : () => _submitRoadsideSignup(openFullDocsAfter: true),
                    child: const Text(
                      'Have your documents ready? Complete full profile now',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PhotoCaptureCard extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;
  final bool captured;
  final bool busy;
  final VoidCallback onTap;

  const _PhotoCaptureCard({
    super.key,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.captured,
    required this.busy,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: busy ? null : onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: captured
                ? Colors.green
                : Colors.grey.withValues(alpha: 0.4),
            width: captured ? 1.5 : 1,
          ),
          color: captured ? Colors.green.withValues(alpha: 0.08) : null,
        ),
        child: Column(
          children: [
            Icon(
              captured ? Icons.check_circle : icon,
              color: captured ? Colors.green : AppColors.seseGold,
              size: 28,
            ),
            const SizedBox(height: 6),
            Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              subtitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                color: captured ? Colors.green : Colors.grey,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
