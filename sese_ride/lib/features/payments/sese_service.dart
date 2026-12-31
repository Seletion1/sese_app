import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/sese_core.dart';
import 'package:url_launcher/url_launcher.dart';

/// Paystack key policy (do NOT hardcode keys here):
/// - Publishable keys are safe by design but are delivered server-side via
///   `initializePayment` (checkout runs on the server-issued
///   `authorizationUrl`), so no key constant lives in this app.
/// - The SECRET key lives ONLY in Cloud Functions (`PAYSTACK_SECRET_KEY`
///   via Secret Manager) and must never be embedded, logged, or committed.

/// Thrown when a payment action fails. Always carries a [userMessage] safe
/// to show in a SnackBar.
class PaymentException implements Exception {
  final String code;
  final String userMessage;

  const PaymentException(this.code, this.userMessage);

  @override
  String toString() => 'PaymentException($code): $userMessage';
}

/// One credit transaction history row (`wallets/{uid}/transactions/{txId}`).
class SeseCreditTransaction {
  final String id;
  final String type;
  final int amountKobo;
  final String currency;
  final String paymentReference;
  final String? tripId;
  final String? displayOrderId;
  final DateTime? createdAt;
  final String? role;

  const SeseCreditTransaction({
    required this.id,
    required this.type,
    required this.amountKobo,
    this.currency = 'NGN',
    this.paymentReference = '',
    this.tripId,
    this.displayOrderId,
    this.createdAt,
    this.role,
  });

  double get amountNaira => amountKobo / 100.0;

  /// Human label for the transaction type.
  String get label {
    switch (type) {
      case 'wallet_topup':
      case 'driver_credit_topup':
        return 'Sese Credits top-up';
      case 'trip_payment':
        return 'Trip payment';
      case 'trip_wallet_settlement':
        return 'Ride fare received';
      case 'trip_escrow_hold':
      case 'escrow_hold':
        return 'Trip payment hold';
      case 'trip_escrow_refund':
      case 'escrow_refund':
        return 'Trip payment refund';
      case 'platform_commission':
      case 'commission_fee':
      case 'commission':
        return 'Platform commission fee';
      case 'waiting_fee_paid':
      case 'unpaid_waiting_fee_debited':
        return 'Waiting fee';
      case 'waiting_fee_credited':
      case 'unpaid_waiting_fee_credited':
        return 'Waiting fee earned';
      case 'debt_settled_cash':
        return 'Debt settled';
      case 'referral_cashout':
      case 'referral_cash_out':
      case 'cash_out':
      case 'payout_debit':
        return 'Referral cash out';
      case 'referral_cashout_refund':
      case 'payout_refund':
        return 'Referral cash out refund';
      default:
        return type.replaceAll('_', ' ');
    }
  }

  /// Driver-facing label: fare receipts read as income on driver credits ledger.
  String displayLabel({bool driverView = false}) {
    if (driverView && type == 'trip_payment') return 'Ride fare received';
    return label;
  }

  /// Ledger direction. Every credit adds to the credit balance; debits subtract.
  /// Dynamically evaluates amounts, role context, and known debit/credit families.
  bool get isCredit {
    if (amountKobo < 0 || amountNaira < 0) return false;
    final lower = type.toLowerCase();
    if (role == 'customer' &&
        (lower == 'trip_payment' || lower == 'trip_charge')) {
      return false;
    }
    const debitTypes = {
      'platform_commission',
      'commission_fee',
      'commission',
      'recovered_debt_debit',
      'trip_charge',
      'fee',
      'debit',
      'penalty',
      'trip_escrow_hold',
      'escrow_hold',
      'waiting_fee_paid',
      'unpaid_waiting_fee_debited',
      'referral_cashout',
      'referral_cash_out',
      'cash_out',
      'payout_debit',
    };
    if (debitTypes.contains(lower)) return false;
    if (lower.endsWith('_debit') ||
        lower.endsWith('_fee') ||
        lower.endsWith('_hold')) {
      return false;
    }
    return true;
  }

  /// Signed, formatted amount for ledger rows (`+₦2,500.00` / `-₦350.00`).
  /// Guaranteed to never collide or produce double signs like `+-` or `-+`.
  String get signedAmount =>
      SeseService.formatSignedNaira(amountNaira, isCredit: isCredit);

