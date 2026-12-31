import 'package:cloud_firestore/cloud_firestore.dart';

/// Dynamic financial thresholds stored at `system_configs/financials`.
///
/// All values are editable in sese_hub without an app release. Clients and Cloud
/// Functions fall back to these compiled defaults when the document is missing/unreadable.
///
/// Configures platform driver credit requirements and referral commissions.
/// SESE operates with zero stored-value customer wallets, zero withdrawals,
/// and zero transfers.
class FinancialConfig {
  /// Minimum dispatch credit balance required for a driver to go ONLINE
  /// and receive dispatches. Default ₦0.00 (Hub-configurable; below 0 blocks dispatch).
  final double minWalletBalanceToOnline;

  /// Alias for non-financial credit terminology.
  double get minCreditUnitsToOnline => minWalletBalanceToOnline;

  /// Minimum driver Sese Credits purchase amount. Default ₦1,300.00.
  final double minTopUpAmount;

  /// Maximum driver Sese Credits purchase amount per top-up. Default ₦20,000.00.
  final double maxTopUpAmount;

  /// Maximum number of top-ups allowed per user/driver per calendar day. Default 3.
  final int maxDailyTopUps;

  /// Minimum spacing interval in minutes between consecutive top-ups. Default 60 (1 hour).
  final int topUpCooldownMinutes;

  /// Whether daily top-up count and cooldown spacing limits are enforced. Default true.
  final bool enforceTopUpFrequencyLimits;

  /// Standard referrers (customers & drivers) commission. Default 0.01 (1%).
  final double userReferralCommissionRate;

  /// Staff / agent / admin referrers commission. Default 0.02 (2%).
  final double agentReferralCommissionRate;

  /// Standard referral eligibility window in days. Default 365.
  final int standardReferralDurationDays;

  /// Agent referral eligibility window in days. Default 547 (~1.5 years).
  final int agentReferralDurationDays;

  /// Minimum referral cash-out threshold. Default ₦5,000.00.
  final double minReferralCashOutNaira;

  /// Maximum daily referral cash-out limit. Default ₦20,000.00.
  final double maxDailyReferralCashOutNaira;

  /// First-time direct signup welcome bonus for Drivers (NGN base, non-withdrawable Sese Credits). Default ₦1,000.
  final double welcomeBonusDriver;

  /// First-time direct signup welcome bonus for Customers (NGN base, non-withdrawable Sese Credits). Default ₦500.
  final double welcomeBonusCustomer;

  /// Instant referral bonus credited to the Referrer (NGN base, non-withdrawable Sese Credits). Default ₦500.
  final double referralInstantBonusReferrer;

  /// Instant referral bonus credited to the referred Customer (NGN base, non-withdrawable Sese Credits). Default ₦500.
  final double referralInstantBonusCustomer;

  /// Instant referral bonus credited to the referred Driver (NGN base, non-withdrawable Sese Credits). Default ₦500.
  final double referralInstantBonusDriver;

  /// When true (default), a referred driver receives `referralInstantBonusDriver`
  /// instead of stacking with `welcomeBonusDriver`.
  final bool referralBonusReplacesWelcome;

  /// Percentage (0–100) of driver trip commission deducted from
  /// `Referral / Bonus Balance` (default 50%). The remainder (`100 - P`) is
  /// deducted from `Sese Credits`.
  final double bonusReferralCommissionSplitPercent;

  /// Computed percentage (0–100) of driver trip commission deducted from
  /// `Sese Credits` (`100 - bonusReferralCommissionSplitPercent`, default 50%).
  double get seseCreditCommissionSplitPercent =>
      (100.0 - bonusReferralCommissionSplitPercent).clamp(0.0, 100.0).toDouble();

  const FinancialConfig({
    this.minWalletBalanceToOnline = 0.0,
    this.minTopUpAmount = 1300.0,
    this.maxTopUpAmount = 20000.0,
    this.maxDailyTopUps = 3,
    this.topUpCooldownMinutes = 60,
    this.enforceTopUpFrequencyLimits = true,
    this.userReferralCommissionRate = 0.01,
    this.agentReferralCommissionRate = 0.02,
    this.standardReferralDurationDays = 365,
    this.agentReferralDurationDays = 547,
    this.minReferralCashOutNaira = 5000.0,
    this.maxDailyReferralCashOutNaira = 20000.0,
    this.welcomeBonusDriver = 1000.0,
    this.welcomeBonusCustomer = 500.0,
    this.referralInstantBonusReferrer = 500.0,
    this.referralInstantBonusCustomer = 500.0,
    this.referralInstantBonusDriver = 500.0,
    this.referralBonusReplacesWelcome = true,
    this.bonusReferralCommissionSplitPercent = 50.0,
  });

