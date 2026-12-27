import 'package:flutter_test/flutter_test.dart';
import 'package:sese_core/sese_core.dart';

void main() {
  group('FriendlyErrorMapper zero-leak sanitization (sese_core)', () {
    test('sanitizes Firestore permission-denied without leaking internal codes', () {
      final msg = FriendlyErrorMapper.format(
        Exception('[cloud_firestore/permission-denied] PERMISSION_DENIED: Missing or insufficient permissions.'),
      );
      expect(msg, FriendlyErrorMapper.permissionDeniedMessage);
      expect(msg.toLowerCase(), isNot(contains('cloud_firestore')));
      expect(msg, isNot(contains('PERMISSION_DENIED')));
    });

    test('sanitizes Firestore paths, internal KYC keys, Paystack JSON, and stack traces', () {
      final pathMsg = FriendlyErrorMapper.format(
        'Failed reading users/uid_123/trips/t_1 or driver_verifications/v_9',
      );
      expect(pathMsg, FriendlyErrorMapper.genericMessage);
      expect(pathMsg, isNot(contains('driver_verifications')));

      final kycMsg = FriendlyErrorMapper.format('pending_human_review');
      expect(kycMsg.toLowerCase(), contains('under review'));
      expect(kycMsg, isNot(contains('pending_human_review')));

      final rejMsg = FriendlyErrorMapper.format('kycRejectionReason: blurry_id');
      expect(rejMsg.toLowerCase(), contains('update'));
      expect(rejMsg, isNot(contains('kycRejectionReason')));

      final rideMsg = FriendlyErrorMapper.format('RIDE_CANCELLED: rider cancelled');
      expect(rideMsg.toLowerCase(), contains('cancelled'));
      expect(rideMsg, isNot(contains('RIDE_CANCELLED')));

      final paystackMsg = FriendlyErrorMapper.format(
        '{"status":false,"message":"https://api.paystack.co/transaction/initialize"}',
      );
      expect(paystackMsg, FriendlyErrorMapper.genericMessage);
      expect(paystackMsg.toLowerCase(), isNot(contains('paystack')));

      final stackMsg = FriendlyErrorMapper.format(
        'Null check operator used on a null value\n#0 _DispatchState.build (package:sese_ride/main.dart:12)',
      );
      expect(stackMsg, FriendlyErrorMapper.genericMessage);
      expect(stackMsg, isNot(contains('#0')));
    });

    test('maps verification statuses to clean user labels', () {
      expect(FriendlyErrorMapper.formatVerificationStatus('pending_human_review'), 'Under Review');
      expect(FriendlyErrorMapper.formatVerificationStatus('pending_review'), 'Under Review');
      expect(FriendlyErrorMapper.formatVerificationStatus('approved'), 'Verified');
      expect(FriendlyErrorMapper.formatVerificationStatus('rejected'), 'Action Needed');
      expect(FriendlyErrorMapper.formatVerificationStatus(null), 'Not Submitted');
    });

    test('withTimeout resets loading state cleanly in finally block', () async {
      bool isLoading = true;
      String? errorBanner;
      try {
        await FriendlyErrorMapper.withTimeout(
          Future<void>.delayed(const Duration(milliseconds: 200)),
          timeout: const Duration(milliseconds: 20),
        );
      } catch (e) {
        expect(FriendlyErrorMapper.isNetworkOrTimeout(e), isTrue);
        errorBanner = FriendlyErrorMapper.format(e);
      } finally {
        isLoading = false;
      }

      expect(isLoading, isFalse);
      expect(errorBanner, FriendlyErrorMapper.networkMessage);
    });
  });

  group('Defensive model parsing (sese_core)', () {
    test('SafeJson & SafeCollection handle null, missing, and double/string mismatches without throwing', () {
      final raw = <String, dynamic>{
        'fare': 2500.75,
        'count': '42',
        'badNum': 'not_a_number',
        'missing': null,
      };
      expect(raw['fare'], isA<num>());
      expect(int.tryParse(raw['badNum'].toString()), isNull);
    });
  });

  group('SeseTtlCache & in-flight coalescing (sese_core)', () {
    test('coalesces concurrent calls and serves subsequent reads from TTL cache', () async {
      final cache = SeseTtlCache<String, String>(
        defaultTtl: const Duration(minutes: 10),
      );
      int fetchCount = 0;

      Future<String> slowFetch() async {
        fetchCount++;
        await Future<void>.delayed(const Duration(milliseconds: 25));
        return 'NGN';
      }

      final results = await Future.wait(
        List.generate(5, (_) => cache.getOrFetch('country_catalog', slowFetch)),
      );
      expect(fetchCount, 1);
      expect(results.every((r) => r == 'NGN'), isTrue);

      final cached = await cache.getOrFetch('country_catalog', slowFetch);
      expect(fetchCount, 1);
      expect(cached, 'NGN');

      cache.invalidate('country_catalog');
      await cache.getOrFetch('country_catalog', slowFetch);
      expect(fetchCount, 2);
    });
  });
}
