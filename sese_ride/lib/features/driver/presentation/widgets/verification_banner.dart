import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../driver_profile_screen.dart';
import 'roadside_grace_helpers.dart';

/// State-aware persistent Home banner driven strictly by server-managed fields
/// on `drivers/{uid}` (`verificationStatus`, `firstOrderAcceptedAt`,
/// `initialGraceExpiresAt`, `reviewGraceExpiresAt`, `rejectionReason`).
class VerificationBanner extends StatefulWidget {
  final String driverId;
  final AppUser? user;

  const VerificationBanner({
    super.key,
    required this.driverId,
    this.user,
  });

  @override
  State<VerificationBanner> createState() => _VerificationBannerState();
}

class _VerificationBannerState extends State<VerificationBanner> {
  bool _isDismissed = false;
  Timer? _tickTimer;

  @override
  void initState() {
    super.initState();
    _tickTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (mounted && !_isDismissed) setState(() {});
    });
  }

  @override
  void dispose() {
    _tickTimer?.cancel();
    super.dispose();
  }

  void _openProfileDocuments(BuildContext context) {
    final effectiveUser = widget.user ??
        AppUser(
          uid: widget.driverId,
          fullName: 'Driver',
          email: '',
          phoneNumber: '',
          createdAt: DateTime.now(),
          role: UserRole.driver,
        );
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DriverProfileScreen(
          user: effectiveUser,
          openDocumentsSection: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_isDismissed) return const SizedBox.shrink();

    FirebaseFirestore? db;
    try {
      db = FirebaseFirestore.instance;
    } catch (_) {
      return const SizedBox.shrink();
    }

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: db.collection('drivers').doc(widget.driverId).snapshots(),
      builder: (context, snapshot) {
        final data = snapshot.data?.data();
        if (data == null) return const SizedBox.shrink();

        final status = (data[DriverVerification.fieldStatus] ?? '')
            .toString()
            .trim()
            .toLowerCase();
        final profileVerified =
            data[DriverVerification.fieldProfileVerified] == true;
        final isApproved = status == DriverVerification.verified ||
            status == DriverVerification.approved ||
            profileVerified;

        if (isApproved) return const SizedBox.shrink();

        final now = DateTime.now();
        final firstOrderAt = parseServerDateTime(
          data[DriverVerification.fieldFirstOrderAcceptedAt],
        );
        final initialGraceExp = parseServerDateTime(
          data[DriverVerification.fieldInitialGraceExpiresAt],
        );
        final reviewGraceExp = parseServerDateTime(
          data[DriverVerification.fieldReviewGraceExpiresAt],
        );
        final rejectionReason = (data[DriverVerification.fieldRejectionReason] ??
                data[DriverVerification.fieldProfileRejectionReason] ??
                '')
            .toString()
            .trim();

        final theme = Theme.of(context);
        final isDark = theme.brightness == Brightness.dark;

        // 1. Rejected — Awaiting Approval
        if (status == DriverVerification.rejectedAwaitingApproval ||
            status == DriverVerification.rejected) {
          final bannerBg = isDark
              ? theme.colorScheme.errorContainer.withValues(alpha: 0.65)
              : Colors.red.shade50;
          final textColor =
              isDark ? theme.colorScheme.onErrorContainer : Colors.red.shade900;
          final iconColor =
              isDark ? theme.colorScheme.error : Colors.red.shade700;

          return _BannerShell(
            bannerKey: const Key('driver_rejection_banner'),
            backgroundColor: bannerBg,
            borderColor: Colors.red.shade300,
            icon: Icons.error_outline,
            iconColor: iconColor,
            textColor: textColor,
            title: 'Documents Need Update',
            body: rejectionReason.isNotEmpty
                ? '$rejectionReason — Update & resubmit (you will wait for review unless AI verifies everything cleanly).'
                : 'Your documents were not approved. Update & resubmit (you will wait for review unless AI verifies everything cleanly).',
            ctaLabel: 'Update & Resubmit',
            onCtaTap: () => _openProfileDocuments(context),
            onDismiss: () => setState(() => _isDismissed = true),
          );
        }

        // 2. Under Review (24h Grace Active)
        if (status == DriverVerification.underReviewGrace) {
          final remaining = reviewGraceExp != null
              ? formatGraceRemaining(reviewGraceExp, now: now)
              : '24h';
          final expired =
              reviewGraceExp != null && !now.isBefore(reviewGraceExp);
          return _BannerShell(
            bannerKey: const Key('driver_under_review_grace_banner'),
            backgroundColor:
                isDark ? const Color(0xFF2B2412) : const Color(0xFFFFF8E1),
            borderColor: Colors.amber.shade400,
            icon: Icons.hourglass_top_rounded,
            iconColor: isDark ? Colors.amber : Colors.amber.shade900,
            textColor: isDark ? Colors.amber.shade100 : const Color(0xFF5D4037),
            title: expired
                ? 'Review Grace Ended — Under Human Review'
                : 'Under Review • 24h Grace ($remaining)',
            body: expired
                ? 'Your 24-hour review grace ended. Our team is completing your verification.'
                : 'Our team is double-checking your documents. You can keep accepting orders during your 24-hour review grace.',
            ctaLabel: 'View Status',
            onCtaTap: () => _openProfileDocuments(context),
            onDismiss: () => setState(() => _isDismissed = true),
          );
        }

        // 3. Human Review Pending (No Active Grace)
        if (status == DriverVerification.humanReviewPending ||
            status == DriverVerification.pendingHumanReview) {
          return _BannerShell(
            bannerKey: const Key('driver_human_review_pending_banner'),
            backgroundColor:
                isDark ? const Color(0xFF132238) : Colors.blue.shade50,
            borderColor: Colors.blue.shade300,
            icon: Icons.support_agent_rounded,
            iconColor: isDark ? Colors.lightBlueAccent : Colors.blue.shade800,
            textColor: isDark ? Colors.blue.shade100 : Colors.blue.shade900,
            title: 'Human Review in Progress',
            body:
                "Your documents are being reviewed by our team. You'll be able to accept orders once approved.",
            ctaLabel: 'View Profile',
            onCtaTap: () => _openProfileDocuments(context),
            onDismiss: () => setState(() => _isDismissed = true),
          );
        }

        // 4. Unverified Grace (before 1st order / before 00:00 / past 00:00)
        if (status == DriverVerification.unverifiedGrace) {
          if (firstOrderAt == null) {
            return _BannerShell(
              bannerKey: const Key('driver_unverified_grace_pre_order_banner'),
              backgroundColor:
                  isDark ? const Color(0xFF2B2412) : const Color(0xFFFFF8E1),
              borderColor: AppColors.seseGold.withValues(alpha: 0.6),
              icon: Icons.schedule_rounded,
              iconColor: isDark ? AppColors.seseGold : const Color(0xFFE65100),
              textColor: isDark ? Colors.white : const Color(0xFF4E342E),
              title: 'Profile Incomplete',
              body:
                  'Complete your profile anytime. After your first accepted order, you have until 12:00 AM midnight to upload your documents.',
              ctaLabel: 'Complete Profile',
              onCtaTap: () => _openProfileDocuments(context),
              onDismiss: () => setState(() => _isDismissed = true),
            );
          }

          final pastMidnight =
              initialGraceExp != null && !now.isBefore(initialGraceExp);
          if (pastMidnight) {
            return _BannerShell(
              bannerKey: const Key('driver_grace_expired_banner'),
              backgroundColor:
                  isDark ? const Color(0xFF331B14) : Colors.deepOrange.shade50,
              borderColor: Colors.deepOrange.shade300,
              icon: Icons.lock_clock,
              iconColor:
                  isDark ? Colors.deepOrangeAccent : Colors.deepOrange.shade800,
              textColor: isDark
                  ? Colors.deepOrange.shade100
                  : Colors.deepOrange.shade900,
              title: 'Grace Period Ended',
              body:
                  'Grace period ended — complete your profile to accept new orders.',
              ctaLabel: 'Complete Profile',
              onCtaTap: () => _openProfileDocuments(context),
              onDismiss: () => setState(() => _isDismissed = true),
            );
          }

          final remaining = initialGraceExp != null
              ? formatGraceRemaining(initialGraceExp, now: now)
              : 'until 12:00 AM';
          return _BannerShell(
            bannerKey: const Key('driver_midnight_countdown_banner'),
            backgroundColor:
                isDark ? const Color(0xFF2B2412) : const Color(0xFFFFF8E1),
            borderColor: Colors.amber.shade400,
            icon: Icons.timer_outlined,
            iconColor: isDark ? Colors.amber : Colors.amber.shade900,
            textColor: isDark ? Colors.amber.shade100 : const Color(0xFF5D4037),
            title: 'Midnight Cutoff • $remaining',
            body:
                'Complete your profile before midnight to keep accepting orders.',
            ctaLabel: 'Complete Profile',
            onCtaTap: () => _openProfileDocuments(context),
            onDismiss: () => setState(() => _isDismissed = true),
          );
        }

        // 5. Fallback for legacy pending states
        return _BannerShell(
          bannerKey: const Key('driver_verification_banner'),
          backgroundColor: isDark
              ? theme.colorScheme.surfaceContainerHighest
              : const Color(0xFFFFF8E1),
          borderColor: Colors.amber.shade300,
          icon: Icons.info_outline,
          iconColor: isDark ? Colors.amber : const Color(0xFFF57C00),
          textColor:
              isDark ? theme.colorScheme.onSurface : const Color(0xFF5D4037),
          title: 'Verification Pending',
          body:
              'Account pending verification. Complete your profile documents to unlock full access.',
          ctaLabel: 'Complete Profile',
          onCtaTap: () => _openProfileDocuments(context),
          onDismiss: () => setState(() => _isDismissed = true),
        );
      },
    );
  }
}

