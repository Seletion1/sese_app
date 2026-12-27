import 'dart:async';

/// Centralized, zero-leak error & internal-status sanitizer for `sese_ride`
/// and `sese_hub`.
///
/// Guarantees users NEVER see raw exception strings, stack traces,
/// `FirebaseException` / `FirebaseFunctionsException` codes, Firestore paths,
/// Cloud Function names, internal enum/field names (`pending_human_review`,
/// `kycRejectionReason`, `RIDE_CANCELLED:`, etc.), Paystack raw JSON, HTTP
/// status dumps, or internal UIDs.
class FriendlyErrorMapper {
  FriendlyErrorMapper._();

  static const Duration callableTimeout = Duration(seconds: 15);
  static const Duration uploadTimeout = Duration(seconds: 30);

  static const String networkMessage =
      'Connection is slow or unavailable. Please check your internet and try again.';
  static const String sessionExpiredMessage =
      'Your session expired. Please sign in again.';
  static const String permissionDeniedMessage =
      'You don\'t have permission to perform this action.';
  static const String notFoundMessage =
      'This item is no longer available.';
  static const String rateLimitedMessage =
      'Too many attempts. Please wait a moment and try again.';
  static const String genericMessage =
      'Something went wrong on our side. Please try again in a moment.';

  static final RegExp _internalLeakPattern = RegExp(
    r'(cloud_firestore|firebase_auth|firebase_functions|firebase_storage|'
    r'FirebaseException|FirebaseFunctionsException|PlatformException|'
    r'SocketException|ClientException|HttpException|FormatException|'
    r'StackTrace|#0\s+|package:|dart:|https?://|cloudfunctions\.net|'
    r'paystack\.co|users/|trips/|drivers/|sos_alerts/|family_links/|'
    r'driver_verifications/|admin_applications/|system_config/|'
    r'kycRejectionReason|pending_human_review|pending_review|'
    r'status\s*code\s*\d{3}|HTTP\s*\d{3}|PERMISSION_DENIED|'
    r'UNAUTHENTICATED|INTERNAL|DEADLINE_EXCEEDED|UNAVAILABLE|'
    r'RESOURCE_EXHAUSTED|FAILED_PRECONDITION|INVALID_ARGUMENT|'
    r'\{".*":|"status"\s*:)',
    caseSensitive: false,
  );

  static final RegExp _domainCodePrefix = RegExp(
    r'^\s*([A-Z][A-Z0-9_]{2,})\s*[:|]\s*',
  );

  /// Wraps any Future with a strict timeout that throws [TimeoutException].
  static Future<T> withTimeout<T>(
    Future<T> future, {
    Duration timeout = callableTimeout,
  }) {
    return future.timeout(timeout);
  }

  /// Returns true when the error is caused by connectivity loss or request timeout.
  static bool isNetworkOrTimeout(Object? error) {
    if (error == null) return false;
    if (error is TimeoutException) return true;
    final raw = error.toString().toLowerCase();
    return raw.contains('timeout') ||
        raw.contains('timed out') ||
        raw.contains('deadline-exceeded') ||
        raw.contains('deadline_exceeded') ||
        raw.contains('socketexception') ||
        raw.contains('failed host lookup') ||
        raw.contains('network is unreachable') ||
        raw.contains('network-request-failed') ||
        raw.contains('no internet') ||
        raw.contains('unavailable') ||
        raw.contains('connection closed') ||
        raw.contains('connection reset');
  }

  /// Maps internal KYC / verification status tokens to clean human labels.
  static String formatVerificationStatus(String? rawStatus) {
    final normalized = (rawStatus ?? '').trim().toLowerCase();
    switch (normalized) {
      case 'approved':
      case 'verified':
        return 'Verified';
      case 'pending_human_review':
      case 'pending_review':
      case 'pending':
      case 'under_review':
        return 'Under Review';
      case 'rejected':
      case 'declined':
        return 'Action Needed';
      case 'expired':
        return 'Document Expired';
      case 'not_started':
      case '':
        return 'Not Submitted';
      default:
        return 'Under Review';
    }
  }

