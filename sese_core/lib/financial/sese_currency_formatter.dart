/// Immutable country + currency metadata for borderless SeSe pricing.
class SeseCurrencyInfo {
  final String countryCode;
  final String countryName;
  final String currencyCode;
  final String currencySymbol;
  final String timezone;
  final bool zeroDecimal;

  const SeseCurrencyInfo({
    required this.countryCode,
    required this.countryName,
    required this.currencyCode,
    required this.currencySymbol,
    required this.timezone,
    this.zeroDecimal = false,
  });
}

/// Unified borderless currency & Sese Credit formatter (`1 Sese Credit = 1 Local Unit`).
///
/// Replaces hardcoded `₦` / `'NGN'` literals across `sese_ride` and `sese_hub`
/// and supports cross-border display (`₦3,000 (≈ $2.00 USD)`) using the cached
/// daily USD-base rates from `system_config/exchange_rates`.
class SeseCurrencyFormatter {
  SeseCurrencyFormatter._();

  static const Set<String> zeroDecimalCurrencies = {
    'NGN',
    'XOF',
    'XAF',
    'UGX',
    'TZS',
    'RWF',
    'JPY',
    'KRW',
  };

  static const Map<String, SeseCurrencyInfo> catalog = {
    'NG': SeseCurrencyInfo(countryCode: 'NG', countryName: 'Nigeria', currencyCode: 'NGN', currencySymbol: '₦', timezone: 'Africa/Lagos', zeroDecimal: true),
    'BJ': SeseCurrencyInfo(countryCode: 'BJ', countryName: 'Benin', currencyCode: 'XOF', currencySymbol: 'CFA', timezone: 'Africa/Porto-Novo', zeroDecimal: true),
    'GH': SeseCurrencyInfo(countryCode: 'GH', countryName: 'Ghana', currencyCode: 'GHS', currencySymbol: 'GH₵', timezone: 'Africa/Accra'),
    'TG': SeseCurrencyInfo(countryCode: 'TG', countryName: 'Togo', currencyCode: 'XOF', currencySymbol: 'CFA', timezone: 'Africa/Lome', zeroDecimal: true),
    'CI': SeseCurrencyInfo(countryCode: 'CI', countryName: "Côte d'Ivoire", currencyCode: 'XOF', currencySymbol: 'CFA', timezone: 'Africa/Abidjan', zeroDecimal: true),
    'SN': SeseCurrencyInfo(countryCode: 'SN', countryName: 'Senegal', currencyCode: 'XOF', currencySymbol: 'CFA', timezone: 'Africa/Dakar', zeroDecimal: true),
    'CM': SeseCurrencyInfo(countryCode: 'CM', countryName: 'Cameroon', currencyCode: 'XAF', currencySymbol: 'FCFA', timezone: 'Africa/Douala', zeroDecimal: true),
    'KE': SeseCurrencyInfo(countryCode: 'KE', countryName: 'Kenya', currencyCode: 'KES', currencySymbol: 'KSh', timezone: 'Africa/Nairobi'),
    'ZA': SeseCurrencyInfo(countryCode: 'ZA', countryName: 'South Africa', currencyCode: 'ZAR', currencySymbol: 'R', timezone: 'Africa/Johannesburg'),
    'UG': SeseCurrencyInfo(countryCode: 'UG', countryName: 'Uganda', currencyCode: 'UGX', currencySymbol: 'USh', timezone: 'Africa/Kampala', zeroDecimal: true),
    'TZ': SeseCurrencyInfo(countryCode: 'TZ', countryName: 'Tanzania', currencyCode: 'TZS', currencySymbol: 'TSh', timezone: 'Africa/Dar_es_Salaam', zeroDecimal: true),
    'RW': SeseCurrencyInfo(countryCode: 'RW', countryName: 'Rwanda', currencyCode: 'RWF', currencySymbol: 'FRw', timezone: 'Africa/Kigali', zeroDecimal: true),
    'EG': SeseCurrencyInfo(countryCode: 'EG', countryName: 'Egypt', currencyCode: 'EGP', currencySymbol: 'E£', timezone: 'Africa/Cairo'),
    'MA': SeseCurrencyInfo(countryCode: 'MA', countryName: 'Morocco', currencyCode: 'MAD', currencySymbol: 'MAD', timezone: 'Africa/Casablanca'),
    'AE': SeseCurrencyInfo(countryCode: 'AE', countryName: 'United Arab Emirates', currencyCode: 'AED', currencySymbol: 'AED', timezone: 'Asia/Dubai'),
    'SA': SeseCurrencyInfo(countryCode: 'SA', countryName: 'Saudi Arabia', currencyCode: 'SAR', currencySymbol: 'SAR', timezone: 'Asia/Riyadh'),
    'US': SeseCurrencyInfo(countryCode: 'US', countryName: 'United States', currencyCode: 'USD', currencySymbol: '\$', timezone: 'America/New_York'),
    'GB': SeseCurrencyInfo(countryCode: 'GB', countryName: 'United Kingdom', currencyCode: 'GBP', currencySymbol: '£', timezone: 'Europe/London'),
    'CA': SeseCurrencyInfo(countryCode: 'CA', countryName: 'Canada', currencyCode: 'CAD', currencySymbol: 'C\$', timezone: 'America/Toronto'),
    'DE': SeseCurrencyInfo(countryCode: 'DE', countryName: 'Germany', currencyCode: 'EUR', currencySymbol: '€', timezone: 'Europe/Berlin'),
    'FR': SeseCurrencyInfo(countryCode: 'FR', countryName: 'France', currencyCode: 'EUR', currencySymbol: '€', timezone: 'Europe/Paris'),
    'ES': SeseCurrencyInfo(countryCode: 'ES', countryName: 'Spain', currencyCode: 'EUR', currencySymbol: '€', timezone: 'Europe/Madrid'),
    'IT': SeseCurrencyInfo(countryCode: 'IT', countryName: 'Italy', currencyCode: 'EUR', currencySymbol: '€', timezone: 'Europe/Rome'),
    'NL': SeseCurrencyInfo(countryCode: 'NL', countryName: 'Netherlands', currencyCode: 'EUR', currencySymbol: '€', timezone: 'Europe/Amsterdam'),
    'IN': SeseCurrencyInfo(countryCode: 'IN', countryName: 'India', currencyCode: 'INR', currencySymbol: '₹', timezone: 'Asia/Kolkata'),
    'CN': SeseCurrencyInfo(countryCode: 'CN', countryName: 'China', currencyCode: 'CNY', currencySymbol: '¥', timezone: 'Asia/Shanghai'),
    'AU': SeseCurrencyInfo(countryCode: 'AU', countryName: 'Australia', currencyCode: 'AUD', currencySymbol: 'A\$', timezone: 'Australia/Sydney'),
    'BR': SeseCurrencyInfo(countryCode: 'BR', countryName: 'Brazil', currencyCode: 'BRL', currencySymbol: 'R\$', timezone: 'America/Sao_Paulo'),
    'JP': SeseCurrencyInfo(countryCode: 'JP', countryName: 'Japan', currencyCode: 'JPY', currencySymbol: '¥', timezone: 'Asia/Tokyo', zeroDecimal: true),
  };