  factory FinancialConfig.fromMap(Map<String, dynamic>? map) {
    map ??= const {};
    double d(String k, double fb) =>
        (map![k] is num) ? (map[k] as num).toDouble() : fb;
    int i(String k, int fb) =>
        (map![k] is num) ? (map[k] as num).toInt() : fb;
    bool b(String k, bool fb) =>
        (map![k] is bool) ? (map[k] as bool) : fb;
    final minTopUp = d('minTopUpAmount', 1300.0).clamp(100.0, 1000000.0).toDouble();
    final rawMaxTopUp = d('maxTopUpAmount', 20000.0);
    final maxTopUp = rawMaxTopUp < minTopUp ? minTopUp : rawMaxTopUp;
    return FinancialConfig(
      minWalletBalanceToOnline: (map['minCreditUnitsToOnline'] is num)
          ? (map['minCreditUnitsToOnline'] as num).toDouble()
          : d('minWalletBalanceToOnline', 0.0),
      minTopUpAmount: minTopUp,
      maxTopUpAmount: maxTopUp,
      maxDailyTopUps: i('maxDailyTopUps', 3).clamp(0, 100),
      topUpCooldownMinutes: i('topUpCooldownMinutes', 60).clamp(0, 1440),
      enforceTopUpFrequencyLimits: b('enforceTopUpFrequencyLimits', true),
      userReferralCommissionRate: d('userReferralCommissionRate', 0.01),
      agentReferralCommissionRate: d('agentReferralCommissionRate', 0.02),
      standardReferralDurationDays: i('standardReferralDurationDays', 365),
      agentReferralDurationDays: i('agentReferralDurationDays', 547),
      minReferralCashOutNaira: d('minReferralCashOutNaira', 5000.0),
      maxDailyReferralCashOutNaira: d('maxDailyReferralCashOutNaira', 20000.0),
      welcomeBonusDriver:
          d('welcomeBonusDriver', 1000.0).clamp(0.0, 1000000.0).toDouble(),
      welcomeBonusCustomer:
          d('welcomeBonusCustomer', 500.0).clamp(0.0, 1000000.0).toDouble(),
      referralInstantBonusReferrer: d('referralInstantBonusReferrer', 500.0)
          .clamp(0.0, 1000000.0)
          .toDouble(),
      referralInstantBonusCustomer: d('referralInstantBonusCustomer', 500.0)
          .clamp(0.0, 1000000.0)
          .toDouble(),
      referralInstantBonusDriver: d('referralInstantBonusDriver', 500.0)
          .clamp(0.0, 1000000.0)
          .toDouble(),
      referralBonusReplacesWelcome: b('referralBonusReplacesWelcome', true),
      bonusReferralCommissionSplitPercent:
          d('bonusReferralCommissionSplitPercent', 50.0)
              .clamp(0.0, 100.0)
              .toDouble(),
    );
  }

  Map<String, dynamic> toMap() => {
        'minCreditUnitsToOnline': minWalletBalanceToOnline,
        'minWalletBalanceToOnline': minWalletBalanceToOnline,
        'minTopUpAmount': minTopUpAmount,
        'maxTopUpAmount': maxTopUpAmount,
        'maxDailyTopUps': maxDailyTopUps,
        'topUpCooldownMinutes': topUpCooldownMinutes,
        'enforceTopUpFrequencyLimits': enforceTopUpFrequencyLimits,
        'userReferralCommissionRate': userReferralCommissionRate,
        'agentReferralCommissionRate': agentReferralCommissionRate,
        'standardReferralDurationDays': standardReferralDurationDays,
        'agentReferralDurationDays': agentReferralDurationDays,
        'minReferralCashOutNaira': minReferralCashOutNaira,
        'maxDailyReferralCashOutNaira': maxDailyReferralCashOutNaira,
        'welcomeBonusDriver': welcomeBonusDriver,
        'welcomeBonusCustomer': welcomeBonusCustomer,
        'referralInstantBonusReferrer': referralInstantBonusReferrer,
        'referralInstantBonusCustomer': referralInstantBonusCustomer,
        'referralInstantBonusDriver': referralInstantBonusDriver,
        'referralBonusReplacesWelcome': referralBonusReplacesWelcome,
        'bonusReferralCommissionSplitPercent':
            bonusReferralCommissionSplitPercent,
        'seseCreditCommissionSplitPercent': seseCreditCommissionSplitPercent,
        'updatedAt': FieldValue.serverTimestamp(),
      };