  /// Whether this transaction is customer-facing.
  bool get isCustomerFacing {
    if (role == 'driver') return false;
    if (role == 'customer') return true;

    final lower = type.toLowerCase();
    if (lower.startsWith('driver_')) return false;

    const driverOnlyTypes = {
      'platform_commission',
      'commission_fee',
      'commission',
      'recovered_debt_debit',
      'trip_wallet_settlement',
      'waiting_fee_credited',
      'unpaid_waiting_fee_credited',
    };
    if (driverOnlyTypes.contains(lower)) return false;
    if (lower.contains('commission') && !lower.contains('customer')) return false;

    // Driver fare received stored as positive trip_payment without role tag
    if (lower == 'trip_payment' && amountKobo > 0) {
      return false;
    }

    return true;
  }

  /// Whether this transaction is driver-facing (e.g. platform commission fees,
  /// trip fare settlements, top-ups).
  bool get isDriverFacing {
    if (role == 'customer') return false;
    if (role == 'driver') return true;

    final lower = type.toLowerCase();
    if (lower.startsWith('driver_')) return true;

    // Known customer-only types
    if (lower.startsWith('customer_') ||
        lower == 'trip_escrow_hold' ||
        lower == 'escrow_hold' ||
        lower == 'trip_escrow_refund' ||
        lower == 'escrow_refund' ||
        lower == 'waiting_fee_paid' ||
        lower == 'unpaid_waiting_fee_debited' ||
        lower == 'debt_settled_cash') {
      return false;
    }

    // Customer ride payment (outgoing debit)
    if (lower == 'trip_payment' && (amountKobo < 0 || amountNaira < 0)) {
      return false;
    }

    return true;
  }

  /// Canonical Order ID for display (e.g. `DTID0001` or `RTID9999`).
  String get resolvedOrderId {
    if (displayOrderId != null && displayOrderId!.isNotEmpty) {
      return displayOrderId!;
    }
    if (tripId != null && tripId!.isNotEmpty) {
      final t = tripId!.trim();
      if (t.startsWith('DTID') || t.startsWith('RTID') || t.startsWith('SC') || t.startsWith('SD')) {
        return t;
      }
      final clean = t.replaceAll('trip_', '').replaceAll('order_', '').toUpperCase();
      if (clean.length >= 4) {
        return 'DTID${clean.substring(0, 4)}';
      }
      return 'DTID$clean';
    }
    return '';
  }

  /// Formats [createdAt] as a compact date & time string (e.g. `Nov 28, 2026 • 08:15`).
  String get formattedDateTime {
    if (createdAt == null) return '';
    final dt = createdAt!.toLocal();
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
    ];
    final m = months[dt.month - 1];
    final day = dt.day;
    final year = dt.year;
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$m $day, $year • $hh:$mm';
  }

  /// Formatted compact single-line subtitle for credit ledger rows.
  ///
  /// For commission / trip fee deductions: `Nov 28, 2026 • 08:15 • DTID0001`
  /// For credit top-ups: `Nov 28, 2026 • 08:15` (date & time ONLY — raw refs omitted).
  String get formattedSubtitle {
    final dateTime = formattedDateTime;
    final lower = type.toLowerCase();
    final isTopUp = lower == 'wallet_topup' ||
        lower == 'driver_credit_topup' ||
        lower == 'credit_topup' ||
        lower == 'topup' ||
        (amountKobo > 0 && paymentReference.isNotEmpty && (tripId == null || tripId!.isEmpty));

    if (isTopUp) {
      return dateTime;
    }

    final orderId = resolvedOrderId;
    if (dateTime.isNotEmpty && orderId.isNotEmpty) {
      return '$dateTime • $orderId';
    } else if (dateTime.isNotEmpty) {
      return dateTime;
    } else if (orderId.isNotEmpty) {
      return orderId;
    }
    return '';
  }

  factory SeseCreditTransaction.fromMap(String id, Map<String, dynamic> map) {
    DateTime? when;
    final raw = map['createdAt'];
    try {
      if (raw != null) when = (raw as dynamic).toDate() as DateTime?;
    } catch (_) {
      if (raw is String) when = DateTime.tryParse(raw);
    }
    int kobo = 0;
    if (map['amountKobo'] is num) {
      kobo = (map['amountKobo'] as num).toInt();
    } else if (map['amount'] is num) {
      // Legacy naira-denominated entries.
      kobo = ((map['amount'] as num).toDouble() * 100).round();
    }
    final rawRole = map['role'] ?? map['userRole'] ?? map['actorRole'];
    final roleStr = rawRole?.toString().toLowerCase();

    final rawTripId = map['tripId'] ?? map['trip_id'] ?? map['orderId'] ?? map['order_id'];
    final tripIdStr = rawTripId?.toString().trim();

    final rawDisplayId = map['displayOrderId'] ??
        map['display_order_id'] ??
        map['orderCode'] ??
        map['order_code'] ??
        map['displayId'] ??
        map['display_id'];
    final displayIdStr = rawDisplayId?.toString().trim();

    return SeseCreditTransaction(
      id: id,
      type: (map['type'] ?? 'driver_credit_topup').toString(),
      amountKobo: kobo,
      currency: (map['currency'] ?? 'NGN').toString(),
      paymentReference: (map['paymentReference'] ?? '').toString(),
      tripId: (tripIdStr != null && tripIdStr.isNotEmpty) ? tripIdStr : null,
      displayOrderId: (displayIdStr != null && displayIdStr.isNotEmpty) ? displayIdStr : null,
      createdAt: when,
      role: roleStr,
    );
  }
}