  static SeseCurrencyInfo forCountry(String? countryCode) {
    final code = (countryCode ?? '').trim().toUpperCase();
    return catalog[code] ?? catalog['NG']!;
  }

  static String symbolForCurrency(String? currencyCode) {
    final code = (currencyCode ?? '').trim().toUpperCase();
    for (final entry in catalog.values) {
      if (entry.currencyCode == code) return entry.currencySymbol;
    }
    return code.isEmpty ? '\$' : '$code ';
  }

  static String _withCommas(String digits) {
    return digits.replaceAllMapped(
      RegExp(r'\B(?=(\d{3})+(?!\d))'),
      (_) => ',',
    );
  }

  /// Formats a numeric amount cleanly in the specified currency.
  static String format(
    num amount, {
    required String currencyCode,
    String? currencySymbol,
  }) {
    final code = currencyCode.trim().toUpperCase();
    final sym = (currencySymbol != null && currencySymbol.trim().isNotEmpty)
        ? currencySymbol.trim()
        : symbolForCurrency(code);
    final isNeg = amount < 0;
    final absVal = amount.abs().toDouble();
    final prefix = isNeg ? '-' : '';
    final sep = (sym.length > 2 && !sym.endsWith(' ')) ? ' ' : '';

    if (zeroDecimalCurrencies.contains(code) || absVal % 1 == 0) {
      final intStr = _withCommas(absVal.round().toString());
      return '$prefix$sym$sep$intStr';
    }
    final parts = absVal.toStringAsFixed(2).split('.');
    return '$prefix$sym$sep${_withCommas(parts[0])}.${parts[1]}';
  }

