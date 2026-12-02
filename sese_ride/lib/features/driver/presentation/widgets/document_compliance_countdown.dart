import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Streams `drivers/{driverId}` and `drivers/{driverId}/vehicles` to compute
/// live [DocumentComplianceSummary], triggering [syncDriverDocumentCompliance]
/// once per mount so 7-day in-app reminders and server pause flags stay synced.
class DocumentComplianceLiveBuilder extends StatefulWidget {
  final String driverId;
  final Widget Function(BuildContext context, DocumentComplianceSummary summary)
      builder;

  const DocumentComplianceLiveBuilder({
    super.key,
    required this.driverId,
    required this.builder,
  });

  @override
  State<DocumentComplianceLiveBuilder> createState() =>
      _DocumentComplianceLiveBuilderState();
}

class _DocumentComplianceLiveBuilderState
    extends State<DocumentComplianceLiveBuilder> {
  Timer? _tick;
  bool _syncedOnce = false;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() {});
    });
    _triggerServerSync();
  }

  Future<void> _triggerServerSync() async {
    if (_syncedOnce || widget.driverId.isEmpty || Firebase.apps.isEmpty) return;
    _syncedOnce = true;
    try {
      await FirebaseFunctions.instance
          .httpsCallable('syncDriverDocumentCompliance')
          .call()
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Stream<DocumentSnapshot<Map<String, dynamic>>>? _driverStream() {
    if (widget.driverId.isEmpty || Firebase.apps.isEmpty) return null;
    return FirebaseFirestore.instance
        .collection('drivers')
        .doc(widget.driverId)
        .snapshots();
  }

  Stream<QuerySnapshot<Map<String, dynamic>>>? _fleetStream() {
    if (widget.driverId.isEmpty || Firebase.apps.isEmpty) return null;
    return FirebaseFirestore.instance
        .collection('drivers')
        .doc(widget.driverId)
        .collection('vehicles')
        .limit(20)
        .snapshots();
  }

  @override
  Widget build(BuildContext context) {
    final dStream = _driverStream();
    final fStream = _fleetStream();
    if (dStream == null || fStream == null) {
      return widget.builder(
        context,
        DocumentComplianceSummary(
          items: const [],
          adminOverrideEnabled: false,
          evaluatedAt: DateTime.now(),
        ),
      );
    }

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: dStream,
      builder: (context, driverSnap) {
        final driverData = driverSnap.data?.data() ?? const <String, dynamic>{};
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: fStream,
          builder: (context, fleetSnap) {
            final vehicles = (fleetSnap.data?.docs ?? const [])
                .map((d) => VehicleModel.fromMap(d.data(), id: d.id))
                .toList(growable: false);
            final summary = DocumentComplianceSummary.evaluate(
              driverData: driverData,
              vehicles: vehicles,
            );
            return widget.builder(context, summary);
          },
        );
      },
    );
  }
}

/// Circular 3-day countdown badge (`3` -> `2` -> `1` -> `54m` -> `0`) rendered
/// when any tracked credential or vehicle document is within 3 days of expiry.
class DocumentComplianceCountdownBadge extends StatelessWidget {
  final String driverId;
  final DocumentComplianceSummary summary;

  const DocumentComplianceCountdownBadge({
    super.key,
    required this.driverId,
    required this.summary,
  });

