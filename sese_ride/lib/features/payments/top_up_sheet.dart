import 'dart:async';

import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import 'sese_service.dart';
import 'paystack_checkout_screen.dart';

/// Wallet top-up bottom sheet for any signed-in user.
///
/// Flow: enter amount → backend initializes the Paystack transaction →
/// embedded in-app checkout (card, transfer, USSD without leaving the app)
/// auto-verifies on the Paystack callback and pops `true` when credited.
/// If the embedded page cannot run, it falls back to the browser + manual
/// "I've Paid — Verify" (also auto-verified once when the app resumes).
/// The wallet balance stream updates on success; the sheet reports the
/// outcome by popping `true` (credited) or `false`.
class TopUpSheet extends StatefulWidget {
  final PaymentService service;
  final AppUser user;

  const TopUpSheet({super.key, required this.service, required this.user});

  @override
  State<TopUpSheet> createState() => _TopUpSheetState();
}

class _TopUpSheetState extends State<TopUpSheet> with WidgetsBindingObserver {
  final _amountCtrl = TextEditingController();
  double? _selectedQuick;
  bool _busy = false;
  String? _error;
  FinancialConfig _config = const FinancialConfig();
  RemoteKeysConfig _remoteKeys = const RemoteKeysConfig();
  String _selectedGateway = 'paystack';

  /// Guards the controller echo when a quick-chip writes into the field:
  /// setting [_amountCtrl.text] fires `onChanged` synchronously, which must
  /// not clear the chip that was just selected.
  bool _chipEcho = false;

  /// Set once the checkout page is open: a single auto-verify on resume.
  PaymentAuthorization? _pending;
  bool _autoVerifyInFlight = false;
  StreamSubscription<FinancialConfig>? _finConfigSub;
  StreamSubscription<RemoteKeysConfig>? _remoteKeysSub;
  StreamSubscription<List<WalletTransaction>>? _historySub;
  StreamSubscription<String?>? _intentSub;
  Timer? _cooldownTicker;
  List<DateTime> _recentTopUpTimes = const [];

  static const _candidateQuickAmounts = [
    1300.0,
    2000.0,
    5000.0,
    10000.0,
    15000.0,
    20000.0,
  ];

