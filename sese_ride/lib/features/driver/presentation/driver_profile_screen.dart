import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../referral/referral_hub_screen.dart';
import '../../trips/models/trip_models.dart';
import '../../../widgets/verified_badge.dart';
import '../services/driver_profile_service.dart';
import '../services/driver_dispatch_service.dart';
import '../../agent_onboarding/widgets/agent_floating_button.dart';
import '../../agent_onboarding/presentation/agent_application_sheet.dart';
import '../../agent_onboarding/presentation/agent_status_card_sheet.dart';
import 'widgets/driver_documents_submission_sheet.dart';
import 'widgets/roadside_grace_helpers.dart';

/// Dedicated driver profile detail screen.
///
/// - Read-only (lock icon): full name, email, home address, registration
///   details. Drivers cannot edit these directly.
/// - Editable: phone number via an Edit button + bottom sheet, guarded by
///   the active-trip check.
/// - Avatar: tap the circular placeholder to capture a photo with the
///   device camera ONLY (no gallery). Shows a spinner while uploading.
class DriverProfileScreen extends StatefulWidget {
  final AppUser user;

  /// Test seams (fakes in widget tests, production defaults otherwise).
  final DriverProfileService? profileService;
  final DriverStreakService? streakService;
  final bool openDocumentsSection;

  const DriverProfileScreen({
    super.key,
    required this.user,
    this.profileService,
    this.streakService,
    this.openDocumentsSection = false,
  });

  @override
  State<DriverProfileScreen> createState() => _DriverProfileScreenState();
}

class _DriverProfileScreenState extends State<DriverProfileScreen> {
  late final DriverProfileService _profiles =
      widget.profileService ?? DriverProfileService();
  late final DriverStreakService _streaks =
      widget.streakService ?? DriverStreakService();

  bool _uploadingAvatar = false;
  bool _savingExpiry = false;

