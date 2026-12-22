/// Shared verification constants for the driver onboarding pipeline and
/// customer profile verification, used by sese_ride and sese_hub.
///
/// Driver lifecycle on `drivers/{driverId}`:
/// - `pending_onboarding` — account created, Step 2 personal-info form not
///   yet submitted. AuthGate routes these drivers to the onboarding screen.
/// - `pending` — Step 2 submitted, awaiting sese_hub manual document audit.
///   Drivers land on Driver Home with a persistent pending banner and may
///   still register vehicles (non-blocking).
/// - `approved` — hub approved the profile (`isProfileVerified == true`).
///
/// A driver may only switch Online when BOTH `isProfileVerified == true`
/// AND `isVehicleVerified == true` (hub toggles both after document audit).
abstract final class DriverVerification {
  static const String pendingOnboarding = 'pending_onboarding';
  static const String pending = 'pending';
  static const String pendingReview = 'pending_review';
  static const String pendingHumanReview = 'pending_human_review';
  static const String approved = 'approved';
  static const String rejected = 'rejected';

  /// Canonical Fast Roadside Onboarding & Grace lifecycle statuses.
  static const String unverifiedGrace = 'unverified_grace';
  static const String underReviewGrace = 'under_review_grace';
  static const String humanReviewPending = 'human_review_pending';
  static const String rejectedAwaitingApproval = 'rejected_awaiting_approval';
  static const String verified = 'verified';

  /// Structured error code returned by `acceptTrip` / `submitBid` when a
  /// driver's grace period has expired or human approval is required.
  static const String acceptBlockedErrorCode = 'PROFILE_INCOMPLETE_ACCEPT_BLOCKED';

  static const String fieldStatus = 'verificationStatus';
  static const String fieldProfileVerified = 'isProfileVerified';
  static const String fieldVehicleVerified = 'isVehicleVerified';
  static const String fieldCanGoOnline = 'canGoOnline';

  /// Server-managed roadside onboarding & grace fields on `drivers/{driverId}`.
  static const String fieldTimezone = 'timezone';
  static const String fieldFirstOrderAcceptedAt = 'firstOrderAcceptedAt';
  static const String fieldInitialGraceExpiresAt = 'initialGraceExpiresAt';
  static const String fieldReviewGraceGranted = 'reviewGraceGranted';
  static const String fieldReviewGraceExpiresAt = 'reviewGraceExpiresAt';
  static const String fieldAiVerificationFlags = 'aiVerificationFlags';
  static const String fieldAiDetectedIssues = 'aiDetectedIssues';
  static const String fieldAiAttemptCount = 'aiAttemptCount';
  static const String fieldRejectionReason = 'rejectionReason';

  /// Firestore field holding the per-field review status map written by hub.
  /// `Map<fieldId, {status, reason}>`.
  static const String fieldReviewStatus = 'fieldReviewStatus';

  /// Overall rejection reason written by hub when profile is rejected.
  static const String fieldProfileRejectionReason = 'profileRejectionReason';

  /// Firestore field holding the human-readable sequential Member ID
  /// (e.g. "SD0001"). Assigned atomically by Cloud Functions upon verification.
  static const String sequentialId = 'sequentialId';

  /// Resubmitted profile photo verification tracking fields.
  static const String fieldIsPendingPhotoReview = 'isPendingPhotoReview';
  static const String fieldPendingPhotoUrl = 'pendingPhotoUrl';
  static const String fieldPhotoVerificationStatus = 'photoVerificationStatus';
  static const String fieldLastPhotoApprovedAt = 'lastPhotoApprovedAt';
  static const String fieldPhotoResubmittedAt = 'photoResubmittedAt';
  static const String fieldPhotoRejectionReason = 'photoRejectionReason';

  static bool hasPendingProfileEdit(Map<String, dynamic> data) {
    if (data['isPendingProfileUpdate'] == true ||
        data['hasPendingProfileUpdate'] == true ||
        data['hasPendingProfileEdit'] == true) {
      return true;
    }
    final changes = data['pendingProfileChanges'];
    if (changes is Map && changes.isNotEmpty) return true;
    final updates = data['pendingProfileUpdates'];
    if (updates is Map && updates.isNotEmpty) return true;
    return false;
  }