  static const _topUpTxTypes = {
    'credit_topup',
    'driver_credit_topup',
    'wallet_topup',
    'topup',
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _finConfigSub = const FinancialConfigService().configStream().listen(
      (c) {
        if (!mounted) return;
        setState(() {
          _config = c;
          if (_selectedQuick != null &&
              (_selectedQuick! < c.minTopUpAmount ||
                  _selectedQuick! > c.maxTopUpAmount)) {
            _selectedQuick = null;
          }
        });
      },
      onError: (_) {},
    );
    _historySub = widget.service
        .walletHistoryStream(widget.user.uid, limit: 25, role: 'driver')
        .listen(
      (txs) {
        if (!mounted) return;
        final times = txs
            .where((t) =>
                t.createdAt != null &&
                _topUpTxTypes.contains(t.type.toLowerCase()))
            .map((t) => t.createdAt!)
            .toList()
          ..sort((a, b) => b.compareTo(a));
        setState(() {
          _recentTopUpTimes = times;
        });
      },
      onError: (_) {},
    );
    _cooldownTicker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && _cooldownRemainingMinutes > 0) {
        setState(() {});
      }
    });
    _remoteKeysSub = const RemoteKeysService().streamRemoteKeys().listen(
      (keys) {
        if (!mounted) return;
        setState(() {
          _remoteKeys = keys;
          if (!keys.enablePaystack && keys.enableOpay) {
            _selectedGateway = 'opay';
          } else if (keys.enablePaystack && !keys.enableOpay) {
            _selectedGateway = 'paystack';
          }
        });
      },
      onError: (_) {},
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _finConfigSub?.cancel();
    _remoteKeysSub?.cancel();
    _historySub?.cancel();
    _intentSub?.cancel();
    _cooldownTicker?.cancel();
    _amountCtrl.dispose();
    super.dispose();
  }

  /// WAT (Africa/Lagos, UTC+1) calendar day bucket — mirrors Cloud Functions.
  static int _watDayIndex(DateTime dt) {
    final utcMs = dt.toUtc().millisecondsSinceEpoch;
    return (utcMs + 60 * 60 * 1000) ~/ (24 * 60 * 60 * 1000);
  }

  int get _todaysTopUpCount {
    final todayIdx = _watDayIndex(DateTime.now());
    return _recentTopUpTimes
        .where((dt) => _watDayIndex(dt) == todayIdx)
        .length;
  }

  int get _cooldownRemainingMinutes {
    if (!_config.enforceTopUpFrequencyLimits ||
        _config.topUpCooldownMinutes <= 0 ||
        _recentTopUpTimes.isEmpty) {
      return 0;
    }
    final latest = _recentTopUpTimes.first;
    final cooldownMs = _config.topUpCooldownMinutes * 60 * 1000;
    final elapsedMs =
        DateTime.now().toUtc().millisecondsSinceEpoch -
        latest.toUtc().millisecondsSinceEpoch;
    if (elapsedMs < 0 || elapsedMs >= cooldownMs) return 0;
    return ((cooldownMs - elapsedMs) / 60000).ceil().clamp(1, 1440);
  }

  bool get _dailyLimitReached =>
      _config.enforceTopUpFrequencyLimits &&
      _config.maxDailyTopUps > 0 &&
      _todaysTopUpCount >= _config.maxDailyTopUps;

  String? get _frequencyBlockMessage {
    if (!_config.enforceTopUpFrequencyLimits) return null;
    if (_dailyLimitReached) {
      return 'Daily top-up limit reached ($_todaysTopUpCount/${_config.maxDailyTopUps} top-ups used today). Please try again tomorrow.';
    }
    final rem = _cooldownRemainingMinutes;
    if (rem > 0) {
      final intervalLabel = _formatInterval(_config.topUpCooldownMinutes);
      return 'Please wait $rem minute${rem == 1 ? '' : 's'} before making another top-up (minimum $intervalLabel interval between top-ups).';
    }
    return null;
  }

  static String _formatNairaAmount(double amount) {
    final hasDecimals = (amount - amount.truncateToDouble()).abs() > 0.001;
    if (hasDecimals) {
      return SeseService.formatNaira(amount);
    }
    final digits = amount.round().toString().split('').reversed.toList();
    final out = <String>[];
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && i % 3 == 0) out.add(',');
      out.add(digits[i]);
    }
    return '₦${out.reversed.join()}';
  }

  static String _formatInterval(int minutes) {
    if (minutes >= 60 && minutes % 60 == 0) {
      final hrs = minutes ~/ 60;
      return hrs == 1 ? '1-hour' : '$hrs-hour';
    }
    return '$minutes-minute';
  }

  List<double> get _effectiveQuickAmounts {
    final min = _config.minTopUpAmount;
    final max = _config.maxTopUpAmount;
    final values = <double>{
      min,
      for (final q in _candidateQuickAmounts)
        if (q >= min && q <= max) q,
      max,
    }.toList()
      ..sort();
    return values.take(5).toList();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _pending != null &&
        !_autoVerifyInFlight &&
        !_busy &&
        mounted) {
      _autoVerifyInFlight = true;
      _verify(pending: _pending!).whenComplete(() {
        if (mounted) _autoVerifyInFlight = false;
      });
    }
  }

  void _watchPendingIntent(PaymentAuthorization pending) {
    _intentSub?.cancel();
    _intentSub = widget.service
        .streamPaymentIntentStatus(pending.reference)
        .listen((status) {
      if (!mounted) return;
      final normalized = (status ?? '').toUpperCase();
      if (normalized == 'SUCCEEDED' ||
          normalized == 'SETTLED' ||
          normalized == 'CREDITED') {
        _intentSub?.cancel();
        Navigator.of(context).pop(true);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Sese Credits updated successfully')),
        );
      }
    });
  }

  double? get _amount {
    if (_selectedQuick != null) return _selectedQuick;
    return double.tryParse(_amountCtrl.text.replaceAll(',', '').trim());
  }

  Future<void> _start() async {
    final freqBlock = _frequencyBlockMessage;
    if (freqBlock != null) {
      setState(() => _error = freqBlock);
      return;
    }
    final amount = _amount;
    final min = _config.minTopUpAmount;
    final max = _config.maxTopUpAmount;
    if (amount == null || amount < min) {
      setState(() => _error = 'Minimum top-up is ${_formatNairaAmount(min)}.');
      return;
    }
    if (amount > max) {
      setState(() => _error = 'Maximum top-up is ${_formatNairaAmount(max)}.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final auth = await widget.service.initializeTopUp(
        amountNaira: amount,
        email: widget.user.email,
        purpose: 'driver_credit',
        gateway: _selectedGateway,
      );
      if (!mounted) return;
      // Embedded checkout first (card/transfer/USSD inside the app).
      final credited = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) =>
              PaystackCheckoutScreen(service: widget.service, auth: auth),
        ),
      );
      if (!mounted) return;
      if (credited == true) {
        Navigator.of(context).pop(true);
        return;
      }
      if (credited == null) {
        // User closed the embedded checkout without paying.
        setState(() => _busy = false);
        return;
      }
      // Embedded page failed or user chose browser — request a fresh session
      // so the gateway never encounters an already opened or aborted checkout URL.
      PaymentAuthorization browserAuth = auth;
      try {
        browserAuth = await widget.service.initializeTopUp(
          amountNaira: amount,
          email: widget.user.email,
          purpose: 'driver_credit',
          gateway: _selectedGateway,
        );
      } catch (e) {
        debugPrint('TopUpSheet: fresh browser auth failed ($e), falling back');
      }
      final launched =
          await widget.service.launchCheckout(browserAuth.authorizationUrl);
      if (!mounted) return;
      if (!launched) {
        setState(() {
          _busy = false;
          _error = 'Could not open the checkout page. Try again.';
        });
        return;
      }
      setState(() {
        _pending = browserAuth;
        _autoVerifyInFlight = false;
        _busy = false;
      });
      _watchPendingIntent(browserAuth);
    } on PaymentException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.userMessage;
      });
    }
  }

  Future<void> _verify({required PaymentAuthorization pending}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.service.verifyTopUp(pending.reference);
      if (!mounted) return;
      Navigator.of(context).pop(true);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Sese Credits updated successfully')),
      );
    } on PaymentException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.userMessage;
      });
    }
  }

  Widget _buildGatewayOption({
    required String id,
    required String title,
    required String subtitle,
    required bool isSelected,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return InkWell(
      onTap: _busy ? null : () => setState(() => _selectedGateway = id),
      borderRadius: BorderRadius.circular(12),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected
              ? (isDark ? const Color(0xFF2C2410) : const Color(0xFFFFFBEB))
              : (isDark ? AppColors.darkFieldFill : AppColors.lightFieldFill),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isSelected
                ? AppColors.seseGold
                : (isDark ? const Color(0xFF3A3A46) : Colors.grey.shade300),
            width: isSelected ? 1.8 : 1.0,
          ),
        ),
        child: Row(
          children: [
            Icon(
              isSelected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_off,
              size: 16,
              color: isSelected
                  ? AppColors.seseGold
                  : (isDark ? Colors.grey.shade400 : Colors.grey.shade600),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 10,
                      color:
                          isDark ? Colors.grey.shade400 : Colors.grey.shade600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pending = _pending;
    final min = _config.minTopUpAmount;
    final max = _config.maxTopUpAmount;
    final freqBlock = _frequencyBlockMessage;
    final quickAmounts = _effectiveQuickAmounts;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final canProceed = !_busy &&
        freqBlock == null &&
        _amount != null &&
        _amount! >= min &&
        _amount! <= max;
    return Material(
      color: Theme.of(context).colorScheme.surface,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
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
              bottom: MediaQuery.of(context).viewInsets.bottom + 20,
            ),
            child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
            Row(
              children: [
                const Icon(Icons.stars_rounded, color: AppColors.seseGold),
                const SizedBox(width: 8),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Top Up Driver Sese Credits',
                          style: TextStyle(
                              fontSize: 18, fontWeight: FontWeight.bold)),
                      Text(
                        'Non-withdrawable dispatch credits for trip commissions',
                        style: TextStyle(fontSize: 11, color: Colors.grey),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed:
                      _busy ? null : () => Navigator.of(context).pop(false),
                ),
              ],
            ),
            if (pending == null) ...[
              const SizedBox(height: 8),
              // Live Hub Top-Up Policy summary strip
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF1F2430)
                      : const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isDark
                        ? const Color(0xFF334155)
                        : const Color(0xFFE2E8F0),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.policy_outlined,
                        size: 16, color: AppColors.seseGold),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _config.enforceTopUpFrequencyLimits
                            ? 'Limits: ${_formatNairaAmount(min)}–${_formatNairaAmount(max)}'
                                '${_config.maxDailyTopUps > 0 ? ' • $_todaysTopUpCount/${_config.maxDailyTopUps} today' : ''}'
                                '${_config.topUpCooldownMinutes > 0 ? ' • ${_formatInterval(_config.topUpCooldownMinutes)} gap' : ''}'
                            : 'Limits: ${_formatNairaAmount(min)}–${_formatNairaAmount(max)} per top-up',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: isDark
                              ? Colors.grey.shade300
                              : Colors.grey.shade800,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (freqBlock != null) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: isDark
                        ? const Color(0xFF451A03).withValues(alpha: 0.45)
                        : const Color(0xFFFEF3C7),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: const Color(0xFFF59E0B).withValues(alpha: 0.5),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.schedule_rounded,
                          size: 18, color: Color(0xFFD97706)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          freqBlock,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: isDark
                                ? const Color(0xFFFDE68A)
                                : const Color(0xFF92400E),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final q in quickAmounts)
                    Builder(
                      builder: (ctx) {
                        final isDarkChip = Theme.of(ctx).brightness == Brightness.dark;
                        final isSelected = _selectedQuick == q;
                        return ChoiceChip(
                          side: BorderSide.none,
                          selectedColor: AppColors.seseGold,
                          backgroundColor: isDarkChip
                              ? AppColors.darkFieldFill
                              : AppColors.lightFieldFill,
                          checkmarkColor: Colors.black,
                          labelStyle: TextStyle(
                            color: isSelected
                                ? Colors.black
                                : (isDarkChip ? Colors.white : Colors.black87),
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                          label: Text(_formatNairaAmount(q)),
                          selected: isSelected,
                          onSelected: _busy || freqBlock != null
                              ? null
                              : (v) {
                                  // Mirror the chip into the amount field so the
                                  // user sees exactly what they will pay.
                                  _chipEcho = true;
                                  _amountCtrl.text =
                                      v ? q.toStringAsFixed(0) : '';
                                  _chipEcho = false;
                                  setState(() {
                                    _selectedQuick = v ? q : null;
                                    _error = null;
                                  });
                                },
                        );
                      },
                    ),
                ],
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _amountCtrl,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: 'Amount',
                  hintText: 'Min ${_formatNairaAmount(min)}',
                  helperText:
                      'Min: ${_formatNairaAmount(min)} • Max: ${_formatNairaAmount(max)}',
                  prefixText: '₦ ',
                  filled: true,
                  fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  errorBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  focusedErrorBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
                enabled: !_busy && freqBlock == null,
                onChanged: (val) {
                  // Ignore the synchronous echo from a quick-chip write.
                  if (_chipEcho) return;
                  final parsed = double.tryParse(val.replaceAll(',', '').trim());
                  setState(() {
                    _selectedQuick = null;
                    if (parsed != null && parsed < min) {
                      _error = 'Minimum top-up is ${_formatNairaAmount(min)}.';
                    } else if (parsed != null && parsed > max) {
                      _error = 'Maximum top-up is ${_formatNairaAmount(max)}.';
                    } else {
                      _error = null;
                    }
                  });
                },
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!,
                    style: TextStyle(
                        color: Colors.red.shade800, fontSize: 12)),
              ],
              if (_remoteKeys.enablePaystack && _remoteKeys.enableOpay) ...[
                const SizedBox(height: 12),
                Text(
                  'Payment Gateway',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).brightness == Brightness.dark
                        ? Colors.grey.shade400
                        : Colors.grey.shade700,
                  ),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: _buildGatewayOption(
                        id: 'paystack',
                        title: 'Paystack',
                        subtitle: 'Card, Bank, USSD',
                        isSelected: _selectedGateway == 'paystack',
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildGatewayOption(
                        id: 'opay',
                        title: 'OPay Checkout',
                        subtitle: 'OPay App, Card, Bank',
                        isSelected: _selectedGateway == 'opay',
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 14),
              Builder(
                builder: (context) {
                  final gatewayLabel =
                      _selectedGateway == 'opay' ? 'OPay' : 'Paystack';
                  return Column(
                    children: [
                      FilledButton.icon(
                        icon: _busy
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.lock_outline),
                        label: Text(_busy
                            ? 'Contacting $gatewayLabel…'
                            : 'Pay via $gatewayLabel'),
                        style: FilledButton.styleFrom(
                            minimumSize: const Size.fromHeight(50)),
                        onPressed: canProceed ? _start : null,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _selectedGateway == 'opay'
                            ? 'Secured by OPay • Instant Credit'
                            : 'Secured by Paystack • Card, Transfer, USSD',
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 11, color: Colors.grey),
                      ),
                    ],
                  );
                },
              ),
            ] else ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Text(
                  'Complete payment in your browser, then tap verify below.',
                  style: TextStyle(fontSize: 13),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(_error!,
                    style: TextStyle(
                        color: Colors.red.shade800, fontSize: 12)),
              ],
              const SizedBox(height: 12),
              FilledButton.icon(
                icon: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: Colors.white))
                    : const Icon(Icons.verified_outlined),
                label:
                    Text(_busy ? 'Verifying…' : 'I’ve Paid — Verify'),
                style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(50)),
                onPressed: _busy ? null : () => _verify(pending: pending),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.open_in_browser),
                label: const Text('Open Checkout Page Again'),
                onPressed: _busy
                    ? null
                    : () => widget.service.launchCheckout(pending.authorizationUrl),
              ),
              const SizedBox(height: 4),
              TextButton(
                onPressed: _busy
                    ? null
                    : () {
                        _intentSub?.cancel();
                        setState(() {
                          _pending = null;
                          _error = null;
                        });
                      },
                child: const Text('Change amount'),
              ),
              const SizedBox(height: 8),
            ],
          ],
        ),
      ),
    ),
  ),
    );
  }
}

/// Opens the top-up flow. Returns true when the wallet was credited.
Future<bool> showTopUpSheet(BuildContext context, PaymentService service,
    AppUser user) async {
  final result = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => TopUpSheet(service: service, user: user),
  );
  return result == true;
}
