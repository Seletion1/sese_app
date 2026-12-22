import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../driver_profile_screen.dart';

/// Resolves a valid IANA timezone identifier for the device without requiring
/// extra native plugins. Falls back to `'Africa/Lagos'` when unavailable.
String resolveDeviceIanaTimezone() {
  final name = DateTime.now().timeZoneName.trim();
  // On some platforms `timeZoneName` is already an IANA identifier (e.g. 'Africa/Lagos')
  if (name.contains('/') && name.length <= 64 && !name.contains(' ')) {
    return name;
  }
  final offsetMinutes = DateTime.now().timeZoneOffset.inMinutes;
  switch (offsetMinutes) {
    case 60:
      return 'Africa/Lagos';
    case 0:
      return 'UTC';
    case 120:
      return 'Africa/Johannesburg';
    case 180:
      return 'Africa/Nairobi';
    case -300:
      return 'America/New_York';
    case -240:
      return 'America/New_York';
    case -360:
      return 'America/Chicago';
    case -480:
      return 'America/Los_Angeles';
    case 330:
      return 'Asia/Kolkata';
    case 480:
      return 'Asia/Singapore';
    case 540:
      return 'Asia/Tokyo';
    default:
      return 'Africa/Lagos';
  }
}

/// Parses a Firestore Timestamp, ISO-8601 string, or epoch-ms integer into a
/// local [DateTime].
DateTime? parseServerDateTime(dynamic raw) {
  if (raw == null) return null;
  if (raw is Timestamp) return raw.toDate();
  if (raw is DateTime) return raw;
  if (raw is int) return DateTime.fromMillisecondsSinceEpoch(raw);
  if (raw is String && raw.trim().isNotEmpty) {
    return DateTime.tryParse(raw.trim());
  }
  return null;
}

/// Formats a remaining duration in a clean, human-readable countdown string.
String formatGraceRemaining(DateTime expiresAt, {DateTime? now}) {
  final ref = now ?? DateTime.now();
  final diff = expiresAt.difference(ref);
  if (diff.isNegative || diff.inSeconds <= 0) return 'Expired';
  final hours = diff.inHours;
  final minutes = diff.inMinutes.remainder(60);
  if (hours > 0) {
    return '${hours}h ${minutes}m left';
  }
  return '${minutes.clamp(1, 59)}m left';
}

/// Non-blocking snackbar notice shown when a driver goes online while not
/// yet `verified`.
void showUnverifiedOnlineNotice(BuildContext context) {
  ScaffoldMessenger.of(context).removeCurrentSnackBar();
  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(
      content: Text(
        'You are going online with an unverified profile. '
        'You may not be able to accept orders until your documents are completed.',
      ),
      duration: Duration(seconds: 5),
      behavior: SnackBarBehavior.floating,
    ),
  );
}

/// Clean modal bottom sheet displayed when an unverified / grace-expired /
/// pending-review / rejected driver taps Accept Order and the server returns
/// `PROFILE_INCOMPLETE_ACCEPT_BLOCKED`.
///
/// Never forces the driver offline: "Stay Online" simply dismisses the sheet.
Future<void> showCompleteProfileAcceptBlockedSheet(
  BuildContext context, {
  required String driverId,
  AppUser? user,
  String? serverMessage,
  String? verificationStatus,
  String? rejectionReason,
}) async {
  final status = (verificationStatus ?? '').trim().toLowerCase();
  final String bodyText;
  if (serverMessage != null && serverMessage.trim().isNotEmpty) {
    bodyText = serverMessage.trim();
  } else if (status == DriverVerification.rejectedAwaitingApproval ||
      status == DriverVerification.rejected) {
    bodyText = (rejectionReason != null && rejectionReason.trim().isNotEmpty)
        ? 'Your documents need an update before you can accept orders: ${rejectionReason.trim()}'
        : 'Your verification documents were not approved. Update and resubmit them to accept new orders.';
  } else if (status == DriverVerification.humanReviewPending ||
      status == DriverVerification.pendingHumanReview) {
    bodyText =
        'Your documents are currently with our human review desk. You will be able to accept orders as soon as they are approved.';
  } else {
    bodyText =
        'Your onboarding grace period has ended. Upload your NIN and vehicle documents in Profile & Documents to continue accepting orders.';
  }

  final effectiveUser = user ??
      AppUser(
        uid: driverId,
        fullName: 'Driver',
        email: '',
        phoneNumber: '',
        createdAt: DateTime.now(),
        role: UserRole.driver,
      );

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final isDark = theme.brightness == Brightness.dark;
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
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
              const SizedBox(height: 20),
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: AppColors.seseGold.withValues(alpha: 0.16),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.verified_user_outlined,
                      color: AppColors.seseGold,
                      size: 26,
                    ),
                  ),
                  const SizedBox(width: 14),
                  const Expanded(
                    child: Text(
                      'Complete Your Profile to Accept Orders',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                bodyText,
                style: TextStyle(
                  fontSize: 14,
                  height: 1.45,
                  color: isDark ? Colors.white70 : Colors.black87,
                ),
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                key: const Key('accept_blocked_complete_profile_btn'),
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: () {
                  Navigator.of(ctx).pop();
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => DriverProfileScreen(
                        user: effectiveUser,
                        openDocumentsSection: true,
                      ),
                    ),
                  );
                },
                icon: const Icon(Icons.assignment_turned_in_outlined),
                label: const Text(
                  'Complete Profile & Documents',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton(
                key: const Key('accept_blocked_stay_online_btn'),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 13),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('Stay Online'),
              ),
            ],
          ),
        ),
      );
    },
  );
}