  @override
  void initState() {
    super.initState();
    if (widget.openDocumentsSection) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          DriverDocumentsSubmissionSheet.show(
            context,
            driverId: widget.user.uid,
          );
        }
      });
    }
  }

  Future<void> _saveExpiry({
    DateTime? license,
    DateTime? inspection,
    DateTime? insurance,
  }) async {
    if (_savingExpiry) return;
    setState(() => _savingExpiry = true);
    try {
      await _profiles.saveDocumentExpiry(
        widget.user.uid,
        licenseExpiry: license,
        inspectionExpiry: inspection,
        insuranceExpiry: insurance,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Document expiry date updated.')),
      );
    } on DriverProfileException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.userMessage)));
    } finally {
      if (mounted) setState(() => _savingExpiry = false);
    }
  }

  Future<void> _captureAvatar([DriverProfile? profile]) async {
    if (_uploadingAvatar) return;

    if (profile != null) {
      if (profile.isPendingPhotoReview) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Your profile photo update is currently under review by SeSe Support.',
            ),
            backgroundColor: Colors.amber,
          ),
        );
        return;
      }

      if (!profile.isPhotoUpdateEligible) {
        final remainingDays = profile.photoUpdateCooldownDaysRemaining;
        final nextDate = profile.nextPhotoUpdateAvailableDate;
        final dateStr = nextDate != null
            ? '${nextDate.year}-${nextDate.month.toString().padLeft(2, '0')}-${nextDate.day.toString().padLeft(2, '0')}'
            : '';

        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.lock_clock, color: Colors.amber),
                SizedBox(width: 8),
                Text('6-Month Photo Limit'),
              ],
            ),
            content: Text(
              'Profile photos can only be updated once every 6 months after approval.\n\n'
              'Next photo update available${dateStr.isNotEmpty ? ' on $dateStr' : ''} '
              '(in $remainingDays day${remainingDays == 1 ? '' : 's'}).',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('OK'),
              ),
            ],
          ),
        );
        return;
      }

      if (profile.isPhotoUpdateEligible) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.camera_alt, color: AppColors.seseGold),
                SizedBox(width: 8),
                Text('Resubmit Profile Photo'),
              ],
            ),
            content: const Text(
              'Updating your profile picture uses your 1 allowed update for the next 6 months.\n\n'
              'Your new photo will be submitted to SeSe Support for review and approval before it replaces your active photo.\n\n'
              'Do you want to proceed?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                ),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Proceed to Camera'),
              ),
            ],
          ),
        );
        if (confirmed != true) return;
      }
    }

    // Surface camera permission issues before starting the spinner — the
    // service returns null silently when permission is denied, so we pre-check
    // here and show actionable feedback to the driver.
    if (!kIsWeb) {
      final permission =
          await MediaPermissionService.ensureFor(ImageSource.camera);
      if (!mounted) return;
      if (permission == MediaPermissionOutcome.permanentlyDenied) {
        await MediaPermissionService.promptIfPermanentlyDenied(context);
        return;
      }
      if (permission == MediaPermissionOutcome.denied) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('Camera permission required to update photo.')),
        );
        return;
      }
    }

    setState(() => _uploadingAvatar = true);
    try {
      final url =
          await _profiles.resubmitProfilePhoto(widget.user.uid);
      if (!mounted) return;
      if (url != null) {
        final isVerified = profile?.isProfileVerified == true;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              isVerified
                  ? 'Profile photo resubmitted! SeSe Support will review your update shortly.'
                  : 'Profile photo updated.',
            ),
            backgroundColor: Colors.green.shade800,
          ),
        );
      }
    } on DriverProfileException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.userMessage)));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Could not update photo. Please try again.')),
      );
    } finally {
      if (mounted) setState(() => _uploadingAvatar = false);
    }
  }

  Future<void> _editPhone(String current) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _PhoneEditorSheet(
        initial: current,
        onSave: (raw) =>
            _profiles.savePhoneNumber(widget.user.uid, raw),
      ),
    );
    if (saved == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Phone number updated.')),
      );
    }
  }

  Future<void> _editDateOfBirth(DateTime? current) async {
    final now = DateTime.now();
    final firstDate = DateTime(1920, 1, 1);
    final lastDate = DateTime(now.year - 18, now.month, now.day);
    DateTime initialDate = current ?? DateTime(1995, 1, 1);
    if (initialDate.isBefore(firstDate)) initialDate = firstDate;
    if (initialDate.isAfter(lastDate)) initialDate = lastDate;

    final picked = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: firstDate,
      lastDate: lastDate,
      helpText: 'Select Date of Birth',
      builder: (ctx, child) {
        final baseTheme = Theme.of(ctx);
        final isDark = baseTheme.brightness == Brightness.dark;
        return Theme(
          data: baseTheme.copyWith(
            colorScheme: baseTheme.colorScheme.copyWith(
              primary: AppColors.seseGold,
              onPrimary: Colors.black,
              surface: isDark ? const Color(0xFF1E1E24) : Colors.white,
            ),
          ),
          child: child!,
        );
      },
    );
    if (picked == null || !mounted) return;
    final iso =
        '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
    try {
      await _profiles.updateProfileField(widget.user.uid, 'dateOfBirth', iso);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Date of Birth updated.'),
          backgroundColor: Colors.green,
        ),
      );
    } on DriverProfileException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.userMessage), backgroundColor: Colors.red),
      );
    }
  }

  /// Opens a bottom-sheet text editor to add or update an unverified/rejected
  /// text field, immediately saving the new value to Firestore.
  Future<void> _editField({
    required String fieldId,
    required String label,
    required String initialValue,
  }) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _TextFieldEditorSheet(
        label: label,
        initialValue: initialValue,
        onSave: (newValue) => _profiles.updateProfileField(
          widget.user.uid,
          fieldId,
          newValue,
        ),
      ),
    );
    if (saved == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$label updated.')),
      );
    }
  }

  /// Opens a dropdown sheet to add or update the vehicle type.
  Future<void> _editVehicleType({
    DriverProfile? profile,
  }) async {
    final vehicleTypes = [
      'Motorcycle',
      'Tricycle (Keke)',
      'Car / Sedan',
      'Mini Van',
      'Cargo Van / Truck',
      'Bicycle',
    ];
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Select Vehicle Type',
                    style: TextStyle(
                        fontWeight: FontWeight.bold, fontSize: 16)),
              ),
              ...vehicleTypes.map((type) => ListTile(
                    title: Text(type),
                    trailing: profile?.initialVehicleType == type
                        ? const Icon(Icons.check, color: Colors.green)
                        : null,
                    onTap: () => Navigator.of(ctx).pop(type),
                  )),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (picked != null && mounted) {
      try {
        await _profiles.updateProfileField(
          widget.user.uid,
          'initialVehicleType',
          picked,
        );
        if (mounted) {
          final isVerified = profile?.isProfileVerified == true ||
              profile?.verificationStatus.toLowerCase() == 'approved';
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                isVerified
                    ? 'Vehicle type change submitted for SeSe Hub review.'
                    : 'Vehicle type updated.',
              ),
            ),
          );
        }
      } on DriverProfileException catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(e.userMessage)));
        }
      }
    }
  }

  /// A field can only be locked if it has a non-empty value AND has been
  /// verified/approved by SeseHub. Empty or unverified fields stay editable.
  bool _didBackfillCreatedAt = false;

  /// Resolves the driver's join date (`drivers.createdAt` -> `users.createdAt` ->
  /// `FirebaseAuth.currentUser?.metadata.creationTime`), formats as `DD/MM/YYYY`,
  /// and backfills `createdAt` once onto `drivers/{uid}` & `users/{uid}` if missing.
  String _formatMemberSince(DateTime? driverCreatedAt) {
    DateTime? resolved = driverCreatedAt;
    if (resolved == null && widget.user.createdAt.year > 1970) {
      resolved = widget.user.createdAt;
    }
    if (resolved == null) {
      try {
        resolved = fb.FirebaseAuth.instance.currentUser?.metadata.creationTime;
      } catch (_) {
        // Unit tests without FirebaseAuth initialized
      }
    }
    if (resolved == null) return '—';

    if (driverCreatedAt == null && !_didBackfillCreatedAt) {
      _didBackfillCreatedAt = true;
      final backfillTs = Timestamp.fromDate(resolved.toUtc());
      try {
        final db = FirebaseFirestore.instance;
        db.collection('drivers').doc(widget.user.uid).set(
          {'createdAt': backfillTs},
          SetOptions(merge: true),
        ).catchError((_) {});
        db.collection('users').doc(widget.user.uid).set(
          {'createdAt': backfillTs},
          SetOptions(merge: true),
        ).catchError((_) {});
      } catch (_) {}
    }

    final local = resolved.toLocal();
    final dd = local.day.toString().padLeft(2, '0');
    final mm = local.month.toString().padLeft(2, '0');
    final yyyy = local.year.toString().padLeft(4, '0');
    return '$dd/$mm/$yyyy';
  }

  /// Sets verificationStatus back to `pending` for hub re-review after the
  /// driver has corrected all rejected fields.
  Future<void> _resubmitProfile(DriverProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Resubmit for review?'),
        content: const Text(
            'Your profile will be sent back to the verification team. '
            'Please ensure all rejected fields have been corrected.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Resubmit'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await _profiles.resubmitProfile(profile.uid);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Profile resubmitted! Our team will review it shortly.'),
          backgroundColor: Colors.green,
        ),
      );
    } on DriverProfileException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.userMessage)));
    }
  }

  void _openAgentWorkflow({String address = ''}) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StreamBuilder<AdminApplication?>(
        stream: AdminApplicationService().applicationStream(widget.user.uid),
        builder: (context, snap) {
          final app = snap.data;
          if (app == null) {
            return AgentApplicationSheet(
              user: widget.user,
              initialAddress: address,
            );
          }
          return AgentStatusCardSheet(
            application: app,
            onResubmit: () {
              showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                backgroundColor: Colors.transparent,
                builder: (_) => AgentApplicationSheet(
                  user: widget.user,
                  initialAddress: address,
                ),
              );
            },
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: const SeseAppBar(title: 'Driver Profile'),
      body: StreamBuilder<DriverProfile?>(
        stream: _profiles.profileStream(widget.user.uid),
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting && !snap.hasData) {
            return const SeseProfileSkeleton();
          }
          final profile = snap.data;
          // Fall back to the signed-in account when the driver doc is
          // missing so the screen still renders something useful.
          final name = (profile?.fullName.isNotEmpty == true)
              ? profile!.fullName
              : widget.user.fullName;
          final email = (profile?.email.isNotEmpty == true)
              ? profile!.email
              : widget.user.email;
          final photo = profile?.photoUrl ?? widget.user.photoUrl;
          final phone = profile?.phoneNumber ?? widget.user.phoneNumber;
          final address = (profile?.homeAddress.isNotEmpty == true)
              ? profile!.homeAddress
              : 'Not provided';

          final isVerifiedDriver = profile?.isProfileVerified == true;

          return StreamBuilder<ActiveTrip?>(
            stream: _streaks.activeTripStream(widget.user.uid),
            builder: (context, tripSnap) {
              final hasActiveTrip = tripSnap.data != null;
              return Stack(
                children: [
                  ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _AvatarCapture(
                          photoUrl: photo,
                          displayName: name,
                          uploading: _uploadingAvatar,
                          onTap: () => _captureAvatar(profile),
                        ),
                        if (profile?.isPendingPhotoReview == true) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.amber.shade50,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.amber.shade300),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.hourglass_top_rounded,
                                    size: 16, color: Colors.amber.shade900),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    'Photo Update Pending Review',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.amber.shade900,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        if (profile?.isProfileVerified == true) ...[
                          const SizedBox(height: 6),
                          const VerifiedBadge(
                              variant: VerifiedBadgeVariant.driver),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  _RoadsideVerificationStatusCard(driverId: widget.user.uid),
                  const SizedBox(height: 8),
                  Center(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            name.isEmpty ? 'Driver' : name,
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(fontWeight: FontWeight.bold),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (profile?.isProfileVerified == true) ...[
                          const SizedBox(width: 6),
                          const Icon(Icons.verified,
                              size: 20, color: AppColors.seseGold),
                        ],
                      ],
                    ),
                  ),
                  Center(
                    child: Text(
                      email,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant),
                    ),
                  ),
                  const SizedBox(height: 20),
                  // ── Rating Stats Card ───────────────────────────────────
                  _DriverRatingCard(profile: profile),
                  const SizedBox(height: 12),
                  // ────────────────────────────────────────────────────────
                  _VerificationField(
                    icon: Icons.person_outline,
                    label: 'Full Name',
                    value: name.isEmpty ? '—' : name,
                    fieldStatus: profile?.fieldReviewStatus['fullName'],
                    pendingValue:
                        profile?.pendingProfileChanges['fullName']?.toString(),
                    onEdit: () => _editField(
                      fieldId: 'fullName',
                      label: 'Full Name',
                      initialValue: name,
                    ),
                  ),
                  _ReadOnlyField(
                    icon: Icons.email_outlined,
                    label: 'Email',
                    value: email.isEmpty ? '—' : email,
                  ),
                  _VerificationField(
                    icon: Icons.calendar_today_rounded,
                    label: 'Date of Birth',
                    value: profile?.dateOfBirth != null
                        ? '${profile!.dateOfBirth!.day.toString().padLeft(2, '0')}/${profile.dateOfBirth!.month.toString().padLeft(2, '0')}/${profile.dateOfBirth!.year.toString().padLeft(4, '0')}'
                        : 'Tap to select',
                    fieldStatus: profile?.fieldReviewStatus['dateOfBirth'],
                    pendingValue: profile?.pendingProfileChanges['dateOfBirth']
                        ?.toString(),
                    onEdit: () => _editDateOfBirth(profile?.dateOfBirth),
                  ),
                  _VerificationField(
                    icon: Icons.home_outlined,
                    label: 'Home / Residential Address',
                    value: address,
                    fieldStatus: profile?.fieldReviewStatus['homeAddress'],
                    pendingValue: (profile?.pendingProfileChanges['homeAddress'] ??
                            profile?.pendingProfileChanges['residentialAddress'])
                        ?.toString(),
                    onEdit: () => _editField(
                      fieldId: 'homeAddress',
                      label: 'Home / Residential Address',
                      initialValue: profile?.homeAddress ?? '',
                    ),
                  ),                  _PhoneField(
                    phone: phone.isEmpty ? '—' : phone,
                    tripBlocked: hasActiveTrip,
                    onEdit: () => _editPhone(
                        profile?.phoneNumber ?? ''),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Registration Details',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  // Show a rejection callout when overall status is rejected
                  if (profile?.verificationStatus ==
                      DriverVerification.rejected) ...[
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.red.shade50,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.red.shade200),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(Icons.error_outline,
                                  color: Colors.red.shade700, size: 18),
                              const SizedBox(width: 6),
                              Text(
                                'Profile Rejected',
                                style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color: Colors.red.shade700,
                                    fontSize: 13),
                              ),
                            ],
                          ),
                          if (profile?.profileRejectionReason.isNotEmpty ==
                              true) ...[
                            const SizedBox(height: 4),
                            Text(
                              profile!.profileRejectionReason,
                              style: TextStyle(
                                  fontSize: 12,
                                  color: Colors.red.shade800),
                            ),
                          ],
                          const SizedBox(height: 4),
                          Text(
                            'Correct the highlighted fields below, then tap Resubmit Profile.',
                            style: TextStyle(
                                fontSize: 12,
                                color: Colors.red.shade700),
                          ),
                        ],
                      ),
                    ),
                  ],
                  // Verification Status — always locked (system field)
                  _ReadOnlyField(
                    icon: Icons.verified_outlined,
                    label: 'Verification Status',
                    value: (profile?.verificationStatus.isNotEmpty == true)
                        ? profile!.verificationStatus
                        : 'PENDING',
                    subtitleBadge: profile?.hasPendingProfileUpdate == true
                        ? 'Pending Review (staged profile edit awaiting SeSe Hub)'
                        : null,
                  ),
                  // Driver's License No — editable (staged for Hub review once approved)
                  _VerificationField(
                    icon: Icons.badge_outlined,
                    label: "Driver's License No",
                    value: (profile?.licenseNo.isNotEmpty == true)
                        ? profile!.licenseNo
                        : '—',
                    fieldStatus: profile?.fieldReviewStatus['licenseNo'],
                    pendingValue: (profile
                                ?.pendingProfileChanges['driversLicenseNumber'] ??
                            profile?.pendingProfileChanges['licenseNo'])
                        ?.toString(),
                    onEdit: () => _editField(
                      fieldId: 'licenseNo',
                      label: "Driver's License No",
                      initialValue: profile?.licenseNo ?? '',
                    ),
                  ),
                  // Registered Vehicle Type — editable (staged for Hub review once approved)
                  _VerificationField(
                    icon: Icons.directions_car_outlined,
                    label: 'Registered Vehicle Type',
                    value:
                        (profile?.initialVehicleType.isNotEmpty == true)
                            ? profile!.initialVehicleType
                            : '—',
                    fieldStatus:
                        profile?.fieldReviewStatus['initialVehicleType'],
                    pendingValue: (profile?.pendingProfileChanges['vehicleType'] ??
                            profile?.pendingProfileChanges['initialVehicleType'])
                        ?.toString(),
                    onEdit: () => _editVehicleType(
                      profile: profile,
                    ),
                  ),
                  // Resubmit button — only shown when status is rejected
                  if (profile?.verificationStatus ==
                      DriverVerification.rejected) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        key: const Key('resubmit_profile_button'),
                        icon: const Icon(Icons.send_outlined),
                        label: const Text('Resubmit Profile'),
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.seseGold,
                          foregroundColor: Colors.black,
                        ),
                        onPressed: () => _resubmitProfile(profile!),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  _ReadOnlyField(
                    icon: Icons.calendar_month_outlined,
                    label: 'Member Since',
                    value: _formatMemberSince(profile?.createdAt),
                  ),
                  _ReadOnlyField(
                    icon: Icons.tag,
                    label: 'Driver ID',
                    // Strict role isolation: the driver ID lives ONLY on the
                    // driver profile. The signed-in AppUser is a customer
                    // profile doc, so its SC id must never be displayed here
                    // as a driver ID.
                    value: profile?.sequentialId.isNotEmpty == true
                        ? profile!.sequentialId
                        : '—',
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Document Expiry Dates',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Keep your license, inspection, and insurance dates current. '
                    'Expired documents will prevent you from going online.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 8),
                  _ExpiryDateField(
                    key: const Key('license_expiry_field'),
                    label: "Driver's License Expiry",
                    icon: Icons.badge_outlined,
                    value: profile?.licenseExpiry,
                    saving: _savingExpiry,
                    onPicked: (d) => _saveExpiry(license: d),
                  ),
                  _ExpiryDateField(
                    key: const Key('inspection_expiry_field'),
                    label: 'Vehicle Inspection Expiry',
                    icon: Icons.car_repair,
                    value: profile?.inspectionExpiry,
                    saving: _savingExpiry,
                    onPicked: (d) => _saveExpiry(inspection: d),
                  ),
                  _ExpiryDateField(
                    key: const Key('insurance_expiry_field'),
                    label: 'Vehicle Insurance Expiry',
                    icon: Icons.security_outlined,
                    value: profile?.insuranceExpiry,
                    saving: _savingExpiry,
                    onPicked: (d) => _saveExpiry(insurance: d),
                  ),
                  const SizedBox(height: 16),
                  SettingsTile(
                    tileKey: const Key('driver_referral_tile'),
                    leading: const Icon(Icons.card_giftcard_outlined,
                        color: AppColors.seseGold),
                    title: 'Refer & Earn',
                    infoDescription:
                        'Invite friends & drivers to earn 1% referral credits on completed trips.',
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => ReferralHubScreen(user: widget.user),
                    )),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Legal & Compliance',
                    style: Theme.of(context)
                        .textTheme
                        .titleSmall
                        ?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  SettingsTile(
                    tileKey: const Key('driver_profile_terms_tile'),
                    leading: const Icon(Icons.description_outlined),
                    title: 'Terms of Use',
                    infoDescription:
                        'Review terms governing driver partner operations on SESE.',
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => LegalDocumentViewer.showTerms(context),
                  ),
                  SettingsTile(
                    tileKey: const Key('driver_profile_privacy_tile'),
                    leading: const Icon(Icons.privacy_tip_outlined),
                    title: 'Privacy Policy',
                    infoDescription:
                        'Learn how SESE handles driver location, identity, and personal data.',
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => LegalDocumentViewer.showPrivacy(context),
                  ),
                ],
              ),
              if (isVerifiedDriver)
                Positioned(
                  bottom: 20,
                  right: 16,
                  child: StreamBuilder<AdminApplication?>(
                    stream: AdminApplicationService()
                        .applicationStream(widget.user.uid),
                    builder: (context, snap) {
                      final app = snap.data;
                      return AgentFloatingButton(
                        isPending: app?.isPending == true,
                        onTap: () => _openAgentWorkflow(address: address),
                      );
                    },
                  ),
                ),
            ],
          );
        },
      );
    },
  ),
);
  }
}