  FinancialConfig copyWith({
    double? minWalletBalanceToOnline,
    double? minTopUpAmount,
    double? maxTopUpAmount,
    int? maxDailyTopUps,
    int? topUpCooldownMinutes,
    bool? enforceTopUpFrequencyLimits,
    double? userReferralCommissionRate,
    double? agentReferralCommissionRate,
    int? standardReferralDurationDays,
    int? agentReferralDurationDays,
    double? minReferralCashOutNaira,
    double? maxDailyReferralCashOutNaira,
    double? welcomeBonusDriver,
    double? welcomeBonusCustomer,
    double? referralInstantBonusReferrer,
    double? referralInstantBonusCustomer,
    double? referralInstantBonusDriver,
    bool? referralBonusReplacesWelcome,
    double? bonusReferralCommissionSplitPercent,
  }) {
    return FinancialConfig(
      minWalletBalanceToOnline:
          minWalletBalanceToOnline ?? this.minWalletBalanceToOnline,
      minTopUpAmount: minTopUpAmount ?? this.minTopUpAmount,
      maxTopUpAmount: maxTopUpAmount ?? this.maxTopUpAmount,
      maxDailyTopUps: maxDailyTopUps ?? this.maxDailyTopUps,
      topUpCooldownMinutes: topUpCooldownMinutes ?? this.topUpCooldownMinutes,
      enforceTopUpFrequencyLimits:
          enforceTopUpFrequencyLimits ?? this.enforceTopUpFrequencyLimits,
      userReferralCommissionRate:
          userReferralCommissionRate ?? this.userReferralCommissionRate,
      agentReferralCommissionRate:
          agentReferralCommissionRate ?? this.agentReferralCommissionRate,
      standardReferralDurationDays:
          standardReferralDurationDays ?? this.standardReferralDurationDays,
      agentReferralDurationDays:
          agentReferralDurationDays ?? this.agentReferralDurationDays,
      minReferralCashOutNaira:
          minReferralCashOutNaira ?? this.minReferralCashOutNaira,
      maxDailyReferralCashOutNaira:
          maxDailyReferralCashOutNaira ?? this.maxDailyReferralCashOutNaira,
      welcomeBonusDriver: welcomeBonusDriver ?? this.welcomeBonusDriver,
      welcomeBonusCustomer: welcomeBonusCustomer ?? this.welcomeBonusCustomer,
      referralInstantBonusReferrer:
          referralInstantBonusReferrer ?? this.referralInstantBonusReferrer,
      referralInstantBonusCustomer:
          referralInstantBonusCustomer ?? this.referralInstantBonusCustomer,
      referralInstantBonusDriver:
          referralInstantBonusDriver ?? this.referralInstantBonusDriver,
      referralBonusReplacesWelcome:
          referralBonusReplacesWelcome ?? this.referralBonusReplacesWelcome,
      bonusReferralCommissionSplitPercent:
          bonusReferralCommissionSplitPercent ??
              this.bonusReferralCommissionSplitPercent,
    );
  }
}

/// Field descriptors for the Hub Financial Settings form (label + help).
class FinancialFieldMeta {
  final String key;
  final String label;
  final String help;
  final bool isRate;
  final bool isInt;

  const FinancialFieldMeta({
    required this.key,
    required this.label,
    required this.help,
    this.isRate = false,
    this.isInt = false,
  });

  static const List<FinancialFieldMeta> all = [
    FinancialFieldMeta(
      key: 'minWalletBalanceToOnline',
      label: 'Min Sese Credits to go ONLINE (₦)',
      help: 'Driver must hold at least this balance in Sese Credits to receive orders.',
    ),
    FinancialFieldMeta(
      key: 'minTopUpAmount',
      label: 'Minimum Sese Credits Top-Up (₦)',
      help: 'Minimum credit purchase amount on Paystack / OPay.',
    ),
    FinancialFieldMeta(
      key: 'maxTopUpAmount',
      label: 'Maximum Sese Credits Top-Up (₦)',
      help: 'Maximum credit purchase amount per top-up transaction (default ₦20,000).',
    ),
    FinancialFieldMeta(
      key: 'maxDailyTopUps',
      label: 'Max Daily Top-Ups',
      help: 'Maximum number of successful top-ups allowed per user/driver per day (default 3).',
      isInt: true,
    ),
    FinancialFieldMeta(
      key: 'topUpCooldownMinutes',
      label: 'Top-Up Cooldown Interval (mins)',
      help: 'Minimum waiting interval in minutes between consecutive top-ups (default 60 = 1 hour).',
      isInt: true,
    ),
    FinancialFieldMeta(
      key: 'userReferralCommissionRate',
      label: 'User referral rate (0-1)',
      help: 'e.g. 0.01 = 1% per completed order for 365 days.',
      isRate: true,
    ),
    FinancialFieldMeta(
      key: 'agentReferralCommissionRate',
      label: 'Agent referral rate (0-1)',
      help: 'e.g. 0.02 = 2% per completed order for 547 days.',
      isRate: true,
    ),
    FinancialFieldMeta(
      key: 'standardReferralDurationDays',
      label: 'Standard window (days)',
      help: 'Commission eligibility for customers & drivers.',
      isInt: true,
    ),
    FinancialFieldMeta(
      key: 'agentReferralDurationDays',
      label: 'Agent window (days)',
      help: 'Commission eligibility for staff / agents / admins.',
      isInt: true,
    ),
  ];
}