  /// Returns true if a driver document represents an active pending profile
  /// awaiting hub manual document audit (submitted Step 2 KYC, not
  /// `pending_onboarding`, and not already approved or rejected, or has a
  /// pending photo resubmission review or staged profile edit).
  static bool isPendingDriverKycDoc(Map<String, dynamic> data) {
    if (hasPendingProfileEdit(data)) {
      return true;
    }
    if (data[fieldIsPendingPhotoReview] == true ||
        data[fieldPhotoVerificationStatus] == 'pending_review' ||
        (data[fieldPendingPhotoUrl] != null &&
            data[fieldPendingPhotoUrl].toString().trim().isNotEmpty)) {
      return true;
    }
    if (data[fieldProfileVerified] == true || data['isVerified'] == true) {
      return false;
    }
    final status =
        (data[fieldStatus] ?? '').toString().trim().toLowerCase();
    final profileStatus =
        (data['profileStatus'] ?? '').toString().trim().toLowerCase();
    if (status == 'approved' ||
        status == 'verified' ||
        profileStatus == 'approved' ||
        profileStatus == 'verified') {
      return false;
    }
    if (status == 'rejected' ||
        status == rejectedAwaitingApproval ||
        profileStatus == 'rejected') {
      return false;
    }
    if (status == pendingOnboarding || status == unverifiedGrace) {
      return false;
    }
    if (status == 'pending' ||
        status == 'pending_review' ||
        status == 'pending_human_review' ||
        status == underReviewGrace ||
        status == humanReviewPending ||
        status == 'submitted' ||
        profileStatus == 'pending_verification' ||
        profileStatus == 'pending_human_review' ||
        data['isPendingReview'] == true) {
      return true;
    }
    return false;
  }

  /// Returns true if a driver document is still in `pending_onboarding`
  /// (account created, Step 2 KYC form not yet submitted).
  static bool isIncompleteOnboardingDoc(Map<String, dynamic> data) {
    if (isPendingDriverKycDoc(data)) return false;
    if (data[fieldProfileVerified] == true || data['isVerified'] == true) {
      return false;
    }
    final status =
        (data[fieldStatus] ?? '').toString().trim().toLowerCase();
    return status == pendingOnboarding || status == unverifiedGrace;
  }
}

/// Customer profile verification lifecycle on `users/{uid}`.
///
/// Lifecycle:
/// - `unverified` (default) — the KYC banner invites submission.
/// - `pending_review` — full KYC form submitted; awaiting sese_hub approval.
///   Submission button is disabled. A "Pending" banner is shown in-app.
/// - `verified` — hub approved; ride requests carry `isVerifiedCustomer: true`
///   and drivers see the gold [Verified Customer] badge. Sensitive fields are
///   locked (read-only) in the Profile Details screen.
/// - `rejected` — hub rejected the submission; the rejection reason stored in
///   `kycRejectionReason` is shown in-app with an "Edit & Re-submit" option.
abstract final class CustomerVerification {
  static const String unverified = 'unverified';

  /// @deprecated Use [pendingReview]. Kept for backward compat.
  static const String pending = 'pending';

  static const String pendingReview = 'pending_review';
  static const String pendingHumanReview = 'pending_human_review';
  static const String verified = 'verified';
  static const String rejected = 'rejected';

  static const String fieldStatus = 'customerVerificationStatus';
  static const String fieldIsVerified = 'isVerifiedCustomer';

  /// Firestore field holding the hub admin's rejection reason string.
  static const String fieldRejectionReason = 'kycRejectionReason';

  /// Firestore field holding the nested KYC payload map.
  static const String fieldKycData = 'kycData';

  /// Returns true when the status indicates an active pending state
  /// (including `pending_human_review` and legacy `pending`).
  static bool isPending(String status) =>
      status == pendingReview || status == pendingHumanReview || status == pending;

  /// Returns true when the user's profile is fully verified and fields
  /// should be locked against editing.
  static bool isVerified(String status) => status == verified;

  /// Returns true when submission should be prevented (pending or verified).
  static bool isSubmitBlocked(String status) =>
      isPending(status) || isVerified(status);
}