/// Backward compatibility typedef
typedef WalletTransaction = SeseCreditTransaction;

/// Result of `initializePayment`: hosted checkout URL + our reference.
class PaymentAuthorization {
  final String authorizationUrl;
  final String accessCode;
  final String reference;
  final String gateway;

  const PaymentAuthorization({
    required this.authorizationUrl,
    required this.accessCode,
    required this.reference,
    this.gateway = 'paystack',
  });
}

/// Transport seam for the payment callables (unit-testable without Firebase).
abstract class PaymentsBackend {
  Future<Map<String, dynamic>> callInitializePayment(
      Map<String, dynamic> data);
  Future<Map<String, dynamic>> callVerifyPayment(String reference);
}

class _FunctionsPaymentsBackend implements PaymentsBackend {
  FirebaseFunctions get _fn => FirebaseFunctions.instance;

  @override
  Future<Map<String, dynamic>> callInitializePayment(
      Map<String, dynamic> data) async {
    final result = await _fn.httpsCallable('initializePayment', options: HttpsCallableOptions(timeout: const Duration(seconds: 15))).call(data);
    return Map<String, dynamic>.from(result.data as Map);
  }

  @override
  Future<Map<String, dynamic>> callVerifyPayment(String reference) async {
    final result = await _fn
        .httpsCallable('verifyPayment', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
        .call({'reference': reference});
    return Map<String, dynamic>.from(result.data as Map);
  }
}

/// Platform service and credit operations: Paystack payment initialization,
/// driver Sese Credits top-up, live credit balance, and transaction history.
///
/// Credit unit is **kobo** (integer-exact, Paystack-native). All
/// money and credit movement happens server-side; the client only opens Paystack's
/// hosted checkout and asks the backend to verify.
class SeseService {
  /// Minimum direct trip payment in naira (mirrors backend floor of ₦100).
  static const double minTripPaymentNaira = 100.0;

  /// Maximum direct trip payment in naira (mirrors backend ceiling of ₦500,000).
  static const double maxTripPaymentNaira = 500000.0;

  /// Default minimum top-up fallback (overridden live by `system_configs/financials`).
  static const double minTopUpNaira = 1300.0;

  /// Default maximum top-up fallback (overridden live by `system_configs/financials`).
  static const double maxTopUpNaira = 20000.0;

  final FirebaseFirestore? _firestore;
  final PaymentsBackend? _backend;

  SeseService({this._firestore, this._backend});