/// Circular avatar placeholder; tap captures with the device camera.
/// Shows a spinner overlay while uploading.
class _AvatarCapture extends StatelessWidget {
  final String photoUrl;
  final String displayName;
  final bool uploading;
  final VoidCallback onTap;

  const _AvatarCapture({
    required this.photoUrl,
    required this.displayName,
    required this.uploading,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      key: const Key('profile_avatar_capture'),
      onTap: uploading ? null : onTap,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (photoUrl.isNotEmpty)
            CircleAvatar(
              radius: 52,
              backgroundImage: NetworkImage(photoUrl),
              onBackgroundImageError: (exception, stackTrace) {},
              child: uploading
                  ? const CircularProgressIndicator()
                  : null,
            )
          else
            UserAvatar(displayName: displayName, radius: 52),
          Positioned(
            bottom: 0,
            right: 0,
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: Theme.of(context).colorScheme.primary,
              ),
              child: uploading
                  ? SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color:
                            Theme.of(context).colorScheme.onPrimary,
                      ),
                    )
                  : Icon(
                      Icons.camera_alt,
                      size: 18,
                      color: Theme.of(context).colorScheme.onPrimary,
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Locked read-only field.
class _ReadOnlyField extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final String? subtitleBadge;

  const _ReadOnlyField({
    required this.icon,
    required this.label,
    required this.value,
    this.subtitleBadge,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(icon, color: scheme.primary),
        title: Text(label,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              value,
              style: Theme.of(context)
                  .textTheme
                  .bodyLarge
                  ?.copyWith(color: scheme.onSurface),
            ),
            if (subtitleBadge != null && subtitleBadge!.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFFBEB),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: const Color(0xFFF59E0B)),
                ),
                child: Text(
                  subtitleBadge!,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFB45309),
                  ),
                ),
              ),
            ],
          ],
        ),
        trailing: Icon(Icons.lock_outline,
            size: 18, color: scheme.onSurfaceVariant),
      ),
    );
  }
}