class _BannerShell extends StatelessWidget {
  final Key bannerKey;
  final Color backgroundColor;
  final Color borderColor;
  final IconData icon;
  final Color iconColor;
  final Color textColor;
  final String title;
  final String body;
  final String ctaLabel;
  final VoidCallback onCtaTap;
  final VoidCallback onDismiss;

  const _BannerShell({
    required this.bannerKey,
    required this.backgroundColor,
    required this.borderColor,
    required this.icon,
    required this.iconColor,
    required this.textColor,
    required this.title,
    required this.body,
    required this.ctaLabel,
    required this.onCtaTap,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Material(
        color: backgroundColor,
        elevation: 1,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          key: bannerKey,
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          decoration: BoxDecoration(
            color: backgroundColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: borderColor),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.2 : 0.06),
                blurRadius: 4,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, color: iconColor, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: textColor,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          body,
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.35,
                            color: textColor.withValues(alpha: 0.9),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  InkWell(
                    key: const Key('dismiss_verification_banner'),
                    onTap: onDismiss,
                    borderRadius: BorderRadius.circular(16),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        Icons.close,
                        size: 16,
                        color: textColor.withValues(alpha: 0.7),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: iconColor,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: onCtaTap,
                  child: Text(
                    '$ctaLabel →',
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
