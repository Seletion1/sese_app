import 'dart:async';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sese_core/sese_core.dart';

import '../../home/driver_home_shell.dart';
import '../../permissions/permission_onboarding_gate.dart';
import '../../settings/role_controller.dart';
import 'widgets/driver_documents_submission_sheet.dart';

/// Backward-compatible seam for existing onboarding widget tests.
class DriverOnboardingService {
  const DriverOnboardingService();
}

/// Unified Driver Onboarding entry point.
///
/// Launches the single step-by-step guided **Driver Profile Wizard**
/// ([DriverDocumentsSubmissionSheet]) — one requirement per screen with native
/// vector photo guides — retiring the legacy stacked form so every entry point
/// (`AuthScreen`, `ModeSwitcher → Switch to Driver Mode → Get Started`,
/// `AuthGate`) shares one consistent, zero-duplication onboarding flow.
class DriverOnboardingScreen extends StatelessWidget {
  final AppUser user;
  final AuthRepository auth;

  /// Injectable seams kept for backward compatibility with existing tests.
  final DriverOnboardingService? onboardingService;
  final ImagePicker? imagePicker;

  /// Optional test seam overriding the live Hub onboarding config stream.
  final DriverOnboardingConfig? onboardingConfig;

  const DriverOnboardingScreen({
    super.key,
    required this.user,
    required this.auth,
    this.onboardingService,
    this.imagePicker,
    this.onboardingConfig,
  });

  Map<String, dynamic> _initialDriverData() {
    final parts = user.fullName.trim().split(RegExp(r'\s+'));
    final firstName = parts.isEmpty ? '' : parts.first;
    final lastName = parts.length < 2 ? '' : parts.sublist(1).join(' ');
    return <String, dynamic>{
      'firstName': firstName,
      'lastName': lastName,
      'email': user.email,
      'phoneNumber': user.phoneNumber,
      if (user.photoUrl.trim().isNotEmpty) 'photoUrl': user.photoUrl.trim(),
    };
  }

  void _finishOnboarding(BuildContext context) {
    final driverUser = user.copyWith(role: UserRole.driver);
    unawaited(RoleController.instance.activateMode(driverUser.uid, UserRole.driver));
    Navigator.of(context, rootNavigator: true).pushAndRemoveUntil(
      MaterialPageRoute<void>(
        builder: (_) => PermissionOnboardingGate.wrap(
          user: driverUser,
          role: UserRole.driver,
          auth: auth,
          child: DriverHomeShell(user: driverUser, auth: auth),
        ),
      ),
      (route) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    return DriverDocumentsSubmissionSheet(
      driverId: user.uid,
      initialDriverData: _initialDriverData(),
      onboardingConfig: onboardingConfig,
      imagePicker: imagePicker,
      onCompleted: () => _finishOnboarding(context),
      onClose: () {
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        } else {
          _finishOnboarding(context);
        }
      },
    );
  }
}