  /// Formats local amount alongside its 1:1 Sese Credits equivalent.
  /// Example: `₦1,500 (1,500 Sese Credits)` or `$15 (15 Sese Credits)`.
  static String formatWithCredits(
    num amount, {
    required String currencyCode,
    String? currencySymbol,
  }) {
    final money = format(
      amount,
      currencyCode: currencyCode,
      currencySymbol: currencySymbol,
    );
    final creditsStr = amount % 1 == 0
        ? _withCommas(amount.round().toString())
        : amount.toStringAsFixed(2);
    return '$money ($creditsStr Sese Credits)';
  }

  /// Converts [amount] from [fromCurrency] to [toCurrency] using USD-base [usdRates].
  static ({double convertedAmount, double appliedFxRate}) convertAmount({
    required double amount,
    required String fromCurrency,
    required String toCurrency,
    required Map<String, double> usdRates,
  }) {
    final from = fromCurrency.trim().toUpperCase();
    final to = toCurrency.trim().toUpperCase();
    if (from == to || amount == 0) {
      return (convertedAmount: amount, appliedFxRate: 1.0);
    }
    final fromRate = from == 'USD' ? 1.0 : (usdRates[from] ?? 0.0);
    final toRate = to == 'USD' ? 1.0 : (usdRates[to] ?? 0.0);
    if (fromRate <= 0 || toRate <= 0) {
      return (convertedAmount: amount, appliedFxRate: 1.0);
    }
    final rate = toRate / fromRate;
    final raw = (amount / fromRate) * toRate;
    final rounded = zeroDecimalCurrencies.contains(to)
        ? raw.roundToDouble()
        : double.parse(raw.toStringAsFixed(2));
    return (convertedAmount: rounded, appliedFxRate: rate);
  }

  /// Formats a trip fare in pickup-location currency, appending the buyer's
  /// converted currency when cross-border (`₦3,000 (≈ $2.00 USD)`).
  static String formatCrossBorder({
    required double tripFareLocal,
    required String tripCurrencyCode,
    String? tripCurrencySymbol,
    required String buyerCurrencyCode,
    String? buyerCurrencySymbol,
    required Map<String, double> usdRates,
  }) {
    final localStr = format(
      tripFareLocal,
      currencyCode: tripCurrencyCode,
      currencySymbol: tripCurrencySymbol,
    );
    final tripCode = tripCurrencyCode.trim().toUpperCase();
    final buyerCode = buyerCurrencyCode.trim().toUpperCase();
    if (tripCode == buyerCode) return localStr;

    final conv = convertAmount(
      amount: tripFareLocal,
      fromCurrency: tripCode,
      toCurrency: buyerCode,
      usdRates: usdRates,
    );
    if (conv.appliedFxRate == 1.0 && tripCode != buyerCode) {
      return localStr;
    }
    final buyerStr = format(
      conv.convertedAmount,
      currencyCode: buyerCode,
      currencySymbol: buyerCurrencySymbol,
    );
    return '$localStr (≈ $buyerStr $buyerCode)';
  }
}