  /// Maps any thrown error object to a clean, human-friendly message with zero
  /// internal infrastructure leakage.
  static String format(Object? error, {String? fallback}) {
    final defaultMsg = fallback ?? genericMessage;
    if (error == null) return defaultMsg;
    if (error is TimeoutException) return networkMessage;

    final raw = error.toString().trim();
    if (raw.isEmpty) return defaultMsg;
    final lower = raw.toLowerCase();

    // 1. SeseRide domain-specific errors & statuses
    final domainMapped = _mapDomainError(raw, lower);
    if (domainMapped != null) return domainMapped;

    // 2. Network / timeout / offline
    if (isNetworkOrTimeout(error)) {
      return networkMessage;
    }

    // 3. Auth / session
    if (lower.contains('unauthenticated') ||
        lower.contains('requires-recent-login') ||
        lower.contains('user-token-expired') ||
        lower.contains('id-token-expired') ||
        lower.contains('session expired')) {
      return sessionExpiredMessage;
    }
    if (lower.contains('wrong-password') ||
        lower.contains('invalid-credential') ||
        lower.contains('invalid-login-credentials')) {
      return 'Incorrect email or password. Please check and try again.';
    }
    if (lower.contains('user-not-found')) {
      return 'No account was found with those details.';
    }
    if (lower.contains('email-already-in-use')) {
      return 'An account with this email already exists.';
    }
    if (lower.contains('weak-password')) {
      return 'Please choose a stronger password (at least 6 characters).';
    }
    if (lower.contains('invalid-email')) {
      return 'Please enter a valid email address.';
    }

    // 4. Permissions
    if (lower.contains('permission-denied') ||
        lower.contains('permission_denied') ||
        lower.contains('missing or insufficient permissions') ||
        lower.contains('unauthorized') ||
        lower.contains('forbidden')) {
      return permissionDeniedMessage;
    }

    // 5. Rate limiting
    if (lower.contains('too-many-requests') ||
        lower.contains('resource-exhausted') ||
        lower.contains('rate_limited') ||
        lower.contains('too many attempts')) {
      return rateLimitedMessage;
    }

    // 6. Not found
    if (lower.contains('not-found') || lower.contains('not_found')) {
      return notFoundMessage;
    }

    // 7. Clean harmless wrappers and reject any text containing internal leaks
    final cleaned = raw
        .replaceFirst(RegExp(r'^Exception:\s*', caseSensitive: false), '')
        .replaceFirst(RegExp(r'^\[[^\]]+\]\s*'), '')
        .replaceFirst(_domainCodePrefix, '')
        .trim();

    if (cleaned.isEmpty ||
        cleaned.length > 220 ||
        cleaned.contains('\n') ||
        _internalLeakPattern.hasMatch(cleaned)) {
      return defaultMsg;
    }

    return cleaned;
  }

  static String? _mapDomainError(String raw, String lower) {
    if (raw.contains('RIDE_CANCELLED') || raw.contains('TRIP_CANCELLED')) {
      return 'This trip has been cancelled.';
    }
    if (raw.contains('TRIP_ALREADY_ACCEPTED') || raw.contains('RIDE_TAKEN')) {
      return 'This trip has already been accepted by another driver.';
    }
    if (raw.contains('DRIVER_NOT_VERIFIED') || raw.contains('DRIVER_NOT_READY')) {
      return 'Your driver profile must be verified before going online.';
    }
    if (lower.contains('pending_human_review') || lower.contains('pending_review')) {
      return 'Your verification is currently under review. We\'ll notify you once completed.';
    }
    if (lower.contains('kycrejectionreason') || lower.contains('kyc_rejected')) {
      return 'Your verification needs an update. Please review the highlighted fields and resubmit.';
    }
    if (lower.contains('location services are disabled') ||
        lower.contains('location permission')) {
      return 'Location access is unavailable. Please enable GPS permissions in your device settings.';
    }
    if (raw.contains('PAYMENT_PENDING') || raw.contains('PAYMENT_FAILED')) {
      return 'Payment could not be completed. Please try again.';
    }
    if (raw.contains('INSUFFICIENT_BALANCE') || raw.contains('INSUFFICIENT_FUNDS')) {
      return 'Insufficient balance to complete this transaction.';
    }
    if (raw.contains('FAMILY_LINK_EXISTS')) {
      return 'This family member is already linked to your profile.';
    }
    if (raw.contains('SOS_COOLDOWN')) {
      return 'An SOS alert was just sent. Please wait a moment before sending another.';
    }
    return null;
  }
}