  FirebaseFirestore? get _db {
    try {
      return _firestore ?? FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  PaymentsBackend get _ops => _backend ?? _FunctionsPaymentsBackend();

  /// Sese Credits balance stream in kobo.
  Stream<int> creditBalanceKoboStream(String uid, {String? role}) =>
      walletBalanceKoboStream(uid, role: role);

  /// Sese Credits transaction history stream.
  Stream<List<SeseCreditTransaction>> creditHistoryStream(String uid, {String? role}) =>
      walletHistoryStream(uid, role: role);

  /// Whether the driver has sufficient Sese Credits to accept/dispatch trips.
  Future<bool> hasSufficientCredits(String driverId) =>
      hasSufficientDriverBalance(driverId);

  /// Live operational credit balance (`seseCredits`) in kobo with instant local cache fallback.
  Stream<int> walletBalanceKoboStream(String uid, {String? role}) {
    final cacheKey = role != null
        ? 'wallet_balance_kobo_${uid}_$role'
        : 'wallet_balance_kobo_$uid';
    final cachedBal = LocalCacheService.instance.getInt(cacheKey) ?? 0;
    final db = _db;
    if (db == null || uid.isEmpty) return Stream.value(cachedBal);
    return db
        .collection('wallets')
        .doc(uid)
        .snapshots()
        .map((doc) {
          final data = doc.data();
          num? balKobo;
          if (data?['seseCredits'] is num) {
            balKobo = (data!['seseCredits'] as num) * 100;
          }
          final bal = (balKobo ?? cachedBal).round();
          LocalCacheService.instance.setInt(cacheKey, bal);
          return bal;
        })
        .handleError((Object _) => cachedBal);
  }

  /// On-demand live operational credit balance (`seseCredits`) fetch in kobo.
  Future<int> fetchWalletBalanceKobo(String uid, {String? role}) async {
    final cacheKey = role != null
        ? 'wallet_balance_kobo_${uid}_$role'
        : 'wallet_balance_kobo_$uid';
    final cachedBal = LocalCacheService.instance.getInt(cacheKey) ?? 0;
    final db = _db;
    if (db == null || uid.isEmpty) return cachedBal;
    try {
      final doc = await db.collection('wallets').doc(uid).get();
      final data = doc.data();
      if (data == null) return cachedBal;
      num? balKobo;
      if (data['seseCredits'] is num) {
        balKobo = (data['seseCredits'] as num) * 100;
      }
      final bal = (balKobo ?? cachedBal).round();
      LocalCacheService.instance.setInt(cacheKey, bal);
      return bal;
    } catch (_) {
      return cachedBal;
    }
  }

  /// Checks whether [driverId] holds at least the minimum wallet balance
  /// threshold configured in the Hub (defaulting to ₦1.00 if unconfigured).
  ///
  /// Returns `true` if the driver has `referralBalance > 0` (even when
  /// `seseCredits < 0`) OR `seseCredits >= min threshold`.
  Future<bool> hasSufficientDriverBalance(
    String driverId, {
    double? overrideMinNaira,
  }) async {
    if (driverId.isEmpty) return true;
    final config = await const FinancialConfigService().getConfig();
    final minNaira = overrideMinNaira ?? config.minWalletBalanceToOnline;
    final db = _db;
    if (db != null) {
      try {
        final results = await Future.wait([
          db.collection('wallets').doc(driverId).get(),
          db.collection('users').doc(driverId).get(),
        ]);
        final wData = results[0].data() ?? const <String, dynamic>{};
        final uData = results[1].data() ?? const <String, dynamic>{};
        final referralBonus = (wData['referralBalance'] is num)
            ? (wData['referralBalance'] as num).toDouble()
            : (uData['referralBalance'] is num)
                ? (uData['referralBalance'] as num).toDouble()
                : 0.0;
        if (referralBonus > 0) return true;
        final credits = (wData['seseCredits'] is num)
            ? (wData['seseCredits'] as num).toDouble()
            : 0.0;
        return credits >= minNaira;
      } catch (_) {}
    }
    final balKobo = await fetchWalletBalanceKobo(driverId);
    return (balKobo / 100.0) >= minNaira;
  }

  /// Credit and transaction history, newest first. Filterable by [role]:
  /// - `'customer'`: returns customer-facing records (ride payments, refunds).
  /// - `'driver'`: returns driver-facing records (fare receipts, platform commissions, top-ups).
  /// - `null`: returns all transactions without role filtering.
  Stream<List<WalletTransaction>> walletHistoryStream(
    String uid, {
    int limit = 20,
    String? role,
  }) {
    final db = _db;
    if (db == null || uid.isEmpty) {
      return Stream.value(const <WalletTransaction>[]);
    }
    final fetchLimit = role != null ? limit * 3 : limit;
    return db
        .collection('wallets')
        .doc(uid)
        .collection('transactions')
        .orderBy('createdAt', descending: true)
        .limit(fetchLimit)
        .snapshots()
        .map((snap) {
          final all = snap.docs
              .map((d) => WalletTransaction.fromMap(d.id, d.data()))
              .toList();
          if (role == 'customer') {
            return all
                .where((t) =>
                    t.isCustomerFacing &&
                    t.role != 'driver' &&
                    t.role != 'hub')
                .take(limit)
                .toList();
          } else if (role == 'driver') {
            return all
                .where((t) =>
                    t.isDriverFacing &&
                    t.role != 'customer' &&
                    t.role != 'hub')
                .take(limit)
                .toList();
          }
          return all.take(limit).toList();
        })
        .handleError((Object _) => const <WalletTransaction>[]);
  }

  /// Initializes a hosted payment for driver credits or per-trip direct checkout
  /// via [gateway] ('paystack' or 'opay').
  /// Throws [PaymentException] on validation or backend failure.
  Future<PaymentAuthorization> initializePayment({
    required double amountNaira,
    required String email,
    String purpose = 'driver_credit',
    String? tripId,
    String gateway = 'paystack',
  }) async {
    if (purpose == 'trip_payment') {
      if (amountNaira < minTripPaymentNaira) {
        throw const PaymentException(
            'amount-too-small', 'Minimum payment amount is ₦100.');
      }
      if (amountNaira > maxTripPaymentNaira) {
        throw const PaymentException(
            'amount-too-large', 'Maximum trip payment is ₦500,000.');
      }
    } else {
      final finConfig = await const FinancialConfigService().getConfig();
      if (amountNaira < finConfig.minTopUpAmount) {
        throw PaymentException(
          'amount-too-small',
          'Minimum top-up is ${formatNaira(finConfig.minTopUpAmount)}.',
        );
      }
      if (amountNaira > finConfig.maxTopUpAmount) {
        throw PaymentException(
          'amount-too-large',
          'Maximum top-up is ${formatNaira(finConfig.maxTopUpAmount)} per transaction.',
        );
      }
    }
    final amountKobo = (amountNaira * 100).round();
    try {
      final data = await _ops.callInitializePayment({
        'amountKobo': amountKobo,
        'purpose': purpose,
        'email': email,
        'gateway': gateway,
        if (tripId != null && tripId.isNotEmpty) 'tripId': tripId,
      });
      final url = (data['authorizationUrl'] ?? '').toString();
      final reference = (data['reference'] ?? '').toString();
      final resolvedGateway = (data['gateway'] ?? gateway).toString();
      if (url.isEmpty || reference.isEmpty) {
        throw const PaymentException('invalid-response',
            'Payment server did not return a checkout page.');
      }
      return PaymentAuthorization(
        authorizationUrl: url,
        accessCode: (data['accessCode'] ?? '').toString(),
        reference: reference,
        gateway: resolvedGateway,
      );
    } on FirebaseFunctionsException catch (e) {
      debugPrint('PaymentService.initialize ${e.code}: ${e.message}');
      throw PaymentException(e.code, _mapError(e.code, e.message));
    } catch (e) {
      debugPrint('PaymentService.initialize error: $e');
      if (e is PaymentException) rethrow;
      throw const PaymentException('network-error',
          'Could not reach the payment server. Check your connection.');
    }
  }

  /// Starts driver Sese Credits top-up via Paystack or OPay Checkout.
  Future<PaymentAuthorization> initializeTopUp({
    required double amountNaira,
    required String email,
    String? purpose,
    String? tripId,
    String gateway = 'paystack',
  }) =>
      initializePayment(
        amountNaira: amountNaira,
        email: email,
        purpose: purpose ?? 'driver_credit',
        tripId: tripId,
        gateway: gateway,
      );

  /// Verifies a payment after the user pays on the checkout page.
  /// Returns true when the payment was settled by this call (or previously by webhook).
  Future<bool> verifyPayment(String reference) async {
    try {
      final data = await _ops.callVerifyPayment(reference);
      return data['settled'] == true;
    } on FirebaseFunctionsException catch (e) {
      debugPrint('PaymentService.verify ${e.code}: ${e.message}');
      throw PaymentException(e.code, _mapError(e.code, e.message));
    } catch (e) {
      debugPrint('PaymentService.verify error: $e');
      if (e is PaymentException) rethrow;
      throw const PaymentException('network-error',
          'Could not verify the payment. Try again.');
    }
  }

  /// Verifies Sese Credits top-up.
  Future<bool> verifyTopUp(String reference) => verifyPayment(reference);

  /// Streams `payment_intents/{reference}` status live so checkout/top-up UIs
  /// update immediately when webhooks settle, even if WebView/Custom Tabs
  /// doesn't redirect cleanly on Huawei/EMUI devices.
  Stream<String?> streamPaymentIntentStatus(String reference) {
    final firestore = _db;
    if (reference.trim().isEmpty ||
        firestore == null ||
        Firebase.apps.isEmpty) {
      return const Stream<String?>.empty();
    }
    return firestore
        .collection('payment_intents')
        .doc(reference.trim())
        .snapshots()
        .map((snap) => snap.data()?['status']?.toString());
  }

  /// Opens the hosted checkout with Huawei/EMUI & Android 11+ resilient modes:
  ///   - Non-HTTP schemes (`opay://`, `intent://`, `tel:`) skip `inAppBrowserView`
  ///     and launch directly in `externalApplication` / `platformDefault`.
  ///   - HTTP/HTTPS tries `inAppBrowserView`, `externalApplication`,
  ///     `externalNonBrowserApplication`, then `platformDefault`.
  Future<bool> launchCheckout(String authorizationUrl) async {
    final raw = authorizationUrl.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasScheme) {
      debugPrint('SeseService.launchCheckout: malformed url');
      return false;
    }
    debugPrint(
        'SeseService.launchCheckout: opening ${uri.host} (scheme ${uri.scheme})');

    final scheme = uri.scheme.toLowerCase();
    final isWebScheme = scheme == 'http' || scheme == 'https';

    if (scheme == 'intent') {
      try {
        final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
        if (ok) return true;
      } catch (e) {
        debugPrint('SeseService.launchCheckout intent launch error: $e');
      }
      // Extract explicit scheme (e.g. `scheme=opay`) and try direct app deep-link
      final schemeMatch = RegExp(r'scheme=([a-zA-Z0-9+.-]+)').firstMatch(raw);
      if (schemeMatch != null) {
        final targetScheme = schemeMatch.group(1)!;
        final bodyPart = raw.substring('intent://'.length).split('#Intent').first;
        final appUri = Uri.tryParse('$targetScheme://$bodyPart');
        if (appUri != null) {
          try {
            final ok = await launchUrl(appUri, mode: LaunchMode.externalApplication);
            if (ok) return true;
          } catch (_) {}
        }
      }
      final fallbackMatch =
          RegExp(r'S\.browser_fallback_url=([^;]+)').firstMatch(raw);
      if (fallbackMatch != null) {
        return launchCheckout(Uri.decodeComponent(fallbackMatch.group(1)!));
      }
      return false;
    }

    if (isWebScheme) {
      // Attempt 1: In-App Browser View / Chrome Custom Tabs / SFSafariViewController.
      try {
        final ok = await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
        debugPrint('SeseService.launchCheckout inAppBrowserView: $ok');
        if (ok) return true;
      } catch (e) {
        debugPrint('SeseService.launchCheckout inAppBrowserView error: $e');
      }
    }

    // Attempt 2: External Application (standard system browser or native app)
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      debugPrint('SeseService.launchCheckout externalApplication: $ok');
      if (ok) return true;
    } catch (e) {
      debugPrint('SeseService.launchCheckout externalApplication error: $e');
    }

    // Attempt 3: External Non-Browser Application (banking/payment apps)
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalNonBrowserApplication);
      debugPrint('SeseService.launchCheckout externalNonBrowserApplication: $ok');
      if (ok) return true;
    } catch (e) {
      debugPrint('SeseService.launchCheckout externalNonBrowserApplication error: $e');
    }

