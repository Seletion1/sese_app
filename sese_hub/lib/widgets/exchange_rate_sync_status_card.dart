import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Displays the live status of the Daily 00:00 UTC Exchange Rate Sync
/// (`system_config/exchange_rates`), a `Sync Rates Now` admin trigger
/// (`syncExchangeRatesNow`), and a live preview of the top 20+ cached FX rates.
class ExchangeRateSyncStatusCard extends StatefulWidget {
  final FirebaseFirestore? firestore;

  const ExchangeRateSyncStatusCard({super.key, this.firestore});

  @override
  State<ExchangeRateSyncStatusCard> createState() =>
      _ExchangeRateSyncStatusCardState();
}

class _ExchangeRateSyncStatusCardState
    extends State<ExchangeRateSyncStatusCard> {
  bool _syncing = false;

  FirebaseFirestore? get _db {
    try {
      return widget.firestore ?? FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  Future<void> _syncNow() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final callable =
          FirebaseFunctions.instance.httpsCallable('syncExchangeRatesNow', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
      final res = await callable.call({'recalibratePricing': true});
      final data = Map<String, dynamic>.from(res.data as Map);
      final count = data['currencyCount'] ?? 0;
      final source = (data['source'] ?? 'exchange-rate').toString();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Synced $count currencies via $source & calibrated weekly country pricing!',
          ),
          backgroundColor: const Color(0xFF059669),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Exchange rate sync failed: $e'),
          backgroundColor: Colors.red.shade700,
        ),
      );
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  String _formatTimestamp(dynamic raw) {
    DateTime? dt;
    if (raw is Timestamp) dt = raw.toDate().toLocal();
    if (raw is String) dt = DateTime.tryParse(raw)?.toLocal();
    if (dt == null) return 'Not yet synced';
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final db = _db;
    if (db == null) {
      return _buildShell(
        lastSynced: 'Offline preview',
        syncStatus: 'cached',
        source: 'local',
        priorityRates: const {},
      );
    }

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: db.doc('system_config/exchange_rates').snapshots(),
      builder: (context, snapshot) {
        final data = snapshot.data?.data() ?? <String, dynamic>{};
        final rawRates = data['rates'] is Map
            ? Map<String, dynamic>.from(data['rates'] as Map)
            : <String, dynamic>{};
        final priority = (data['priorityCurrencies'] is List)
            ? (data['priorityCurrencies'] as List)
                .map((e) => e.toString().toUpperCase())
                .toList()
            : const [
                'NGN',
                'USD',
                'GBP',
                'EUR',
                'CAD',
                'XOF',
                'XAF',
                'GHS',
                'KES',
                'ZAR',
                'AED',
                'INR',
              ];
        final preview = <String, double>{};
        for (final code in priority) {
          final v = rawRates[code];
          if (v is num && v > 0) preview[code] = v.toDouble();
        }
        return _buildShell(
          lastSynced: _formatTimestamp(data['lastSyncedAt'] ?? data['updatedAt']),
          syncStatus: (data['syncStatus'] ?? 'pending').toString(),
          source: (data['source'] ?? '—').toString(),
          priorityRates: preview,
        );
      },
    );
  }

  Widget _buildShell({
    required String lastSynced,
    required String syncStatus,
    required String source,
    required Map<String, double> priorityRates,
  }) {
    final isOk = syncStatus == 'ok';
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFBEB),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFF3D37A)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isOk ? Icons.currency_exchange : Icons.sync_problem_outlined,
                size: 18,
                color: isOk ? const Color(0xFF059669) : const Color(0xFFD97706),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Last Auto-Sync (00:00 UTC Daily): $lastSynced',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      'Status: ${syncStatus.toUpperCase()} • Source: $source • 1 Sese Credit = 1 Local Unit',
                      style: const TextStyle(
                        fontSize: 10.5,
                        color: Color(0xFF4B5563),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                key: const Key('sync_exchange_rates_now_btn'),
                icon: _syncing
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync, size: 16),
                label: Text(_syncing ? 'Syncing...' : 'Sync Rates Now'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                ),
                onPressed: _syncing ? null : _syncNow,
              ),
            ],
          ),
          if (priorityRates.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Text(
              'Cached Live Rates (Base: 1 USD):',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: Color(0xFF78350F),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: priorityRates.entries.map((e) {
                final formatted = SeseCurrencyFormatter.format(
                  e.value,
                  currencyCode: e.key,
                );
                return Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: const Color(0xFFE5E7EB)),
                  ),
                  child: Text(
                    '${e.key}: $formatted',
                    style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF1F2937),
                    ),
                  ),
                );
              }).toList(),
            ),
          ],
        ],
      ),
    );
  }
}
