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
  StreamSubscription<RemoteKeysConfig>? _remoteKeysSub;
  StreamSubscription<String?>? _intentSub;

  static const _quickAmounts = [1300.0, 2000.0, 5000.0, 10000.0, 20000.0];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    const FinancialConfigService().getConfig().then((c) {
      if (!mounted) return;
      setState(() {
        _config = c;
      });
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
    _remoteKeysSub?.cancel();
    _intentSub?.cancel();
    _amountCtrl.dispose();
    super.dispose();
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
    final amount = _amount;
    final min = _config.minTopUpAmount;
    const max = 50000.0;
    if (amount == null || amount < min) {
      final minStr = min >= 1000 ? '1,300' : min.toStringAsFixed(0);
      setState(() => _error = 'Min: ₦$minStr');
      return;
    }
    if (amount > max) {
      setState(() => _error = 'Max: ₦50,000');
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
    const max = 50000.0;
    final canProceed = !_busy &&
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
                  child: Text('Purchase Sese Credits',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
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
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final q in _quickAmounts)
                    Builder(
                      builder: (ctx) {
                        final isDark = Theme.of(ctx).brightness == Brightness.dark;
                        final isSelected = _selectedQuick == q;
                        return ChoiceChip(
                          side: BorderSide.none,
                          selectedColor: AppColors.seseGold,
                          backgroundColor: isDark
                              ? AppColors.darkFieldFill
                              : AppColors.lightFieldFill,
                          checkmarkColor: Colors.black,
                          labelStyle: TextStyle(
                            color: isSelected
                                ? Colors.black
                                : (isDark ? Colors.white : Colors.black87),
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                          label: Text('₦${q.toStringAsFixed(0)}'),
                          selected: isSelected,
                          onSelected: _busy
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
                  hintText: 'Min ₦${min >= 1000 ? "1,300" : min.toStringAsFixed(0)}',
                  helperText: 'Max: ₦50,000',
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
                enabled: !_busy,
                onChanged: (val) {
                  // Ignore the synchronous echo from a quick-chip write.
                  if (_chipEcho) return;
                  final parsed = double.tryParse(val.replaceAll(',', '').trim());
                  setState(() {
                    _selectedQuick = null;
                    if (parsed != null && parsed < min) {
                      final minStr = min >= 1000 ? '1,300' : min.toStringAsFixed(0);
                      _error = 'Min: ₦$minStr';
                    } else if (parsed != null && parsed > max) {
                      _error = 'Max: ₦50,000';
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
