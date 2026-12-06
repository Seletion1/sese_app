import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';

void main() {
  group('SeseCurrencyFormatter — Borderless 1:1 Credits & Cross-Border FX', () {
    test('formats 1:1 Sese Credits across global currencies', () {
      expect(
        SeseCurrencyFormatter.formatWithCredits(1500, currencyCode: 'NGN'),
        '₦1,500 (1,500 Sese Credits)',
      );
      expect(
        SeseCurrencyFormatter.formatWithCredits(15, currencyCode: 'USD'),
        '\$15 (15 Sese Credits)',
      );
      expect(
        SeseCurrencyFormatter.formatWithCredits(15, currencyCode: 'XOF'),
        'CFA 15 (15 Sese Credits)',
      );
      expect(
        SeseCurrencyFormatter.formatWithCredits(15.5, currencyCode: 'GHS'),
        'GH₵ 15.50 (15.50 Sese Credits)',
      );
      expect(
        SeseCurrencyFormatter.formatWithCredits(15, currencyCode: 'GBP'),
        '£15 (15 Sese Credits)',
      );
    });

    test('formats cross-border booking with local pickup fare and buyer FX equivalent', () {
      const usdRates = <String, double>{
        'USD': 1.0,
        'NGN': 1500.0,
        'GBP': 0.78,
        'XOF': 600.0,
      };

      expect(
        SeseCurrencyFormatter.formatCrossBorder(
          tripFareLocal: 3000,
          tripCurrencyCode: 'NGN',
          buyerCurrencyCode: 'NGN',
          usdRates: usdRates,
        ),
        '₦3,000',
      );

      expect(
        SeseCurrencyFormatter.formatCrossBorder(
          tripFareLocal: 3000,
          tripCurrencyCode: 'NGN',
          buyerCurrencyCode: 'USD',
          usdRates: usdRates,
        ),
        '₦3,000 (≈ \$2 USD)',
      );

      expect(
        SeseCurrencyFormatter.formatCrossBorder(
          tripFareLocal: 3750,
          tripCurrencyCode: 'NGN',
          buyerCurrencyCode: 'USD',
          usdRates: usdRates,
        ),
        '₦3,750 (≈ \$2.50 USD)',
      );
    });
  });
}