    // Attempt 4: Platform Default
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.platformDefault);
      debugPrint('SeseService.launchCheckout platformDefault: $ok');
      return ok;
    } catch (e) {
      debugPrint('SeseService.launchCheckout platformDefault error: $e');
      return false;
    }
  }

  static String formatNaira(double amount) {
    final absAmount = amount.abs();
    final parts = absAmount.toStringAsFixed(2).split('.');
    final digits = parts[0].split('').reversed.toList();
    final out = <String>[];
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && i % 3 == 0) out.add(',');
      out.add(digits[i]);
    }
    final formatted = '₦${out.reversed.join()}.${parts[1]}';
    return amount < 0 ? '-$formatted' : formatted;
  }

  /// Formats a signed naira amount (`+₦X.XX` or `-₦X.XX`) cleanly.
  /// Eliminates colliding signs (`+-` or `-+`) by formatting the absolute value
  /// and prepending a single explicit sign according to [isCredit] or the sign of [amount].
  static String formatSignedNaira(double amount, {bool? isCredit}) {
    final credit = isCredit ?? (amount >= 0);
    final absFormatted = formatNaira(amount.abs());
    return '${credit ? '+' : '-'}$absFormatted';
  }

  static String _mapError(String code, String? message) {
    // The backend has no usable secret (revoked key or nothing
    // configured): tell the user what is actually wrong instead of
    // "Invalid key". Matches both gateway's own rejection and the
    // backend's NOT_CONFIGURED fail-fast codes.
    final rawMsg = (message ?? '').trim();
    final msg = rawMsg.toLowerCase();
    if (msg.contains('invalid key') ||
        msg.contains('paystack_not_configured')) {
      return 'Online payment is not set up yet. Please top up via bank '
          'transfer or contact support.';
    }
    if (msg.contains('opay_not_configured')) {
      return 'OPay Checkout is not set up yet. Please select Paystack or contact support.';
    }
    if (msg.contains('gateway_not_supported') || msg.contains('unsupported gateway')) {
      return 'The selected payment gateway is not supported.';
    }
    // OPay API authentication / parameter errors — guide the admin or user cleanly
    // rather than showing a raw OPay error code to the driver.
    if (msg.contains('02001') || msg.contains('http message not readable')) {
      return 'OPay parameter error. Please try Paystack or contact support.';
    }
    if (msg.contains('opay error') &&
        (msg.contains('02003') ||
            msg.contains('02004') ||
            msg.contains('signature') ||
            msg.contains('merchant') ||
            msg.contains('unauthorized') ||
            msg.contains('authentication'))) {
      return 'OPay credentials are invalid or not configured correctly. '
          'Please contact support or use Paystack instead.';
    }
    switch (code) {
      case 'unauthenticated':
        return 'Your session has expired. Please sign in again.';
      case 'unavailable':
        // Backend surfaces OPay API network failures with 'unavailable' + a
        // human-readable message; prefer that over the generic fallback.
        return rawMsg.isNotEmpty && !msg.contains('unavailable')
            ? rawMsg
            : 'Could not reach the payment server. Check your connection and try again.';
      case 'invalid-argument':
        return rawMsg.isNotEmpty ? rawMsg : 'Invalid payment details.';
      case 'not-found':
        return 'Payment not found. Start a new top-up.';
      case 'failed-precondition':
        // OPay API rejection errors are surfaced as failed-precondition with
        // a message like "OPay error (XXXXX): some description". Show the
        // message directly so the driver/admin can act on it.
        return rawMsg.isNotEmpty ? rawMsg : 'This payment can no longer be completed.';
      case 'resource-exhausted':
        return rawMsg.isNotEmpty
            ? rawMsg
            : 'Top-up limit reached. Please try again later.';
      case 'permission-denied':
        return 'This payment belongs to a different account.';
      case 'internal':
      default:
        if (rawMsg.isNotEmpty && !msg.contains('internal')) {
          return rawMsg;
        }
        return 'Could not initialize payment. Please check your network or try again.';
    }
  }
}

/// Backward compatibility alias for SeseService.
typedef PaymentService = SeseService;
typedef SeseCreditService = SeseService;