/// Verification-aware field row for driver profile Registration Details.
///
/// Renders a lock icon when approved or system-locked, an edit icon when
/// rejected or unsubmitted (and [onEdit] is provided), plus a coloured badge
/// showing the field's review status.
///
/// When [fieldStatus] is `rejected`, the rejection reason is shown in an amber
/// container below the value so the driver knows what to fix.
class _VerificationField extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  /// Null = always locked (system read-only, e.g. Driver ID, Member Since).
  final FieldReviewStatus? fieldStatus;

  /// Called when the driver taps the edit icon/button.
  /// If null the field is always locked regardless of status.
  final VoidCallback? onEdit;

  /// Optional staged edit value awaiting SeSe Hub approval.
  final String? pendingValue;

  const _VerificationField({
    required this.icon,
    required this.label,
    required this.value,
    this.fieldStatus,
    this.onEdit,
    this.pendingValue,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isRejected = fieldStatus?.isRejected == true;
    final isApproved = fieldStatus?.isApproved == true;
    final isPending = fieldStatus?.isPending == true ||
        (pendingValue != null && pendingValue!.trim().isNotEmpty);
    final canEdit = onEdit != null;

    Widget trailing;
    if (canEdit) {
      // Consistent pencil + "Edit" action matching the Phone Number row.
      trailing = TextButton.icon(
        key: Key('edit_${label.replaceAll(' ', '_').toLowerCase()}'),
        icon: const Icon(Icons.edit, size: 16),
        label: const Text('Edit'),
        style: TextButton.styleFrom(
          foregroundColor:
              isRejected ? Colors.orange.shade700 : AppColors.seseGold,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onEdit,
      );
    } else if (isApproved) {
      trailing = const Icon(Icons.check_circle, size: 20, color: Colors.green);
    } else {
      trailing =
          Icon(Icons.lock_outline, size: 18, color: scheme.onSurfaceVariant);
    }

    Widget? statusChip;
    if (isApproved) {
      statusChip = Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.green.shade50,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.green.shade200),
        ),
        child: Text('Approved',
            style: TextStyle(
                fontSize: 10,
                color: Colors.green.shade700,
                fontWeight: FontWeight.w600)),
      );
    } else if (isRejected) {
      statusChip = Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.red.shade50,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.red.shade200),
        ),
        child: Text('Rejected',
            style: TextStyle(
                fontSize: 10,
                color: Colors.red.shade700,
                fontWeight: FontWeight.w600)),
      );
    } else if (isPending) {
      statusChip = Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Colors.orange.shade50,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.orange.shade200),
        ),
        child: Text('Pending',
            style: TextStyle(
                fontSize: 10,
                color: Colors.orange.shade700,
                fontWeight: FontWeight.w600)),
      );
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, color: scheme.primary, size: 20),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              label,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(color: scheme.onSurfaceVariant),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (statusChip != null) ...[
                            const SizedBox(width: 6),
                            statusChip,
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        value.isEmpty ? '—' : value,
                        style: Theme.of(context)
                            .textTheme
                            .bodyLarge
                            ?.copyWith(color: scheme.onSurface),
                      ),
                      if (pendingValue != null &&
                          pendingValue!.trim().isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          'Pending Review: ${pendingValue!.trim()}',
                          style: const TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: Color(0xFFB45309),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                trailing,
              ],
            ),
            if (isRejected && (fieldStatus?.reason?.isNotEmpty == true)) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.orange.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.orange.shade200),
                ),
                child: Text(
                  'Reason: ${fieldStatus!.reason}',
                  style: TextStyle(
                      fontSize: 12, color: Colors.orange.shade800),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Phone row with a guarded Edit button.
class _PhoneField extends StatelessWidget {
  final String phone;
  final bool tripBlocked;
  final VoidCallback onEdit;

  const _PhoneField({
    required this.phone,
    required this.tripBlocked,
    required this.onEdit,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(Icons.phone_outlined, color: scheme.primary),
        title: Text('Phone Number',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              phone,
              style: Theme.of(context)
                  .textTheme
                  .bodyLarge
                  ?.copyWith(color: scheme.onSurface),
            ),
            if (tripBlocked)
              const Text(
                'Phone number cannot be updated during an active trip.',
                style: TextStyle(fontSize: 11, color: Colors.redAccent),
              ),
          ],
        ),
        trailing: TextButton.icon(
          key: const Key('phone_edit_button'),
          icon: const Icon(Icons.edit, size: 16),
          label: const Text('Edit'),
          onPressed: tripBlocked ? null : onEdit,
        ),
      ),
    );
  }
}