  @override
  Widget build(BuildContext context) {
    if (!summary.shouldShowCountdownBadge) {
      return const SizedBox.shrink();
    }

    final label = summary.countdownBadgeLabel;
    final isExpired = label == '0';
    final isUrgentHours = label.endsWith('m') || label == '1';
    final bgColor = isExpired
        ? Colors.red.shade700
        : isUrgentHours
            ? Colors.deepOrange.shade600
            : Colors.amber.shade700;

    return Tooltip(
      message: isExpired
          ? 'Document expired — tap to upload replacement'
          : 'Document expiring soon ($label) — tap to review',
      child: Material(
        key: const Key('doc_expiry_countdown_badge'),
        color: bgColor,
        shape: const CircleBorder(),
        elevation: 4,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () => showDocumentComplianceSheet(
            context,
            driverId: driverId,
            summary: summary,
          ),
          child: Container(
            width: 44,
            height: 44,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 2),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w900,
                    fontSize: 14,
                    height: 1.0,
                  ),
                ),
                if (!label.endsWith('m'))
                  Text(
                    label == '1' ? 'DAY' : (isExpired ? 'EXP' : 'DAYS'),
                    style: const TextStyle(
                      color: Colors.white70,
                      fontWeight: FontWeight.bold,
                      fontSize: 7,
                      height: 1.0,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Interactive banner replacing `_DocExpiryBanner` across the driver dashboard:
/// surfaces expired order-pause state, Hub admin override indicator, or 7-day
/// upcoming renewal reminder, with one-tap renewal sheet opening.
class DocumentCompliancePauseBanner extends StatelessWidget {
  final String driverId;
  final DocumentComplianceSummary summary;

  const DocumentCompliancePauseBanner({
    super.key,
    required this.driverId,
    required this.summary,
  });

  @override
  Widget build(BuildContext context) {
    if (summary.items.isEmpty) return const SizedBox.shrink();

    if (summary.isAdminOverrideActive && summary.anyExpired) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
        child: Material(
          color: Colors.indigo.shade700,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => showDocumentComplianceSheet(
              context,
              driverId: driverId,
              summary: summary,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.verified_user, color: Colors.white, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Temporary Override Active (${summary.adminOverrideBySeqId ?? "Staff"}) — '
                      'Orders allowed temporarily. Tap to upload renewed document.',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (summary.isOrderReceivingPaused) {
      final expired = summary.expiredItems.first;
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
        child: Material(
          key: const Key('doc_expiry_pause_banner'),
          color: Colors.red.shade700,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => showDocumentComplianceSheet(
              context,
              driverId: driverId,
              summary: summary,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  const Icon(Icons.pause_circle_filled,
                      color: Colors.white, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Receiving orders paused: ${expired.label} expired. '
                      'Tap here to upload a replacement document and resume.',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Icon(Icons.chevron_right, color: Colors.white),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final soon = summary.within7DaysItems;
    if (soon.isEmpty) return const SizedBox.shrink();

    final urgent = soon.first;
    final rem = urgent.remainingFrom(summary.evaluatedAt);
    final remText = rem < const Duration(hours: 24)
        ? '${rem.inHours.clamp(1, 23)}h'
        : '${(rem.inHours / 24).ceil()} day${(rem.inHours / 24).ceil() == 1 ? '' : 's'}';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: Material(
        key: const Key('doc_expiry_warning_banner'),
        color: Colors.orange.shade800,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => showDocumentComplianceSheet(
            context,
            driverId: driverId,
            summary: summary,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(
              children: [
                const Icon(Icons.warning_amber_rounded,
                    color: Colors.white, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${urgent.label} expires in $remText. Tap to upload replacement.',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const Icon(Icons.chevron_right, color: Colors.white, size: 18),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Modal bottom sheet displaying all tracked credentials & vehicle documents
/// and allowing immediate replacement upload + new expiry date selection.
Future<void> showDocumentComplianceSheet(
  BuildContext context, {
  required String driverId,
  required DocumentComplianceSummary summary,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) => _DocumentComplianceSheet(
      driverId: driverId,
      initialSummary: summary,
    ),
  );
}

class _DocumentComplianceSheet extends StatefulWidget {
  final String driverId;
  final DocumentComplianceSummary initialSummary;

  const _DocumentComplianceSheet({
    required this.driverId,
    required this.initialSummary,
  });

  @override
  State<_DocumentComplianceSheet> createState() =>
      _DocumentComplianceSheetState();
}

class _DocumentComplianceSheetState extends State<_DocumentComplianceSheet> {
  String? _busyKey;
  String? _error;

  String _formatDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  Future<void> _renewDocument(TrackedDocumentExpiry item) async {
    if (_busyKey != null) return;
    setState(() {
      _busyKey = item.key;
      _error = null;
    });

    try {
      final source = await showModalBottomSheet<ImageSource>(
        context: context,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.camera_alt_outlined),
                title: const Text('Take Photo (Camera)'),
                onTap: () => Navigator.of(ctx).pop(ImageSource.camera),
              ),
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: const Text('Choose from Gallery'),
                onTap: () => Navigator.of(ctx).pop(ImageSource.gallery),
              ),
            ],
          ),
        ),
      );
      if (source == null || !mounted) {
        setState(() => _busyKey = null);
        return;
      }

      final file = await ImageCompressionService.pickAndCompressImage(
        source: source,
        maxDimension: 1600,
        quality: 85,
        targetScreen: 'driver_doc_renewal',
        targetField: item.key,
        userId: widget.driverId,
      );
      if (file == null || !mounted) {
        setState(() => _busyKey = null);
        return;
      }

      final now = DateTime.now();
      final tomorrow = now.add(const Duration(days: 1));
      final pickedExpiry = await showDatePicker(
        context: context,
        initialDate: now.add(const Duration(days: 365)),
        firstDate: tomorrow,
        lastDate: now.add(const Duration(days: 365 * 10)),
        helpText: 'New Expiry Date — ${item.label}',
      );
      if (pickedExpiry == null || !mounted) {
        setState(() => _busyKey = null);
        return;
      }

      final storagePath = item.source == 'vehicle'
          ? 'vehicle_documents/${widget.driverId}/${item.key}_${now.millisecondsSinceEpoch}.jpg'
          : 'driver_onboarding/${widget.driverId}/renewal_${item.key}_${now.millisecondsSinceEpoch}.jpg';

      final bytes = await File(file.path).readAsBytes();
      final ref = FirebaseStorage.instance.ref().child(storagePath);
      await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
      final url = await ref.getDownloadURL();

      await FirebaseFunctions.instance
          .httpsCallable('submitDocumentRenewal')
          .call({
        'source': item.source,
        'docKey': item.key,
        'documentSlotKey': item.documentSlotKey ?? item.key,
        'vehicleId': item.vehicleId,
        'documentUrl': url,
        'expiresAt': pickedExpiry.toIso8601String(),
      });

      if (!mounted) return;
      setState(() => _busyKey = null);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${item.label} updated. Order status synced.'),
          backgroundColor: Colors.green.shade700,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyKey = null;
        _error = 'Could not upload replacement document. Please try again.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return DocumentComplianceLiveBuilder(
      driverId: widget.driverId,
      builder: (context, liveSummary) {
        final summary =
            liveSummary.items.isNotEmpty ? liveSummary : widget.initialSummary;
        final sorted = summary.items.toList()
          ..sort((a, b) => a.expiresAt.compareTo(b.expiresAt));

        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Document Expiry & Compliance',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                Text(
                  summary.isOrderReceivingPaused
                      ? 'New ride & delivery orders are paused until expired documents are renewed.'
                      : 'Upload renewed documents before their countdown hits 0 to stay online without interruption.',
                  style: TextStyle(
                    fontSize: 12,
                    color: summary.isOrderReceivingPaused
                        ? Colors.red.shade700
                        : Colors.grey.shade700,
                  ),
                ),
                if (summary.isAdminOverrideActive &&
                    (summary.adminOverrideReason ?? '').isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.indigo.shade50,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'Admin Override Active (${summary.adminOverrideBySeqId ?? "Staff"}): '
                      '${summary.adminOverrideReason}',
                      style: TextStyle(
                          fontSize: 12, color: Colors.indigo.shade900),
                    ),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(_error!, style: TextStyle(color: Colors.red.shade700)),
                ],
                const SizedBox(height: 12),
                for (final item in sorted)
                  Builder(builder: (_) {
                    final expired = item.isExpiredAt(summary.evaluatedAt);
                    final rem = item.remainingFrom(summary.evaluatedAt);
                    final soon = !expired && rem <= const Duration(days: 7);
                    final busy = _busyKey == item.key;

                    return Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: [
                            Icon(
                              expired
                                  ? Icons.error_outline
                                  : soon
                                      ? Icons.schedule
                                      : Icons.verified_outlined,
                              color: expired
                                  ? Colors.red.shade700
                                  : soon
                                      ? Colors.orange.shade800
                                      : Colors.green.shade700,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item.label,
                                    style: const TextStyle(
                                        fontWeight: FontWeight.bold),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    expired
                                        ? 'Expired on ${_formatDate(item.expiresAt)}'
                                        : 'Expires ${_formatDate(item.expiresAt)} (${DocumentComplianceSummary.formatCountdownBadge(rem)})',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: expired
                                          ? Colors.red.shade700
                                          : Colors.grey.shade700,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton.tonal(
                              onPressed:
                                  _busyKey != null ? null : () => _renewDocument(item),
                              child: busy
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2),
                                    )
                                  : const Text('Replace'),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
              ],
            ),
          ),
        );
      },
    );
  }
}
