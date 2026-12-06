import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';

void main() {
  group('VehicleCategory and Scope Matrix', () {
    test('Delivery matrix includes all 6 vehicle types', () {
      final deliveryVehicles = VehicleCategory.values
          .where((v) => v.isDeliveryEligible)
          .toList();

      expect(deliveryVehicles.length, 6);
      expect(deliveryVehicles, contains(VehicleCategory.bicycle));
      expect(deliveryVehicles, contains(VehicleCategory.motorcycle));
      expect(deliveryVehicles, contains(VehicleCategory.tricycle));
      expect(deliveryVehicles, contains(VehicleCategory.car));
      expect(deliveryVehicles, contains(VehicleCategory.van));
      expect(deliveryVehicles, contains(VehicleCategory.truck));
    });

    test('Passenger ride-hailing ONLY includes Car / Sedan', () {
      final rideHailingVehicles = VehicleCategory.values
          .where((v) => v.isRideHailingEligible)
          .toList();

      expect(rideHailingVehicles.length, 1);
      expect(rideHailingVehicles.first, VehicleCategory.car);
    });
  });

  group('VehicleTierClassifier - Car Year-Based Tiering Logic', () {
    const classifier = VehicleTierClassifier();

    test('Comfort Class: vehicles manufactured before 2010 (< 2010)', () {
      expect(
        classifier.classify(category: VehicleCategory.car, manufactureYear: 2005),
        RideTier.comfort,
      );
      expect(
        classifier.classify(category: VehicleCategory.car, manufactureYear: 2009),
        RideTier.comfort,
      );
    });

    test('Executive / Premium Class: vehicles manufactured between 2010 and 2019', () {
      expect(
        classifier.classify(category: VehicleCategory.car, manufactureYear: 2010),
        RideTier.premium,
      );
      expect(
        classifier.classify(category: VehicleCategory.car, manufactureYear: 2015),
        RideTier.premium,
      );
      expect(
        classifier.classify(category: VehicleCategory.car, manufactureYear: 2019),
        RideTier.premium,
      );
    });

    test('Luxe / Super Class: vehicles manufactured in 2020 or newer (>= 2020)', () {
      expect(
        classifier.classify(category: VehicleCategory.car, manufactureYear: 2020),
        RideTier.luxe,
      );
      expect(
        classifier.classify(category: VehicleCategory.car, manufactureYear: 2024),
        RideTier.luxe,
      );
    });

    test('Custom threshold rules from Super Admin Configuration Console', () {
      const customThresholds = CarTierThresholds(
        comfortMaxYear: 2012,
        premiumMinYear: 2013,
        premiumMaxYear: 2021,
        luxeMinYear: 2022,
      );
      final customClassifier = VehicleTierClassifier(customThresholds);

      expect(
        customClassifier.classify(category: VehicleCategory.car, manufactureYear: 2011),
        RideTier.comfort,
      );
      expect(
        customClassifier.classify(category: VehicleCategory.car, manufactureYear: 2017),
        RideTier.premium,
      );
      expect(
        customClassifier.classify(category: VehicleCategory.car, manufactureYear: 2023),
        RideTier.luxe,
      );
    });
  });

  group('ConfigResolutionEngine - 3-Tier Fallback Hierarchy', () {
    test('Resolves Global Default when no country or state specified', () {
      final resolved = ConfigResolutionEngine.resolve();

      expect(resolved.id, 'global_default');
      expect(resolved.currencyCode, 'NGN');
      expect(resolved.currencySymbol, '₦');
      expect(resolved.pricingRates[VehicleCategory.motorcycle]?.baseFee, 400.0);
    });

    test('Overrides with Country-Specific Rule', () {
      final global = RegionConfig.globalDefault();
      final nigeriaRule = RegionConfig(
        id: 'country_NG',
        countryCode: 'NG',
        stateOrRegion: '',
        currencyCode: 'NGN',
        currencySymbol: '₦',
        pricingRates: {
          VehicleCategory.motorcycle: const VehiclePricingRate(
            baseFee: 500.0,
            distanceRatePerKm: 150.0,
            timeRatePerMinute: 20.0,
          ),
        },
        updatedAt: DateTime.now(),
      );

      final resolved = ConfigResolutionEngine.resolve(
        globalDefault: global,
        countryRule: nigeriaRule,
      );

      // Motorcycle rate overridden by Nigeria rule
      expect(resolved.pricingRates[VehicleCategory.motorcycle]?.baseFee, 500.0);
      // Bicycle rate falls back to global default
      expect(resolved.pricingRates[VehicleCategory.bicycle]?.baseFee, 300.0);
    });

    test('Overrides with State-Specific Override', () {
      final global = RegionConfig.globalDefault();
      final nigeriaRule = RegionConfig(
        id: 'country_NG',
        countryCode: 'NG',
        currencyCode: 'NGN',
        currencySymbol: '₦',
        pricingRates: {
          VehicleCategory.car: const VehiclePricingRate(
            baseFee: 700.0,
            distanceRatePerKm: 200.0,
            timeRatePerMinute: 30.0,
          ),
        },
        updatedAt: DateTime.now(),
      );

      final lagosOverride = RegionConfig(
        id: 'state_NG_LAGOS',
        countryCode: 'NG',
        stateOrRegion: 'Lagos',
        currencyCode: 'NGN',
        currencySymbol: '₦',
        regionalSurgeMultiplier: 1.25, // Lagos peak surge
        pricingRates: {
          VehicleCategory.car: const VehiclePricingRate(
            baseFee: 1000.0,
            distanceRatePerKm: 250.0,
            timeRatePerMinute: 45.0,
          ),
        },
        updatedAt: DateTime.now(),
      );

      final resolved = ConfigResolutionEngine.resolve(
        globalDefault: global,
        countryRule: nigeriaRule,
        stateOverride: lagosOverride,
      );

      // Car base fee from Lagos state override
      expect(resolved.pricingRates[VehicleCategory.car]?.baseFee, 1000.0);
      expect(resolved.regionalSurgeMultiplier, 1.25);
      // Bicycle still falls back to global default
      expect(resolved.pricingRates[VehicleCategory.bicycle]?.baseFee, 300.0);
    });

    test('Inherits parent tier multipliers when child leaves defaults', () {
      final global = RegionConfig.globalDefault();
      final countryRule = RegionConfig(
        id: 'country_NG',
        countryCode: 'NG',
        currencyCode: 'NGN',
        currencySymbol: '₦',
        pricingRates: const {},
        carTierThresholds: const CarTierThresholds(
          premiumMultiplier: 1.5,
          luxeMultiplier: 2.0,
        ),
        updatedAt: DateTime.now(),
      );
      // State override touches only surge; thresholds stay model-default.
      final lagosOverride = RegionConfig(
        id: 'state_NG_LAGOS',
        countryCode: 'NG',
        stateOrRegion: 'Lagos',
        currencyCode: 'NGN',
        currencySymbol: '₦',
        regionalSurgeMultiplier: 1.25,
        pricingRates: const {},
        updatedAt: DateTime.now(),
      );

      final resolved = ConfigResolutionEngine.resolve(
        globalDefault: global,
        countryRule: countryRule,
        stateOverride: lagosOverride,
      );

      expect(resolved.carTierThresholds.premiumMultiplier, 1.5);
      expect(resolved.carTierThresholds.luxeMultiplier, 2.0);
      expect(resolved.carTierThresholds.comfortMultiplier, 1.0);
    });
  });

  group('PricingCalculator & Multi-Vehicle Pricing Guarantee', () {
    final config = RegionConfig.globalDefault();

    test('Calculates ride hailing with car tier multipliers', () {
      // 10 km, 20 minutes
      // Car base rate: baseFee=600, dist=180, time=25
      // Variable = (10*180 + 20*25) = 1800 + 500 = 2300

      // Comfort (multiplier 1.0)
      final comfortEstimate = PricingCalculator.calculateEstimate(
        config: config,
        category: VehicleCategory.car,
        tier: RideTier.comfort,
        distanceKm: 10.0,
        durationMinutes: 20.0,
      );
      // 600 + (2300 * 1.0 * 1.0) = 2900
      expect(comfortEstimate.totalFare, 2900.0);

      // Premium (multiplier 1.35)
      final premiumEstimate = PricingCalculator.calculateEstimate(
        config: config,
        category: VehicleCategory.car,
        tier: RideTier.premium,
        distanceKm: 10.0,
        durationMinutes: 20.0,
      );
      // 600 + (2300 * 1.35) = 600 + 3105 = 3705 -> rounded to nearest 100 = 3700
      expect(premiumEstimate.totalFare, 3700.0);

      // Luxe (multiplier 1.75)
      final luxeEstimate = PricingCalculator.calculateEstimate(
        config: config,
        category: VehicleCategory.car,
        tier: RideTier.luxe,
        distanceKm: 10.0,
        durationMinutes: 20.0,
      );
      // 600 + (2300 * 1.75) = 600 + 4025 = 4625 -> rounded to nearest 100 = 4600
      expect(luxeEstimate.totalFare, 4600.0);
    });

    test('Multi-Vehicle Broadcast Guarantee: each driver receives rate calculated on specific vehicle', () {
      final proposal = PricingCalculator.createMultiVehicleDispatch(
        orderId: 'order_123',
        customerId: 'cust_001',
        pickupAddress: 'Victoria Island, Lagos',
        dropoffAddress: 'Ikeja, Lagos',
        config: config,
        selectedCategories: [
          VehicleCategory.motorcycle,
          VehicleCategory.tricycle,
        ],
        distanceKm: 15.0,
        durationMinutes: 30.0,
      );

      expect(proposal.requestedCategories.length, 2);

      final motoEstimate = proposal.estimateFor(VehicleCategory.motorcycle);
      final kekeEstimate = proposal.estimateFor(VehicleCategory.tricycle);

      expect(motoEstimate, isNotNull);
      expect(kekeEstimate, isNotNull);

      // Motorcycle: base=400, dist=120, time=15 -> 400 + (15*120 + 30*15) = 400 + 1800 + 450 = 2650 -> rounded to nearest 100 = 2700
      expect(motoEstimate!.totalFare, 2700.0);

      // Tricycle: base=450, dist=130, time=18 -> 450 + (15*130 + 30*18) = 450 + 1950 + 540 = 2940 -> rounded to nearest 100 = 2900
      expect(kekeEstimate!.totalFare, 2900.0);

      // Pricing rates strictly differentiated per vehicle
      expect(motoEstimate.totalFare, isNot(equals(kekeEstimate.totalFare)));
    });
  });

  group('Driver Vehicle Verification Guard', () {
    test('Newly registered vehicle defaults to Pending Verification and cannot be approved by default', () {
      final vehicle = VehicleModel(
        id: 'v_101',
        driverId: 'd_555',
        category: VehicleCategory.car,
        tier: RideTier.premium,
        make: 'Toyota',
        model: 'Corolla',
        year: 2016,
        licensePlate: 'ABC-123-XY',
        color: 'Silver',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      expect(vehicle.verificationStatus, VehicleVerificationStatus.pending);
      expect(vehicle.isApproved, isFalse);
    });

    test('Approved vehicle satisfies verification guard', () {
      final vehicle = VehicleModel(
        id: 'v_101',
        driverId: 'd_555',
        category: VehicleCategory.car,
        tier: RideTier.premium,
        make: 'Toyota',
        model: 'Corolla',
        year: 2016,
        licensePlate: 'ABC-123-XY',
        color: 'Silver',
        verificationStatus: VehicleVerificationStatus.approved,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

      expect(vehicle.verificationStatus, VehicleVerificationStatus.approved);
      expect(vehicle.isApproved, isTrue);
    });
  });

  group('Dynamic Config Models Null-Safety & Fallback Audits', () {
    test('FinancialConfig parses null, empty, and numeric types safely', () {
      final defaultConfig = FinancialConfig.fromMap(null);
      expect(defaultConfig.minWalletBalanceToOnline, 1.0);
      expect(defaultConfig.minTopUpAmount, 1300.0);
      expect(defaultConfig.maxTopUpAmount, 20000.0);
      expect(defaultConfig.maxDailyTopUps, 3);
      expect(defaultConfig.topUpCooldownMinutes, 60);
      expect(defaultConfig.enforceTopUpFrequencyLimits, isTrue);
      expect(defaultConfig.userReferralCommissionRate, 0.01);

      final customConfig = FinancialConfig.fromMap({
        'minWalletBalanceToOnline': 100.0,
        'minTopUpAmount': 2000.0,
        'maxTopUpAmount': 25000.0,
        'maxDailyTopUps': 5,
        'topUpCooldownMinutes': 30,
        'enforceTopUpFrequencyLimits': false,
        'userReferralCommissionRate': 0.02,
      });
      expect(customConfig.minWalletBalanceToOnline, 100.0);
      expect(customConfig.minTopUpAmount, 2000.0);
      expect(customConfig.maxTopUpAmount, 25000.0);
      expect(customConfig.maxDailyTopUps, 5);
      expect(customConfig.topUpCooldownMinutes, 30);
      expect(customConfig.enforceTopUpFrequencyLimits, isFalse);
      expect(customConfig.userReferralCommissionRate, 0.02);

      final map = customConfig.toMap();
      expect(map['minTopUpAmount'], 2000.0);
      expect(map['maxTopUpAmount'], 25000.0);
      expect(map['maxDailyTopUps'], 5);
      expect(map['topUpCooldownMinutes'], 30);
      expect(map['enforceTopUpFrequencyLimits'], isFalse);
    });

    test('DispatchTuning handles null map, string coercion, and fallback alias keys', () {
      final defaultConfig = DispatchTuning.fromMap(null);
      expect(defaultConfig.dispatchRadiusKm, 15.0);
      expect(defaultConfig.tier1RadiusKm, 3.0);
      expect(defaultConfig.tier1TimeoutSec, 15);
      expect(defaultConfig.publicPoolDurationMin, 60);
      expect(defaultConfig.referralCommissionPercent, 1.0);
      expect(defaultConfig.standardReferralDurationDays, 365);
      expect(defaultConfig.adminReferralDurationDays, 548);

      final mapConfig = DispatchTuning.fromMap({
        'searchRadiusKm': 4.5,
        'poolRadiusKm': 20.0,
        'sequentialTimeoutSec': 20,
        'publicPoolDurationMin': 45,
        'bidCountdownSec': 10,
        'maxOfferBoostPct': 150.0,
        'maxSequentialDrivers': 3,
        'referralCommissionPercent': 1.5,
        'standardReferralDurationDays': 180,
        'adminReferralDurationDays': 365,
      });

      expect(mapConfig.tier1RadiusKm, 4.5);
      expect(mapConfig.tier3RadiusKm, 20.0);
      expect(mapConfig.tier1TimeoutSec, 20);
      expect(mapConfig.publicPoolDurationMin, 45);
      expect(mapConfig.bidCountdownSec, 10);
      expect(mapConfig.maxOfferBoostPct, 150.0);
      expect(mapConfig.referralCommissionPercent, 1.5);
      expect(mapConfig.standardReferralDurationDays, 180);
      expect(mapConfig.adminReferralDurationDays, 365);

      // Escalation rules
      expect(mapConfig.shouldEscalateToPool(candidateCount: 0, attemptedCount: 0), isTrue);
      expect(mapConfig.shouldEscalateToPool(candidateCount: 5, attemptedCount: 3), isTrue);
      expect(mapConfig.shouldEscalateToPool(candidateCount: 5, attemptedCount: 1), isFalse);
      expect(mapConfig.shouldEscalateToPool(candidateCount: 5, attemptedCount: 1, isTier1Expired: true), isTrue);
    });

    test('VehicleRecommendationConfig parses distance threshold bounds and null maps', () {
      final defaultConfig = VehicleRecommendationConfig.fromMap(null);
      expect(defaultConfig.bicycleMaxDistanceKm, 10.0);
      expect(defaultConfig.kekeMaxDistanceKm, 5.0);
      expect(defaultConfig.motorcycleMinDistanceKm, 10.0);

      final customConfig = VehicleRecommendationConfig.fromMap({
        'bicycleMaxDistanceKm': 8.0,
        'kekeMaxDistanceKm': 4.0,
        'motorcycleMinDistanceKm': 12.0,
      });
      expect(customConfig.bicycleMaxDistanceKm, 8.0);
      expect(customConfig.kekeMaxDistanceKm, 4.0);
      expect(customConfig.motorcycleMinDistanceKm, 12.0);

      final map = customConfig.toMap();
      expect(map['bicycleMaxDistanceKm'], 8.0);
      expect(map['kekeMaxDistanceKm'], 4.0);
      expect(map['motorcycleMinDistanceKm'], 12.0);
    });

    test('RemoteKeysConfig enforces public key validation, feature providers, and secret-key security', () {
      final defaultConfig = RemoteKeysConfig.fromMap(null);
      expect(defaultConfig.paystackPublicKey, '');
      expect(defaultConfig.activeMapProvider, 'google');
      expect(defaultConfig.googleMonthlyCap, 20000);
      expect(defaultConfig.enableQuickReturnBubble, isTrue);
      expect(defaultConfig.allowDriverDisableBubble, isTrue);

      // Invalid Paystack key gets sanitized to empty string
      final invalidKeyConfig = RemoteKeysConfig.fromMap({
        'paystackPublicKey': 'invalid_key_string',
        'activeMapProvider': 'mapbox',
        'google_maps_api_key': 'AIzaSy_TEST_KEY',
        'featureProviders': {'tracking': 'mapbox', 'navigation': 'google'},
        'feature_geocoding': 'google',
      });

      expect(invalidKeyConfig.paystackPublicKey, '');
      expect(invalidKeyConfig.activeMapProvider, 'mapbox');
      expect(invalidKeyConfig.googleMapsApiKey, 'AIzaSy_TEST_KEY');
      expect(invalidKeyConfig.featureProviders['tracking'], 'mapbox');
      expect(invalidKeyConfig.featureProviders['navigation'], 'google');
      expect(invalidKeyConfig.featureProviders['geocoding'], 'google');

      // Valid test key passes
      final validKeyConfig = RemoteKeysConfig.fromMap({
        'paystackPublicKey': 'pk_test_1234567890abcdef',
        'paystackSecretConfigured': true,
        'paystackSecretMasked': 'sk_live_••••••••1234',
        'opaySecretConfigured': true,
        'opaySecretMasked': 'OPAYPRV••••••••5678',
      });
      expect(validKeyConfig.paystackPublicKey, 'pk_test_1234567890abcdef');
      expect(validKeyConfig.paystackSecretMasked, 'sk_l••••••••1234');
      expect(validKeyConfig.opaySecretMasked, 'OPAY••••••••5678');

      // Helper maskSecretKey / maskFirst4Last4 strict First-4 / Last-4 test
      expect(RemoteKeysConfig.maskSecretKey('sk_live_1234567890abcdef1234'), 'sk_l••••••••1234');
      expect(RemoteKeysConfig.maskSecretKey('sk_test_9876543210fedcba5678'), 'sk_t••••••••5678');
      expect(RemoteKeysConfig.maskSecretKey('OPAYPRV1234567890ABCDEF9999'), 'OPAY••••••••9999');

      // Security check: toMap() must omit unmasked gateway secrets and normalize masks to First-4 / Last-4
      final configWithKeys = RemoteKeysConfig.fromMap({
        'paystackPublicKey': 'pk_test_1234567890abcdef',
        'paystackSecretMasked': 'sk_live_••••••••1234',
        'resendApiKey': 're_1234567890abcdef',
        'exchangeRateApiKey': 'ex_live_1234567890abcdef',
      });
      final serialized = configWithKeys.toMap();
      expect(serialized.containsKey('paystackSecretKey'), isFalse);
      expect(serialized['resendApiKey'], 're_1234567890abcdef');
      expect(serialized['exchangeRateApiKey'], 'ex_live_1234567890abcdef');
      expect(serialized['resendApiKeyMasked'], 're_1••••••••cdef');
      expect(serialized['exchangeRateApiKeyMasked'], 'ex_l••••••••cdef');
      expect(serialized['paystackSecretMasked'], 'sk_l••••••••1234');
      expect(serialized['opaySecretMasked'], '');
    });

    test('AwarenessTooltipItem parses maxViews, title, and enabled state safely', () {
      final item = AwarenessTooltipItem.fromMap('tooltip_1', {
        'title': 'Test Tooltip',
        'description': 'Test Description',
        'enabled': true,
        'maxViews': 3,
      });

      expect(item.id, 'tooltip_1');
      expect(item.title, 'Test Tooltip');
      expect(item.description, 'Test Description');
      expect(item.enabled, isTrue);
      expect(item.maxViews, 3);

      final defaultItem = AwarenessTooltipItem.fromMap('tooltip_2', {});
      expect(defaultItem.enabled, isTrue);
      expect(defaultItem.maxViews, 2);
    });
  });
}