/// Bottom-sheet phone editor.
class _PhoneEditorSheet extends StatefulWidget {
  final String initial;
  final Future<void> Function(String raw) onSave;

  const _PhoneEditorSheet({required this.initial, required this.onSave});

  @override
  State<_PhoneEditorSheet> createState() => _PhoneEditorSheetState();
}

class _PhoneEditorSheetState extends State<_PhoneEditorSheet> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initial);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(_ctrl.text);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on DriverProfileException catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.userMessage;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // 16px gutters so the phone field + save bar span edge-to-edge.
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.85,
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.only(
            left: 16,
            right: 16,
            top: 12,
            bottom: MediaQuery.of(context).viewInsets.bottom + 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Update Phone Number',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
              const SizedBox(height: 12),
              SesePhoneInputField(
                controller: _ctrl,
                initialValue: widget.initial,
                labelText: 'Phone number',
                enabled: !_saving,
                onChanged: (e164) {
                  if (e164.isNotEmpty && _ctrl.text != e164) {
                    _ctrl.text = e164;
                  }
                },
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!,
                    style:
                        TextStyle(color: Colors.red.shade800, fontSize: 12)),
              ],
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _saving ? null : _save,
                child: Text(_saving ? 'Saving…' : 'Save'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Expiry date picker row
// ---------------------------------------------------------------------------

/// Generic text field editor sheet for correcting a single rejected field.
class _TextFieldEditorSheet extends StatefulWidget {
  final String label;
  final String initialValue;
  final Future<void> Function(String newValue) onSave;

  const _TextFieldEditorSheet({
    required this.label,
    required this.initialValue,
    required this.onSave,
  });

  @override
  State<_TextFieldEditorSheet> createState() => _TextFieldEditorSheetState();
}

class _TextFieldEditorSheetState extends State<_TextFieldEditorSheet> {
  late final TextEditingController _ctrl =
      TextEditingController(text: widget.initialValue);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final val = _ctrl.text.trim();
    if (val.isEmpty) {
      setState(() => _error = 'Please enter a value.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(val);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on DriverProfileException catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.userMessage;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = 'Could not save. Check your connection.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: 16,
          bottom: MediaQuery.of(context).viewInsets.bottom + 16,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Update ${widget.label}',
                style: const TextStyle(
                    fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            TextField(
              controller: _ctrl,
              enabled: !_saving,
              decoration: InputDecoration(
                labelText: widget.label,
                border: const OutlineInputBorder(),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!,
                  style: TextStyle(
                      color: Colors.red.shade800, fontSize: 12)),
            ],
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _saving ? null : _save,
              child: Text(_saving ? 'Saving…' : 'Save'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Tappable Card that shows the current expiry date for one compliance
/// document and opens a [showDatePicker] modal to update it.
///
/// Status chip colour:
/// - Red   → already expired
/// - Amber → expiring within 7 days
/// - Green → valid (>7 days remaining)
/// - Grey  → not yet entered
class _ExpiryDateField extends StatelessWidget {
  final String label;
  final IconData icon;
  final DateTime? value;
  final bool saving;
  final void Function(DateTime picked) onPicked;

  const _ExpiryDateField({
    super.key,
    required this.label,
    required this.icon,
    required this.value,
    required this.saving,
    required this.onPicked,
  });

  Color _chipColor(DateTime? v) {
    if (v == null) return Colors.grey;
    final today = DateTime.now();
    if (v.isBefore(today)) return Colors.red;
    if (v.isBefore(today.add(const Duration(days: 7)))) return Colors.orange;
    return Colors.green;
  }

  String _chipLabel(DateTime? v) {
    if (v == null) return 'Not set';
    final today = DateTime.now();
    if (v.isBefore(today)) return 'EXPIRED';
    final diff = v.difference(today).inDays;
    if (diff < 7) return 'Expires in $diff day${diff == 1 ? '' : 's'}';
    return 'Valid';
  }

  String _formatDate(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final chipColor = _chipColor(value);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(icon, color: scheme.primary),
        title: Text(
          label,
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
        subtitle: Row(
          children: [
            Text(
              value != null ? _formatDate(value!) : 'Tap to set',
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            const SizedBox(width: 8),
            Chip(
              label: Text(
                _chipLabel(value),
                style: const TextStyle(fontSize: 10, color: Colors.white),
              ),
              backgroundColor: chipColor,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ],
        ),
        trailing: saving
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(Icons.edit_calendar_outlined,
                size: 20, color: scheme.onSurfaceVariant),
        onTap: saving
            ? null
            : () async {
                final picked = await showDatePicker(
                  context: context,
                  initialDate:
                      value ?? DateTime.now().add(const Duration(days: 365)),
                  firstDate: DateTime(2020),
                  lastDate: DateTime(2035),
                  helpText: 'Select $label date',
                );
                if (picked != null) onPicked(picked);
              },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Driver Rating Stats Card
// ---------------------------------------------------------------------------

/// Shows the driver's real-time rating stats in a gold-accented card.
/// Displayed above "Registration Details" on the driver profile screen.
class _DriverRatingCard extends StatelessWidget {
  final DriverProfile? profile;
  const _DriverRatingCard({required this.profile});

  @override
  Widget build(BuildContext context) {
    final p = profile;
    final hasRatings = p != null && p.totalRatingCount > 0;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.seseGold.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: AppColors.seseGold.withValues(alpha: 0.28)),
      ),
      child: hasRatings
          ? Row(
              children: [
                const Icon(Icons.star_rounded,
                    color: AppColors.seseGold, size: 22),
                const SizedBox(width: 6),
                Text(
                  p.averageRating.toStringAsFixed(1),
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: AppColors.seseGold,
                      ),
                ),
                const SizedBox(width: 6),
                Text(
                  '(${p.ratingPercentage.toStringAsFixed(0)}% star score)',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '• ${p.totalRatingCount} ${p.totalRatingCount == 1 ? "rating" : "ratings"}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            )
          : Row(
              children: [
                Icon(Icons.star_outline,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    size: 20),
                const SizedBox(width: 8),
                Text(
                  'New Driver • 0 ratings',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color:
                            Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ],
            ),
    );
  }
}


class _RoadsideVerificationStatusCard extends StatelessWidget {
  final String driverId;

  const _RoadsideVerificationStatusCard({required this.driverId});

  @override
  Widget build(BuildContext context) {
    FirebaseFirestore? db;
    try {
      db = FirebaseFirestore.instance;
    } catch (_) {
      return const SizedBox.shrink();
    }

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: db.collection('drivers').doc(driverId).snapshots(),
      builder: (context, snap) {
        final data = snap.data?.data();
        if (data == null) return const SizedBox.shrink();

        final status = (data[DriverVerification.fieldStatus] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        final isVerified =
            status == DriverVerification.verified ||
                status == DriverVerification.approved ||
                data[DriverVerification.fieldProfileVerified] == true;
        if (isVerified) return const SizedBox.shrink();

        final firstOrderAt =
            parseServerDateTime(data[DriverVerification.fieldFirstOrderAcceptedAt]);
        final initialGraceExp =
            parseServerDateTime(data[DriverVerification.fieldInitialGraceExpiresAt]);
        final reviewGraceExp =
            parseServerDateTime(data[DriverVerification.fieldReviewGraceExpiresAt]);
        final reviewGraceUsed =
            data[DriverVerification.fieldReviewGraceGranted] == true;
        final rejectionReason =
            (data[DriverVerification.fieldRejectionReason] ??
                    data[DriverVerification.fieldProfileRejectionReason] ??
                    '')
                .toString()
                .trim();
        final rawFlags = data[DriverVerification.fieldAiVerificationFlags] ??
            data[DriverVerification.fieldAiDetectedIssues];
        final flags = rawFlags is List
            ? rawFlags
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .toList()
            : const <String>[];

        final now = DateTime.now();
        final Color accent;
        final IconData icon;
        final String title;
        final String subtitle;
        final String ctaLabel;

        if (status == DriverVerification.rejectedAwaitingApproval ||
            status == DriverVerification.rejected) {
          accent = Colors.red;
          icon = Icons.error_outline;
          title = 'Documents Need Update';
          subtitle = rejectionReason.isNotEmpty
              ? '$rejectionReason${reviewGraceUsed ? '\n\nNo second 24h grace is available; clean matching documents will still auto-verify via AI.' : ''}'
              : 'Please update and resubmit your documents to accept orders.';
          ctaLabel = 'Update & Resubmit Documents';
        } else if (status == DriverVerification.underReviewGrace) {
          accent = Colors.amber.shade800;
          icon = Icons.hourglass_top_rounded;
          title = 'Under Review (24h Grace Active)';
          subtitle = reviewGraceExp != null && now.isBefore(reviewGraceExp)
              ? 'Our review team is checking your documents. ${formatGraceRemaining(reviewGraceExp, now: now)} in your one-time 24h review grace.'
              : 'Your 24h review grace window has ended. Our team is finishing your review.';
          ctaLabel = 'View / Update Documents';
        } else if (status == DriverVerification.humanReviewPending ||
            status == DriverVerification.pendingHumanReview) {
          accent = Colors.blue.shade700;
          icon = Icons.support_agent_rounded;
          title = 'Awaiting Human Review';
          subtitle =
              'Your documents are with our review team. You will be able to accept orders once approved.';
          ctaLabel = 'Update Documents';
        } else {
          final graceExpired = initialGraceExp != null && !now.isBefore(initialGraceExp);
          accent = graceExpired ? Colors.deepOrange : AppColors.seseGold;
          icon = graceExpired ? Icons.lock_clock : Icons.assignment_outlined;
          title = graceExpired
              ? 'Grace Period Ended'
              : firstOrderAt == null
                  ? 'Complete Profile & Documents'
                  : 'Complete Before Midnight';
          subtitle = graceExpired
              ? 'Upload your NIN and vehicle documents to resume accepting orders.'
              : firstOrderAt == null
                  ? 'Upload your NIN and vehicle documents anytime. After your first accepted order, you have until 12:00 AM midnight.'
                  : initialGraceExp != null
                      ? 'Complete your profile before midnight (${formatGraceRemaining(initialGraceExp, now: now)}) to keep accepting orders.'
                      : 'Upload your NIN and vehicle documents to unlock full verified access.';
          ctaLabel = 'Complete Profile & Documents';
        }

        return Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: accent.withValues(alpha: 0.4)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(icon, color: accent, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: accent,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(subtitle, style: const TextStyle(fontSize: 13, height: 1.4)),
              if (flags.isNotEmpty &&
                  status != DriverVerification.rejectedAwaitingApproval &&
                  status != DriverVerification.rejected) ...[
                const SizedBox(height: 10),
                Text(
                  'Items our team is double-checking:',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: accent,
                  ),
                ),
                const SizedBox(height: 4),
                for (final flag in flags.take(4))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text('• $flag', style: const TextStyle(fontSize: 12)),
                  ),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                key: const Key('profile_open_documents_submission_btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                ),
                onPressed: () => DriverDocumentsSubmissionSheet.show(
                  context,
                  driverId: driverId,
                  initialDriverData: data,
                ),
                icon: const Icon(Icons.upload_file),
                label: Text(
                  ctaLabel,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
