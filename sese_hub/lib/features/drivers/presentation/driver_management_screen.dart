import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gmaps;
import 'package:google_maps_flutter_android/google_maps_flutter_android.dart';
import 'package:google_maps_flutter_platform_interface/google_maps_flutter_platform_interface.dart'
    show GoogleMapsFlutterPlatform;
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../auth/hub_session_guard.dart';
import '../../../widgets/ai_review_report_card.dart';
import '../../../widgets/flag_revoke_verification_dialog.dart';
import '../../../widgets/hub_sequential_id_text.dart';
import 'widgets/driver_readiness_admin_card.dart';

/// Driver Management Console & Real-Time Tracking for Sese Hub.
///
/// Features:
/// 1. Online / Offline / All Drivers filtering tabs with live driver counters.
/// 2. Real-time driver search by name, phone, email, or vehicle license plate.
/// 3. Profile & History Inspector: personal details, profile/selfie captures,
///    assigned vehicle details, ratings, and past ride/delivery history stream.
/// 4. Real-time Live Location Map Viewer: renders the driver's exact coordinates
///    on an interactive FlutterMap with Mapbox raster tiles, coordinates audit,
///    and external Google Maps deep-link navigation.
/// 5. Administrative Status Toggle: manually switch any driver between Online
///    and Offline with atomic server callable execution + Firestore fallback.
class DriverManagementScreen extends StatefulWidget {
  final FirebaseFirestore? firestore;

  const DriverManagementScreen({super.key, this.firestore});

  @override
  State<DriverManagementScreen> createState() => _DriverManagementScreenState();
}

class _DriverManagementScreenState extends State<DriverManagementScreen>
    with SingleTickerProviderStateMixin {
  FirebaseFirestore get _db => widget.firestore ?? FirebaseFirestore.instance;

  late final TabController _tabCtrl;
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    ensureFreshHubIdToken();
    _tabCtrl = TabController(length: 4, vsync: this);
  }

  @override
  void dispose() {
    _tabCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Stream<QuerySnapshot<Map<String, dynamic>>> _driversStream() {
    try {
      return _db.collection('drivers').snapshots();
    } catch (_) {
      return const Stream.empty();
    }
  }

  Future<void> _toggleDriverOnlineStatus({
    required String driverId,
    required String driverName,
    required bool currentIsOnline,
  }) async {
    final targetState = !currentIsOnline;
    final actionLabel = targetState ? 'Go ONLINE' : 'Go OFFLINE';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Manual Status Override: $actionLabel'),
        content: Text(
          'Are you sure you want to manually switch $driverName to '
          '${targetState ? "ONLINE" : "OFFLINE"}?\n\n'
          'This will synchronize server availability mirrors and push a status '
          'notification to the driver\'s device.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: targetState ? Colors.green.shade700 : Colors.red.shade700,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Confirm $actionLabel'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    try {
      // 1. Primary: Server callable with admin privilege and FCM dispatch
      try {
        final callable = FirebaseFunctions.instance.httpsCallable('hubSetDriverOnlineStatus', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
        await callable.call<Map<String, dynamic>>({
          'driverId': driverId,
          'isOnline': targetState,
          'reason': 'Manually updated from Sese Hub Driver Console',
        });
      } catch (funcErr) {
        debugPrint('hubSetDriverOnlineStatus callable failed, falling back to direct write: $funcErr');
        // 2. Fallback: Direct Firestore merge
        await _db.collection('drivers').doc(driverId).set(
          {
            'isOnline': targetState,
            'lastSeen': FieldValue.serverTimestamp(),
            'statusManuallyToggledAt': DateTime.now().toIso8601String(),
          },
          SetOptions(merge: true),
        );
        try {
          await _db.collection('driver_status').doc(driverId).set(
            {
              'driverId': driverId,
              'isOnline': targetState,
              'status': targetState ? 'active' : 'offline',
              'updatedAt': FieldValue.serverTimestamp(),
            },
            SetOptions(merge: true),
          );
        } catch (_) {}
      }

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '$driverName is now ${targetState ? "ONLINE" : "OFFLINE"}.',
          ),
          backgroundColor: targetState ? Colors.green.shade800 : Colors.grey.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      debugPrint('DriverManagementScreen updateDriverStatus error: $e');
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Unable to update driver status. Please try again.'),
        ),
      );
    }
  }

  static (double, double)? _extractLatLng(Map<String, dynamic> data) {
    for (final key in ['lastLocation', 'lastFix', 'location', 'currentLocation']) {
      final raw = data[key];
      if (raw is GeoPoint) return (raw.latitude, raw.longitude);
      if (raw is Map) {
        final lat = raw['lat'] ?? raw['latitude'];
        final lng = raw['lng'] ?? raw['longitude'];
        if (lat is num && lng is num) return (lat.toDouble(), lng.toDouble());
      }
    }
    final topLat = data['latitude'];
    final topLng = data['longitude'];
    if (topLat is num && topLng is num) {
      return (topLat.toDouble(), topLng.toDouble());
    }
    return null;
  }

  Widget _buildLiveOnlineDriversMap(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> onlineDrivers,
  ) {
    return _LiveOnlineDriversMapView(
      onlineDrivers: onlineDrivers,
      extractLatLng: _extractLatLng,
      onInspectDriver: (driverId, data) => _showDriverInspectorModal(context, driverId, data),
    );
  }

  void _showDriverLocationMap({
    required BuildContext context,
    String? driverId,
    required String driverName,
    required double lat,
    required double lng,
    required bool isOnline,
    String? plateNumber,
    DateTime? lastUpdated,
  }) {
    showDialog(
      context: context,
      builder: (ctx) => _LiveDriverMapDialog(
        db: _db,
        driverId: driverId,
        driverName: driverName,
        initialLat: lat,
        initialLng: lng,
        initialOnline: isOnline,
        plateNumber: plateNumber,
        lastUpdated: lastUpdated,
        extractLatLng: _extractLatLng,
        formatTime: _formatTime,
      ),
    );
  }

  static String _firstNonEmpty(Iterable<dynamic> values, [String fallback = '']) {
    for (final v in values) {
      final s = (v ?? '').toString().trim();
      if (s.isNotEmpty && s.toLowerCase() != 'null' && s.toLowerCase() != 'n/a') {
        return s;
      }
    }
    return fallback;
  }

  static String _composeName(Map<String, dynamic> m) {
    final parts = [m['firstName'], m['middleName'], m['lastName']]
        .map((e) => (e ?? '').toString().trim())
        .where((s) => s.isNotEmpty)
        .toList();
    return parts.join(' ');
  }

  void _showDriverInspectorModal(
    BuildContext context,
    String driverId,
    Map<String, dynamic> initialDriverData,
  ) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: _db.collection('drivers').doc(driverId).snapshots(),
        builder: (driverCtx, driverSnap) {
          final data = driverSnap.data?.data() ?? initialDriverData;
          return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: _db.collection('users').doc(driverId).snapshots(),
            builder: (userCtx, userSnap) {
              final userData = userSnap.data?.data() ?? const <String, dynamic>{};
              final userKycRaw = userData['kycData'];
              final userKyc = userKycRaw is Map
                  ? Map<String, dynamic>.from(userKycRaw)
                  : const <String, dynamic>{};

              final seqId = _firstNonEmpty([data['sequentialId'], userData['sequentialId']]);
              final fullName = _firstNonEmpty([
                data['fullName'],
                data['name'],
                _composeName(data),
                userData['fullName'],
                userData['name'],
                _composeName(userData),
                userKyc['fullName'],
                userData['displayName'],
              ], seqId.isNotEmpty ? 'Driver $seqId' : 'Driver (Pending ID)');

              final phone = _firstNonEmpty([
                data['phoneNumber'],
                data['phoneNumberE164'],
                data['phone'],
                userData['phoneNumber'],
                userData['phoneNumberE164'],
                userData['phone'],
              ], 'N/A');

              final email = _firstNonEmpty([
                data['email'],
                userData['email'],
                userKyc['email'],
              ], 'N/A');

              final idType = _firstNonEmpty([
                data['idType'],
                userData['idType'],
                userKyc['idType'],
              ]);
              final idNum = _firstNonEmpty([
                data['nationalIdentificationNumber'],
                data['ninNumber'],
                data['idNumber'],
                data['nin'],
                data['nationalId'],
                userData['nationalIdentificationNumber'],
                userData['ninNumber'],
                userData['idNumber'],
                userKyc['nationalIdentificationNumber'],
                userKyc['idNumber'],
              ]);
              final nin = idNum.isNotEmpty
                  ? (idType.isNotEmpty ? '$idType: $idNum' : 'NIN: $idNum')
                  : 'N/A';

              final licenseNo = _firstNonEmpty([
                data['driversLicenseNumber'],
                data['licenseNo'],
                data['licenseNumber'],
                idType.toLowerCase().contains('license') ? idNum : '',
              ]);

              final address = _firstNonEmpty([
                data['residentialAddress'],
                data['homeAddress'],
                data['address'],
                userData['residentialAddress'],
                userData['homeAddress'],
                userData['address'],
                userKyc['residentialAddress'],
              ], 'N/A');

              final photoUrl = _firstNonEmpty([
                resolveCanonicalPhotoUrl(data),
                resolveCanonicalPhotoUrl(userData),
              ]);

              final complianceNote = _firstNonEmpty([
                data['complianceNote'],
                userData['complianceNote'],
              ]);
              final rejectionReason = _firstNonEmpty([
                data['rejectionReason'],
                data['profileRejectionReason'],
                userData['rejectionReason'],
              ]);
              final verificationStatus =
                  (data['verificationStatus'] ?? 'pending').toString().toUpperCase();
              final isOnline = data['isOnline'] == true;
              final activePlate = _firstNonEmpty(
                [data['activePlateNumber'], data['licensePlate']],
                'None registered',
              );
              final activeVehicle = _firstNonEmpty([
                data['activeVehicleModel'],
                data['vehicleModel'],
                data['activeVehicleCategory'],
                data['initialVehicleType'],
              ], 'Vehicle');

              // Coordinates
              final coords = _extractLatLng(data);
              final lat = coords?.$1;
              final lng = coords?.$2;

              final createdAt = _parseDate(data['createdAt'] ?? userData['createdAt']);
              final lastSeen = _parseDate(data['lastSeen']);

              return StatefulBuilder(
                builder: (sheetContext, setModalState) => DraggableScrollableSheet(
                  initialChildSize: 0.88,
                  maxChildSize: 0.96,
                  expand: false,
                  builder: (_, scrollCtrl) => ListView(
                    controller: scrollCtrl,
                    padding: const EdgeInsets.all(20),
                    children: [
              // Header Card
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  UserAvatar(
                    photoUrl: photoUrl,
                    displayName: fullName,
                    radius: 36,
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                fullName,
                                style: const TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            if (verificationStatus == 'APPROVED' || verificationStatus == 'VERIFIED')
                              const Icon(Icons.verified, color: Colors.blue, size: 18),
                          ],
                        ),
                        const SizedBox(height: 4),
                        HubSequentialIdText(
                          collection: 'drivers',
                          docId: driverId,
                          knownSequentialId: data['sequentialId']?.toString(),
                          prefix: 'Driver ID: ',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          firestore: _db,
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: isOnline ? Colors.green.shade100 : Colors.grey.shade200,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: isOnline ? Colors.green.shade600 : Colors.grey.shade400,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  CircleAvatar(
                                    radius: 4,
                                    backgroundColor: isOnline ? Colors.green.shade700 : Colors.grey.shade600,
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    isOnline ? 'ONLINE' : 'OFFLINE',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                      color: isOnline ? Colors.green.shade900 : Colors.grey.shade800,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Builder(
                              builder: (_) {
                                final rawStatus = verificationStatus.toLowerCase();
                                final (String label, Color bg, Color border, Color fg) = switch (rawStatus) {
                                  'unverified_grace' => (
                                      'Unverified (Grace)',
                                      Colors.amber.shade50,
                                      Colors.amber.shade400,
                                      Colors.amber.shade900,
                                    ),
                                  'under_review_grace' => (
                                      'Under Review (24h Grace)',
                                      Colors.deepOrange.shade50,
                                      Colors.deepOrange.shade300,
                                      Colors.deepOrange.shade900,
                                    ),
                                  'human_review_pending' || 'pending_human_review' => (
                                      'Human Review Desk',
                                      Colors.blue.shade50,
                                      Colors.blue.shade300,
                                      Colors.blue.shade900,
                                    ),
                                  'rejected_awaiting_approval' || 'rejected' => (
                                      'Rejected — No Grace',
                                      Colors.red.shade50,
                                      Colors.red.shade300,
                                      Colors.red.shade900,
                                    ),
                                  'verified' || 'approved' => (
                                      'Verified',
                                      Colors.green.shade50,
                                      Colors.green.shade300,
                                      Colors.green.shade900,
                                    ),
                                  _ => (
                                      verificationStatus,
                                      Colors.blue.shade50,
                                      Colors.blue.shade300,
                                      Colors.blue.shade800,
                                    ),
                                };
                                final rawFlags = data[DriverVerification.fieldAiVerificationFlags] ??
                                    data[DriverVerification.fieldAiDetectedIssues];
                                final flagCount = rawFlags is List ? rawFlags.length : 0;
                                return Wrap(
                                  spacing: 6,
                                  runSpacing: 4,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                      decoration: BoxDecoration(
                                        color: bg,
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(color: border),
                                      ),
                                      child: Text(
                                        label,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          color: fg,
                                        ),
                                      ),
                                    ),
                                    if (flagCount > 0)
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: Colors.amber.shade100,
                                          borderRadius: BorderRadius.circular(12),
                                          border: Border.all(color: Colors.amber.shade600),
                                        ),
                                        child: Text(
                                          'AI Flags: $flagCount',
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.bold,
                                            color: Colors.amber.shade900,
                                          ),
                                        ),
                                      ),
                                  ],
                                );
                              },
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),

              // Quick Actions Row
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      icon: Icon(
                        isOnline ? Icons.power_settings_new : Icons.flash_on,
                        color: isOnline ? Colors.red.shade700 : Colors.green.shade700,
                      ),
                      label: Text(
                        isOnline ? 'Set Offline' : 'Set Online',
                        style: TextStyle(
                          color: isOnline ? Colors.red.shade700 : Colors.green.shade700,
                        ),
                      ),
                      onPressed: () async {
                        Navigator.of(ctx).pop();
                        await _toggleDriverOnlineStatus(
                          driverId: driverId,
                          driverName: fullName,
                          currentIsOnline: isOnline,
                        );
                      },
                    ),
                  ),
                  if (lat != null && lng != null) ...[
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        icon: const Icon(Icons.location_on),
                        label: const Text('Live Map'),
                        onPressed: () {
                          _showDriverLocationMap(
                            context: context,
                            driverId: driverId,
                            driverName: fullName,
                            lat: lat,
                            lng: lng,
                            isOnline: isOnline,
                            plateNumber: activePlate,
                            lastUpdated: lastSeen,
                          );
                        },
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),
              DriverReadinessAdminCard(
                driverId: driverId,
                driverName: fullName,
                driverData: data,
              ),
              AiReviewReportCard(data: data, expandable: true),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  icon: Icon(Icons.policy_outlined, color: Colors.amber.shade900),
                  label: Text(
                    'Flag Compliance / Revoke Verification',
                    style: TextStyle(color: Colors.amber.shade900),
                  ),
                  onPressed: () async {
                    Navigator.of(ctx).pop();
                    await showFlagOrRevokeVerificationDialog(
                      context,
                      targetCollection: 'drivers',
                      targetUid: driverId,
                      displayName: fullName,
                      existingNote: complianceNote.isNotEmpty
                          ? complianceNote
                          : rejectionReason,
                    );
                  },
                ),
              ),
              const SizedBox(height: 16),

              buildComplianceNoticeCard(
                context,
                complianceNote: complianceNote,
                rejectionReason: rejectionReason,
              ),
              PendingProfileUpdatesCard(
                targetCollection: 'drivers',
                targetUid: driverId,
                liveData: data,
              ),
              PendingDocumentRenewalsCard(
                driverId: driverId,
                driverData: data,
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Personal & Contact Details',
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                      ),
                      const SizedBox(height: 10),
                      if ((data['sequentialId'] ?? '').toString().isNotEmpty)
                        _detailRow(Icons.tag, 'Driver ID (Referral Code)', (data['sequentialId'] ?? '').toString()),
                      _detailRow(Icons.phone, 'Phone', phone, action: () async {
                        final uri = Uri(scheme: 'tel', path: phone);
                        if (await canLaunchUrl(uri)) await launchUrl(uri);
                      }),
                      _detailRow(Icons.email, 'Email', email, action: () async {
                        final uri = Uri(scheme: 'mailto', path: email);
                        if (await canLaunchUrl(uri)) await launchUrl(uri);
                      }),
                      _detailRow(Icons.badge, 'Gov ID / NIN', nin),
                      _detailRow(
                        Icons.credit_card,
                        "Driver's License No",
                        licenseNo.isNotEmpty ? licenseNo : 'N/A',
                      ),
                      _detailRow(
                        Icons.directions_car_outlined,
                        'Registered Vehicle Type',
                        (data['vehicleType'] ??
                                    data['initialVehicleType'] ??
                                    activeVehicle)
                                .toString()
                                .trim()
                                .isNotEmpty
                            ? (data['vehicleType'] ??
                                    data['initialVehicleType'] ??
                                    activeVehicle)
                                .toString()
                                .trim()
                            : 'N/A',
                      ),
                      _detailRow(Icons.home, 'Residential Address', address),
                      _detailRow(Icons.directions_car, 'Active Vehicle', '$activeVehicle ($activePlate)'),
                      if (createdAt != null)
                        _detailRow(Icons.calendar_today, 'Member Since', _formatDate(createdAt)),
                      if (lastSeen != null)
                        _detailRow(Icons.access_time, 'Last Seen / Pinged', _formatTime(lastSeen)),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),

              // Document Expiry & Admin Override Section
              _buildDocumentComplianceAdminCard(
                context: context,
                sheetContext: ctx,
                driverId: driverId,
                driverName: fullName,
                driverData: data,
              ),
              const SizedBox(height: 16),

              // Past Rides & Delivery History Section
              Row(
                children: [
                  const Icon(Icons.history, size: 20),
                  const SizedBox(width: 8),
                  const Text(
                    'Trip & Delivery History',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                  ),
                  const Spacer(),
                  Text(
                    'Recent trips',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),

              // Trip History Stream
              StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                stream: _db
                    .collection('trips')
                    .where('driverId', isEqualTo: driverId)
                    .limit(20)
                    .snapshots(),
                builder: (context, tripSnap) {
                  if (tripSnap.hasError) {
                    return Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text('Failed to load trips: ${tripSnap.error}'),
                    );
                  }
                  if (tripSnap.connectionState == ConnectionState.waiting && !tripSnap.hasData) {
                    return const SeseListSkeleton(itemCount: 3);
                  }

                  final tripDocs = (tripSnap.data?.docs ?? []).toList()
                    ..sort((a, b) {
                      final at = _parseMillis(a.data()['createdAt']) ?? 0;
                      final bt = _parseMillis(b.data()['createdAt']) ?? 0;
                      return bt.compareTo(at);
                    });

                  if (tripDocs.isEmpty) {
                    return Container(
                      padding: const EdgeInsets.all(20),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.3),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        children: [
                          Icon(Icons.route_outlined, size: 36, color: Colors.grey.shade400),
                          const SizedBox(height: 6),
                          const Text(
                            'No recorded trips or deliveries for this driver yet.',
                            style: TextStyle(color: Colors.grey, fontSize: 13),
                          ),
                        ],
                      ),
                    );
                  }

                  return Column(
                    children: tripDocs.map((td) {
                      final t = td.data();
                      final tripId = td.id;
                      final status = (t['status'] ?? 'unknown').toString().toUpperCase();
                      final fareMap = t['fare'] is Map ? Map<String, dynamic>.from(t['fare'] as Map) : null;
                      final rawFare = fareMap?['totalFare'] ?? fareMap?['finalFare'] ?? t['fareAmount'] ?? 0;
                      final fare = (rawFare is num) ? rawFare.toDouble() : 0.0;
                      final pickupMap = t['pickup'] is Map ? Map<String, dynamic>.from(t['pickup'] as Map) : null;
                      final dropoffMap = t['dropoff'] is Map ? Map<String, dynamic>.from(t['dropoff'] as Map) : null;
                      final customerMap = t['customer'] is Map ? Map<String, dynamic>.from(t['customer'] as Map) : null;
                      final pickup = (pickupMap?['address'] ?? t['pickupAddress'] ?? 'Pickup').toString();
                      final dropoff = (dropoffMap?['address'] ?? t['dropoffAddress'] ?? 'Dropoff').toString();
                      final date = _parseDate(t['createdAt']);
                      final customerName = (customerMap?['name'] ?? t['customerName'] ?? t['userName'] ?? 'Customer').toString();

                      return Card(
                        margin: const EdgeInsets.symmetric(vertical: 5),
                        child: ListTile(
                          dense: true,
                          title: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: _statusColor(status).withValues(alpha: 0.15),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  status.replaceAll('_', ' '),
                                  style: TextStyle(
                                    color: _statusColor(status),
                                    fontWeight: FontWeight.bold,
                                    fontSize: 10,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'ID: ${tripId.length > 8 ? tripId.substring(0, 8) : tripId}',
                                  style: const TextStyle(fontWeight: FontWeight.bold),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Text(
                                '₦${fare.toStringAsFixed(2)}',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF10B981),
                                ),
                              ),
                            ],
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SizedBox(height: 4),
                              Text('👤 $customerName • ${date != null ? _formatDate(date) : ""}'),
                              Text('📍 $pickup → $dropoff', maxLines: 1, overflow: TextOverflow.ellipsis),
                            ],
                          ),
                        ),
                      );
                    }).toList(),
                  );
                },
              ),
            ],
          ),
        ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _detailRow(IconData icon, String label, String val, {VoidCallback? action}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(icon, size: 16, color: Colors.grey.shade600),
          const SizedBox(width: 8),
          Text('$label: ', style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
          Expanded(
            child: Text(
              val,
              style: TextStyle(
                fontSize: 13,
                color: action != null ? Colors.blue.shade700 : null,
                decoration: action != null ? TextDecoration.underline : null,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (action != null)
            InkWell(
              onTap: action,
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 4),
                child: Icon(Icons.arrow_outward, size: 14, color: Colors.blue),
              ),
            ),
        ],
      ),
    );
  }

  Color _statusColor(String status) {
    switch (status) {
      case 'COMPLETED':
        return Colors.green.shade700;
      case 'CANCELLED':
        return Colors.red.shade700;
      case 'IN_PROGRESS':
      case 'DRIVER_ARRIVED':
      case 'DRIVER_ARRIVING':
      case 'DRIVER_ACCEPTED':
        return Colors.blue.shade700;
      default:
        return Colors.amber.shade800;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Driver Management & Live Tracking'),
        bottom: TabBar(
          controller: _tabCtrl,
          isScrollable: true,
          tabs: const [
            Tab(icon: Icon(Icons.people_outline), text: 'All Drivers'),
            Tab(icon: Icon(Icons.circle, color: Colors.green, size: 12), text: 'Online Drivers'),
            Tab(icon: Icon(Icons.circle, color: Colors.grey, size: 12), text: 'Offline Drivers'),
            Tab(icon: Icon(Icons.map_outlined, color: Colors.blue), text: 'Live Map'),
          ],
        ),
      ),
      body: Column(
        children: [
          // Search Bar
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _searchCtrl,
              decoration: InputDecoration(
                hintText: 'Search drivers by name, phone, email, plate...',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _searchQuery.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _searchQuery = '');
                        },
                      )
                    : null,
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onChanged: (v) => setState(() => _searchQuery = v.trim().toLowerCase()),
            ),
          ),

          // Tab Content
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: _driversStream(),
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting && !snapshot.hasData) {
                  return const SeseListSkeleton(itemCount: 5);
                }
                if (snapshot.hasError) {
                  if (isHubSessionExpiredError(snapshot.error)) {
                    return const HubSessionExpiredView(contextLabel: 'drivers');
                  }
                  return Center(child: Text('Failed to load drivers: ${FriendlyErrorMapper.format(snapshot.error)}'));
                }

                final docs = snapshot.data?.docs ?? [];
                final allDrivers = docs.map((d) => d).toList();

                // Apply search filter
                final filtered = allDrivers.where((d) {
                  if (_searchQuery.isEmpty) return true;
                  final data = d.data();
                  final name = (data['fullName'] ?? data['name'] ?? '').toString().toLowerCase();
                  final phone = (data['phoneNumber'] ?? data['phone'] ?? '').toString().toLowerCase();
                  final email = (data['email'] ?? '').toString().toLowerCase();
                  final plate = (data['activePlateNumber'] ?? data['licensePlate'] ?? '').toString().toLowerCase();
                  return name.contains(_searchQuery) ||
                      phone.contains(_searchQuery) ||
                      email.contains(_searchQuery) ||
                      plate.contains(_searchQuery);
                }).toList();

                final onlineDrivers = filtered.where((d) => d.data()['isOnline'] == true).toList();
                final offlineDrivers = filtered.where((d) => d.data()['isOnline'] != true).toList();

                return TabBarView(
                  controller: _tabCtrl,
                  children: [
                    _buildDriverList(filtered),
                    _buildDriverList(onlineDrivers, emptyMsg: 'No online drivers right now.'),
                    _buildDriverList(offlineDrivers, emptyMsg: 'No offline drivers found.'),
                    _buildLiveOnlineDriversMap(onlineDrivers),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDriverList(List<QueryDocumentSnapshot<Map<String, dynamic>>> drivers, {String? emptyMsg}) {
    if (drivers.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.person_off_outlined, size: 48, color: Colors.grey),
            const SizedBox(height: 12),
            Text(
              emptyMsg ?? 'No drivers match your criteria.',
              style: const TextStyle(color: Colors.grey, fontSize: 14),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      itemCount: drivers.length,
      itemBuilder: (context, index) {
        final doc = drivers[index];
        final data = doc.data();
        final driverId = doc.id;
        final seqId = _firstNonEmpty([data['sequentialId']]);
        final name = _firstNonEmpty([
          data['fullName'],
          data['name'],
          _composeName(data),
        ], seqId.isNotEmpty ? 'Driver $seqId' : 'Driver (Pending ID)');
        final phone = _firstNonEmpty([
          data['phoneNumber'],
          data['phoneNumberE164'],
          data['phone'],
        ], 'N/A');
        final photoUrl = resolveCanonicalPhotoUrl(data);
        final isOnline = data['isOnline'] == true;
        final plate = (data['activePlateNumber'] ?? data['licensePlate'] ?? '').toString();
        final vehicleModel = (data['activeVehicleModel'] ?? data['vehicleModel'] ?? '').toString();

        // Location coordinates
        final coords = _extractLatLng(data);
        final lat = coords?.$1;
        final lng = coords?.$2;

        return Card(
          margin: const EdgeInsets.symmetric(vertical: 6),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _showDriverInspectorModal(context, driverId, data),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  UserAvatar(photoUrl: photoUrl, displayName: name, radius: 26),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                name,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 15,
                                  ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if ((data['sequentialId'] ?? '').toString().isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                                decoration: BoxDecoration(
                                  color: Colors.blue.shade50,
                                  borderRadius: BorderRadius.circular(4),
                                  border: Border.all(color: Colors.blue.shade300),
                                ),
                                child: Text(
                                  (data['sequentialId'] ?? '').toString(),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.blue.shade800,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(width: 8),
                            // Online/Offline pill
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: isOnline ? Colors.green.shade50 : Colors.grey.shade100,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: isOnline ? Colors.green.shade600 : Colors.grey.shade400,
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  CircleAvatar(
                                    radius: 3.5,
                                    backgroundColor: isOnline ? Colors.green.shade700 : Colors.grey.shade600,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    isOnline ? 'ONLINE' : 'OFFLINE',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                      color: isOnline ? Colors.green.shade900 : Colors.grey.shade800,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text('📞 $phone • ${plate.isNotEmpty ? plate : "No vehicle"}'),
                        if (vehicleModel.isNotEmpty)
                          Text(
                            '🚗 $vehicleModel',
                            style: TextStyle(
                              fontSize: 12,
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                            ),
                          ),
                        const SizedBox(height: 4),
                        DriverReadinessStatusChip(driverData: data),
                      ],
                    ),
                  ),

                  // Actions
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (lat != null && lng != null)
                        IconButton(
                          icon: const Icon(Icons.location_on, color: Colors.blue),
                          tooltip: 'View Live Location',
                          onPressed: () {
                            _showDriverLocationMap(
                              context: context,
                              driverId: driverId,
                              driverName: name,
                              lat: lat,
                              lng: lng,
                              isOnline: isOnline,
                              plateNumber: plate,
                            );
                          },
                        ),
                      IconButton(
                        icon: Icon(
                          isOnline ? Icons.toggle_on : Icons.toggle_off,
                          size: 30,
                          color: isOnline ? Colors.green.shade700 : Colors.grey,
                        ),
                        tooltip: isOnline ? 'Switch to Offline' : 'Switch to Online',
                        onPressed: () {
                          _toggleDriverOnlineStatus(
                            driverId: driverId,
                            driverName: name,
                            currentIsOnline: isOnline,
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  static DateTime? _parseDate(dynamic val) {
    if (val == null) return null;
    if (val is DateTime) return val;
    if (val is int) return DateTime.fromMillisecondsSinceEpoch(val);
    if (val is String) return DateTime.tryParse(val);
    try {
      final dynamic dyn = val;
      return dyn.toDate() as DateTime?;
    } catch (_) {
      return null;
    }
  }

  static int? _parseMillis(dynamic val) {
    if (val == null) return null;
    if (val is num) return val.toInt();
    if (val is String) {
      final dt = DateTime.tryParse(val);
      if (dt != null) return dt.millisecondsSinceEpoch;
    }
    try {
      final dynamic dyn = val;
      final dt = dyn.toDate() as DateTime;
      return dt.millisecondsSinceEpoch;
    } catch (_) {
      return null;
    }
  }

  static String _formatDate(DateTime dt) {
    return '${dt.day}/${dt.month}/${dt.year}';
  }

  static String _formatTime(DateTime dt) {
    final h = dt.hour.toString().padLeft(2, '0');
    final m = dt.minute.toString().padLeft(2, '0');
    return '${dt.day}/${dt.month} $h:$m';
  }

  Widget _buildDocumentComplianceAdminCard({
    required BuildContext context,
    required BuildContext sheetContext,
    required String driverId,
    required String driverName,
    required Map<String, dynamic> driverData,
  }) {
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _db.collection('drivers').doc(driverId).snapshots(),
      builder: (context, driverSnap) {
        final liveDriverData = driverSnap.data?.data() ?? driverData;
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: _db
              .collection('drivers')
              .doc(driverId)
              .collection('vehicles')
              .limit(20)
              .snapshots(),
          builder: (context, fleetSnap) {
            final vehicles = (fleetSnap.data?.docs ?? const [])
                .map((d) => VehicleModel.fromMap(d.data(), id: d.id))
                .toList(growable: false);
            final summary = DocumentComplianceSummary.evaluate(
              driverData: liveDriverData,
              vehicles: vehicles,
            );

            return Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          summary.isOrderReceivingPaused
                              ? Icons.pause_circle_filled
                              : summary.isAdminOverrideActive
                                  ? Icons.verified_user
                                  : Icons.fact_check_outlined,
                          color: summary.isOrderReceivingPaused
                              ? Colors.red.shade700
                              : summary.isAdminOverrideActive
                                  ? Colors.indigo.shade700
                                  : Colors.green.shade700,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            'Document Expiries & Dispatch Override',
                            style: TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 14),
                          ),
                        ),
                        if (summary.isOrderReceivingPaused)
                          Chip(
                            label: const Text('ORDERS PAUSED',
                                style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.white)),
                            backgroundColor: Colors.red.shade700,
                            visualDensity: VisualDensity.compact,
                          )
                        else if (summary.isAdminOverrideActive)
                          Chip(
                            label: const Text('OVERRIDE ACTIVE',
                                style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.white)),
                            backgroundColor: Colors.indigo.shade700,
                            visualDensity: VisualDensity.compact,
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (summary.items.isEmpty)
                      const Text(
                        'No expiring documents recorded yet.',
                        style: TextStyle(fontSize: 12, color: Colors.grey),
                      )
                    else
                      for (final item in summary.items)
                        Builder(builder: (_) {
                          final expired = item.isExpiredAt(summary.evaluatedAt);
                          final rem = item.remainingFrom(summary.evaluatedAt);
                          final soon =
                              !expired && rem <= const Duration(days: 7);
                          final docUrl = (item.documentUrl ?? '').trim();
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      expired
                                          ? Icons.error_outline
                                          : soon
                                              ? Icons.schedule
                                              : Icons.check_circle_outline,
                                      size: 16,
                                      color: expired
                                          ? Colors.red.shade700
                                          : soon
                                              ? Colors.orange.shade800
                                              : Colors.green.shade700,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        item.label,
                                        style: const TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w500),
                                      ),
                                    ),
                                    Text(
                                      '${_formatDate(item.expiresAt)}${expired ? " (EXPIRED)" : ""}',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: expired
                                            ? Colors.red.shade700
                                            : soon
                                                ? Colors.orange.shade800
                                                : Colors.grey.shade700,
                                      ),
                                    ),
                                  ],
                                ),
                                if (docUrl.isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Padding(
                                    padding: const EdgeInsets.only(left: 24),
                                    child: CachedDocumentThumbnailChip(
                                      imageUrl: docUrl,
                                      label: 'View ${item.label}',
                                      title: '$driverName — ${item.label}',
                                      fallbackIcon: Icons.badge_outlined,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          );
                        }),
                    // Uploaded KYC, License, Renewal & Vehicle Documents
                    Builder(builder: (_) {
                      final driverDocChips = <Widget>[];
                      void addDoc(String label, dynamic rawUrl, IconData icon) {
                        final u = (rawUrl ?? '').toString().trim();
                        if (u.isEmpty) return;
                        driverDocChips.add(
                          CachedDocumentThumbnailChip(
                            imageUrl: u,
                            label: label,
                            title: '$driverName — $label',
                            fallbackIcon: icon,
                          ),
                        );
                      }

                      addDoc('ID Front', liveDriverData['idFrontUrl'], Icons.badge_outlined);
                      addDoc('ID Back', liveDriverData['idBackUrl'], Icons.badge_outlined);
                      addDoc(
                        "Driver's License Front",
                        liveDriverData['driversLicenseFrontUrl'] ??
                            liveDriverData['driverLicenseFrontUrl'] ??
                            liveDriverData['driverLicenseUrl'],
                        Icons.credit_card_outlined,
                      );
                      addDoc(
                        "Driver's License Back",
                        liveDriverData['driversLicenseBackUrl'] ??
                            liveDriverData['driverLicenseBackUrl'],
                        Icons.credit_card_outlined,
                      );
                      addDoc(
                        'Live Selfie',
                        liveDriverData['selfieUrl'] ?? liveDriverData['photoUrl'],
                        Icons.photo_camera_outlined,
                      );
                      addDoc('Pending Photo', liveDriverData['pendingPhotoUrl'], Icons.camera_alt_outlined);
                      addDoc("License Renewal", liveDriverData['licenseRenewalUrl'], Icons.credit_card_outlined);
                      addDoc('Inspection Renewal', liveDriverData['inspectionRenewalUrl'], Icons.fact_check_outlined);
                      addDoc('Insurance Renewal', liveDriverData['insuranceRenewalUrl'], Icons.verified_user_outlined);

                      final vehicleDocChips = <Widget>[];
                      for (final v in vehicles) {
                        if (v.lifecycleStatus == VehicleLifecycleStatus.archived ||
                            v.isDeletionRequested) {
                          continue;
                        }
                        final reqSlots =
                            VehicleDocumentRequirements.forCategory(v.category).slots;
                        final labelMap = {for (final s in reqSlots) s.key: s.label};
                        final tag = v.licensePlate.isNotEmpty ? v.licensePlate : v.displayTitle;
                        for (final entry in v.documents.entries) {
                          final u = entry.value.trim();
                          if (u.isEmpty) continue;
                          final docLabel = labelMap[entry.key] ?? entry.key;
                          vehicleDocChips.add(
                            CachedDocumentThumbnailChip(
                              imageUrl: u,
                              label: '$docLabel ($tag)',
                              title: '$driverName — $docLabel ($tag)',
                              fallbackIcon: Icons.directions_car_outlined,
                            ),
                          );
                        }
                      }

                      if (driverDocChips.isEmpty && vehicleDocChips.isEmpty) {
                        return const SizedBox.shrink();
                      }
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Divider(height: 20),
                          const Text(
                            'Uploaded Licenses & Documents',
                            style: TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 13),
                          ),
                          if (driverDocChips.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: driverDocChips,
                            ),
                          ],
                          if (vehicleDocChips.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            const Text(
                              'Vehicle Documents & Inspection Photos',
                              style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 12,
                                  color: Colors.black87),
                            ),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: vehicleDocChips,
                            ),
                          ],
                        ],
                      );
                    }),
                    if (summary.isAdminOverrideActive &&
                        (summary.adminOverrideReason ?? '').isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Override Reason (${summary.adminOverrideBySeqId ?? "Staff"}): ${summary.adminOverrideReason}'
                        '${summary.adminOverrideExpiresAt != null ? " • Until ${_formatTime(summary.adminOverrideExpiresAt!)}" : ""}',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.indigo.shade800,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerRight,
                      child: OutlinedButton.icon(
                        icon: Icon(summary.isAdminOverrideActive
                            ? Icons.lock_reset
                            : Icons.admin_panel_settings_outlined),
                        label: Text(summary.isAdminOverrideActive
                            ? 'Revoke Document Override'
                            : 'Grant Document Override'),
                        onPressed: () => _showDocumentOverrideDialog(
                          context: sheetContext,
                          driverId: driverId,
                          driverName: driverName,
                          currentlyEnabled: summary.isAdminOverrideActive,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _showDocumentOverrideDialog({
    required BuildContext context,
    required String driverId,
    required String driverName,
    required bool currentlyEnabled,
  }) async {
    final reasonCtrl = TextEditingController();
    int? durationHours = currentlyEnabled ? null : 72;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text(currentlyEnabled
              ? 'Revoke Document Override'
              : 'Grant Document Override'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                currentlyEnabled
                    ? 'Revoking override for $driverName will pause receiving orders if any required document is expired.'
                    : 'Allow $driverName to continue receiving orders despite an expired document. An audit log will be recorded.',
                style: const TextStyle(fontSize: 13),
              ),
              if (!currentlyEnabled) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: reasonCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Audit Reason *',
                    hintText: 'e.g. Physical renewal receipt verified in Hub',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<int?>(
                  initialValue: durationHours,
                  decoration: const InputDecoration(
                    labelText: 'Override Duration',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 24, child: Text('24 Hours')),
                    DropdownMenuItem(value: 72, child: Text('72 Hours (3 Days)')),
                    DropdownMenuItem(value: 168, child: Text('7 Days')),
                    DropdownMenuItem(value: null, child: Text('Until Revoked')),
                  ],
                  onChanged: (v) => setDialogState(() => durationHours = v),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                if (!currentlyEnabled && reasonCtrl.text.trim().length < 3) {
                  ScaffoldMessenger.of(ctx).showSnackBar(
                    const SnackBar(
                        content: Text('Enter an audit reason (min 3 chars).')),
                  );
                  return;
                }
                Navigator.of(ctx).pop(true);
              },
              child: Text(currentlyEnabled ? 'Revoke' : 'Approve Override'),
            ),
          ],
        ),
      ),
    );

    if (confirmed != true || !context.mounted) {
      reasonCtrl.dispose();
      return;
    }

    try {
      await FirebaseFunctions.instance
          .httpsCallable('setDriverDocumentOverride', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
          .call({
        'driverId': driverId,
        'enabled': !currentlyEnabled,
        'reason': reasonCtrl.text.trim(),
        'durationHours': ?durationHours,
      });
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(currentlyEnabled
                ? 'Document override revoked for $driverName.'
                : 'Document override enabled for $driverName.'),
            backgroundColor: Colors.green.shade800,
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(FriendlyErrorMapper.format(e)),
            backgroundColor: Colors.red.shade800,
          ),
        );
      }
    } finally {
      reasonCtrl.dispose();
    }
  }
}

class _LiveOnlineDriversMapView extends StatefulWidget {
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> onlineDrivers;
  final (double, double)? Function(Map<String, dynamic>) extractLatLng;
  final void Function(String driverId, Map<String, dynamic> data) onInspectDriver;

  const _LiveOnlineDriversMapView({
    required this.onlineDrivers,
    required this.extractLatLng,
    required this.onInspectDriver,
  });

  @override
  State<_LiveOnlineDriversMapView> createState() =>
      _LiveOnlineDriversMapViewState();
}

class _LiveOnlineDriversMapViewState extends State<_LiveOnlineDriversMapView> {
  final MapController _mapController = MapController();
  gmaps.GoogleMapController? _googleMapController;
  QueryDocumentSnapshot<Map<String, dynamic>>? _selectedDriver;
  StreamSubscription<ApiKeysConfig>? _apiKeysSub;
  StreamSubscription<RemoteKeysConfig>? _remoteKeysSub;

  @override
  void initState() {
    super.initState();
    _ensureLiveMapConfigSync();
  }

  void _ensureLiveMapConfigSync() {
    final ctrl = MapConfigController.instance;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      final impl = GoogleMapsFlutterPlatform.instance;
      if (impl is GoogleMapsFlutterAndroid) {
        impl.useAndroidViewSurface = true;
        unawaited(
          impl
              .initializeWithRenderer(AndroidMapRenderer.latest)
              .catchError((_) => AndroidMapRenderer.latest),
        );
      }
    }
    try {
      _apiKeysSub = const ApiKeysService().streamApiKeys().listen(
        (cfg) => ctrl.applyApiKeysConfig(cfg),
        onError: (_) {},
      );
      _remoteKeysSub = const RemoteKeysService().streamRemoteKeys().listen(
        (cfg) => ctrl.applyRemoteKeysConfig(cfg),
        onError: (_) {},
      );
    } catch (_) {
      // Safe no-op when Firestore is not initialized in tests.
    }
  }

  @override
  void dispose() {
    _apiKeysSub?.cancel();
    _remoteKeysSub?.cancel();
    _googleMapController?.dispose();
    _mapController.dispose();
    super.dispose();
  }

  bool _shouldUseGoogleMaps(GlobalMapConfig cfg) {
    final ctrl = MapConfigController.instance;
    final activeProvider = ctrl.effectiveProviderTypeOrNull;
    if (activeProvider == MapProviderType.google && !ctrl.isGoogleFallbackActive) {
      return true;
    }
    if (activeProvider == null && cfg.isGoogle && !ctrl.isGoogleFallbackActive) {
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final positioned = <({QueryDocumentSnapshot<Map<String, dynamic>> doc, LatLng point})>[];
    for (final doc in widget.onlineDrivers) {
      final coords = widget.extractLatLng(doc.data());
      if (coords != null) {
        positioned.add((doc: doc, point: LatLng(coords.$1, coords.$2)));
      }
    }

    if (positioned.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.location_off_outlined, size: 48, color: Colors.grey),
            SizedBox(height: 12),
            Text(
              'No online drivers with active GPS coordinates.',
              style: TextStyle(color: Colors.grey, fontWeight: FontWeight.w500),
            ),
          ],
        ),
      );
    }

    final initialCenter = positioned.first.point;

    return ValueListenableBuilder<GlobalMapConfig>(
      valueListenable: MapConfigController.instance.configNotifier,
      builder: (context, cfg, _) {
        final useGoogle = _shouldUseGoogleMaps(cfg);
        final mapboxTileUrl =
            !useGoogle ? cfg.resolveMapboxTileUrl() : '';
        final useMapbox = !useGoogle && mapboxTileUrl.isNotEmpty;
        final tileUrl = useMapbox
            ? mapboxTileUrl
            : 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
        final providerLabel = useGoogle
            ? 'Google Maps'
            : (useMapbox ? 'Mapbox' : 'OpenStreetMap');

        return Stack(
          children: [
            if (useGoogle)
              gmaps.GoogleMap(
                key: const ValueKey('hub_live_drivers_google_map'),
                initialCameraPosition: gmaps.CameraPosition(
                  target: gmaps.LatLng(
                    initialCenter.latitude,
                    initialCenter.longitude,
                  ),
                  zoom: 12.5,
                ),
                myLocationEnabled: false,
                myLocationButtonEnabled: false,
                zoomControlsEnabled: true,
                mapToolbarEnabled: false,
                onMapCreated: (controller) {
                  _googleMapController = controller;
                },
                onTap: (_) => setState(() => _selectedDriver = null),
                markers: positioned.map((entry) {
                  final d = entry.doc.data();
                  final name =
                      (d['fullName'] ?? d['name'] ?? 'Driver').toString();
                  final seqId = (d['sequentialId'] ?? '').toString().trim();
                  final plate = (d['activePlateNumber'] ??
                          d['licensePlate'] ??
                          '')
                      .toString()
                      .trim();
                  final isSelected = _selectedDriver?.id == entry.doc.id;
                  return gmaps.Marker(
                    markerId: gmaps.MarkerId(entry.doc.id),
                    position: gmaps.LatLng(
                      entry.point.latitude,
                      entry.point.longitude,
                    ),
                    icon: gmaps.BitmapDescriptor.defaultMarkerWithHue(
                      isSelected
                          ? gmaps.BitmapDescriptor.hueAzure
                          : gmaps.BitmapDescriptor.hueGreen,
                    ),
                    infoWindow: gmaps.InfoWindow(
                      title: seqId.isNotEmpty ? '$seqId • $name' : name,
                      snippet: plate.isNotEmpty ? plate : 'Online Driver',
                    ),
                    onTap: () {
                      setState(() => _selectedDriver = entry.doc);
                      _googleMapController?.animateCamera(
                        gmaps.CameraUpdate.newLatLngZoom(
                          gmaps.LatLng(
                            entry.point.latitude,
                            entry.point.longitude,
                          ),
                          15.0,
                        ),
                      );
                    },
                  );
                }).toSet(),
              )
            else
              FlutterMap(
                mapController: _mapController,
                options: MapOptions(
                  initialCenter: initialCenter,
                  initialZoom: 12.5,
                  interactionOptions: const InteractionOptions(
                    flags: InteractiveFlag.all,
                  ),
                  onTap: (_, _) => setState(() => _selectedDriver = null),
                ),
                children: [
                  TileLayer(
                    urlTemplate: tileUrl,
                    subdomains:
                        useMapbox ? const ['a', 'b', 'c', 'd'] : const [],
                    userAgentPackageName: 'com.sesetech.sese_hub',
                    retinaMode: useMapbox && cfg.hasValidMapboxToken,
                  ),
                  MarkerLayer(
                    markers: positioned.map((entry) {
                      final d = entry.doc.data();
                      final name =
                          (d['fullName'] ?? d['name'] ?? 'Driver').toString();
                      final seqId =
                          (d['sequentialId'] ?? '').toString().trim();
                      final isSelected = _selectedDriver?.id == entry.doc.id;
                      return Marker(
                        point: entry.point,
                        width: 110,
                        height: 64,
                        child: GestureDetector(
                          onTap: () {
                            setState(() => _selectedDriver = entry.doc);
                            _mapController.move(entry.point, 15.0);
                          },
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: isSelected
                                      ? Colors.blue.shade800
                                      : Colors.green.shade800,
                                  borderRadius: BorderRadius.circular(8),
                                  boxShadow: const [
                                    BoxShadow(
                                        color: Colors.black26, blurRadius: 4)
                                  ],
                                ),
                                child: Text(
                                  seqId.isNotEmpty
                                      ? seqId
                                      : name.split(' ').first,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Icon(
                                Icons.directions_car_filled,
                                size: isSelected ? 34 : 28,
                                color: isSelected
                                    ? Colors.blue.shade700
                                    : Colors.green.shade700,
                              ),
                            ],
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            Positioned(
              top: 12,
              left: 12,
              right: 12,
              child: Row(
                children: [
                  Card(
                    elevation: 3,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      child: Text(
                        'Online Drivers on Map: ${positioned.length}',
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Card(
                    elevation: 2,
                    color: useGoogle
                        ? Colors.blue.shade50
                        : Colors.teal.shade50,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 7),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            useGoogle ? Icons.map : Icons.layers,
                            size: 14,
                            color: useGoogle
                                ? Colors.blue.shade800
                                : Colors.teal.shade800,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            providerLabel,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: useGoogle
                                  ? Colors.blue.shade900
                                  : Colors.teal.shade900,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (_selectedDriver != null)
              Positioned(
                left: 16,
                right: 16,
                bottom: 16,
                child: Card(
                  elevation: 6,
                  child: ListTile(
                    leading: const CircleAvatar(
                      backgroundColor: Colors.green,
                      child: Icon(Icons.directions_car, color: Colors.white),
                    ),
                    title: Text(
                      (_selectedDriver!.data()['fullName'] ??
                              _selectedDriver!.data()['name'] ??
                              'Driver')
                          .toString(),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    subtitle: Text(
                      '${(_selectedDriver!.data()['sequentialId'] ?? '').toString()} • '
                      '${(_selectedDriver!.data()['activePlateNumber'] ?? _selectedDriver!.data()['licensePlate'] ?? 'N/A').toString()}',
                    ),
                    trailing: FilledButton.tonal(
                      onPressed: () => widget.onInspectDriver(
                        _selectedDriver!.id,
                        _selectedDriver!.data(),
                      ),
                      child: const Text('Inspect'),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _LiveDriverMapDialog extends StatefulWidget {
  final FirebaseFirestore db;
  final String? driverId;
  final String driverName;
  final double initialLat;
  final double initialLng;
  final bool initialOnline;
  final String? plateNumber;
  final DateTime? lastUpdated;
  final (double, double)? Function(Map<String, dynamic>) extractLatLng;
  final String Function(DateTime) formatTime;

  const _LiveDriverMapDialog({
    required this.db,
    this.driverId,
    required this.driverName,
    required this.initialLat,
    required this.initialLng,
    required this.initialOnline,
    this.plateNumber,
    this.lastUpdated,
    required this.extractLatLng,
    required this.formatTime,
  });

  @override
  State<_LiveDriverMapDialog> createState() => _LiveDriverMapDialogState();
}

class _LiveDriverMapDialogState extends State<_LiveDriverMapDialog> {
  final MapController _mapController = MapController();
  gmaps.GoogleMapController? _googleMapController;
  late final MapInteractionController _interactionController;

  @override
  void initState() {
    super.initState();
    _interactionController = MapInteractionController(
      inactivityDuration: const Duration(milliseconds: 2000),
    )..onImmersiveChanged = (_) {
        if (mounted) setState(() {});
      };
  }

  @override
  void dispose() {
    _interactionController.dispose();
    _googleMapController?.dispose();
    _mapController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Stream<DocumentSnapshot<Map<String, dynamic>>>? driverStream =
        (widget.driverId != null && widget.driverId!.isNotEmpty)
            ? widget.db.collection('drivers').doc(widget.driverId).snapshots()
            : null;

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: driverStream,
      builder: (context, driverSnap) {
        final dData = driverSnap.data?.data();
        final liveCoords = dData != null ? widget.extractLatLng(dData) : null;
        final lat = liveCoords?.$1 ?? widget.initialLat;
        final lng = liveCoords?.$2 ?? widget.initialLng;
        final isOnline = dData != null ? (dData['isOnline'] == true) : widget.initialOnline;
        final point = LatLng(lat, lng);
        final isImmersive = _interactionController.isImmersive;

        return Dialog(
          insetPadding: const EdgeInsets.all(16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: SizedBox(
            width: 600,
            height: 520,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
                  child: Row(
                    children: [
                      Icon(
                        Icons.location_on,
                        color: isOnline ? Colors.green.shade700 : Colors.grey.shade700,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Live GPS: ${widget.driverName}',
                              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}'
                              '${widget.plateNumber != null ? " • ${widget.plateNumber}" : ""}',
                              style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: ClipRRect(
                    child: Listener(
                      behavior: HitTestBehavior.translucent,
                      onPointerDown: (_) => _interactionController.notifyInteractionStarted(
                        currentLat: lat,
                        currentLng: lng,
                      ),
                      onPointerUp: (_) => _interactionController.notifyInteractionEnded(),
                      child: ValueListenableBuilder<GlobalMapConfig>(
                        valueListenable: MapConfigController.instance.configNotifier,
                        builder: (context, cfg, _) {
                          final ctrl = MapConfigController.instance;
                          final activeProvider = ctrl.effectiveProviderTypeOrNull;
                          final useGoogle = ((activeProvider ==
                                      MapProviderType.google) ||
                                  (activeProvider == null && cfg.isGoogle)) &&
                              !ctrl.isGoogleFallbackActive;

                          if (useGoogle) {
                            return gmaps.GoogleMap(
                              key: ValueKey(
                                  'hub_driver_dialog_gmap_${widget.driverId ?? widget.driverName}'),
                              initialCameraPosition: gmaps.CameraPosition(
                                target: gmaps.LatLng(lat, lng),
                                zoom: 15.0,
                              ),
                              myLocationEnabled: false,
                              myLocationButtonEnabled: false,
                              zoomControlsEnabled: true,
                              onMapCreated: (c) => _googleMapController = c,
                              onCameraMove: (pos) {
                                _interactionController.notifyInteractionStarted(
                                  currentLat: pos.target.latitude,
                                  currentLng: pos.target.longitude,
                                );
                              },
                              onCameraIdle: () =>
                                  _interactionController.notifyInteractionEnded(),
                              markers: {
                                gmaps.Marker(
                                  markerId: gmaps.MarkerId(
                                      widget.driverId ?? widget.driverName),
                                  position: gmaps.LatLng(lat, lng),
                                  icon: gmaps.BitmapDescriptor
                                      .defaultMarkerWithHue(
                                    isOnline
                                        ? gmaps.BitmapDescriptor.hueGreen
                                        : gmaps.BitmapDescriptor.hueOrange,
                                  ),
                                  infoWindow: gmaps.InfoWindow(
                                    title: widget.driverName,
                                    snippet: isOnline ? 'ONLINE' : 'LAST FIX',
                                  ),
                                ),
                              },
                            );
                          }

                          final mapboxTileUrl = cfg.resolveMapboxTileUrl();
                          final useMapbox = mapboxTileUrl.isNotEmpty;
                          final tileUrl = useMapbox
                              ? mapboxTileUrl
                              : 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';
                          return FlutterMap(
                            mapController: _mapController,
                            options: MapOptions(
                              initialCenter: point,
                              initialZoom: 15.0,
                              interactionOptions: const InteractionOptions(
                                flags: InteractiveFlag.all,
                              ),
                              onPositionChanged: (camera, hasGesture) {
                                if (hasGesture) {
                                  _interactionController.notifyInteractionStarted(
                                    currentLat: camera.center.latitude,
                                    currentLng: camera.center.longitude,
                                  );
                                }
                              },
                              onTap: (_, _) {
                                _interactionController.notifyInteractionStarted(
                                  currentLat: lat,
                                  currentLng: lng,
                                );
                                _interactionController.notifyInteractionEnded();
                              },
                            ),
                            children: [
                              TileLayer(
                                urlTemplate: tileUrl,
                                subdomains: useMapbox ? const ['a', 'b', 'c', 'd'] : const [],
                                userAgentPackageName: 'com.sesetech.sese_hub',
                                retinaMode: useMapbox && cfg.hasValidMapboxToken,
                              ),
                              MarkerLayer(
                                markers: [
                                  Marker(
                                    point: point,
                                    width: 64,
                                    height: 64,
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                          decoration: BoxDecoration(
                                            color: isOnline ? Colors.green.shade800 : Colors.grey.shade800,
                                            borderRadius: BorderRadius.circular(8),
                                            boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 4)],
                                          ),
                                          child: Text(
                                            isOnline ? 'ONLINE' : 'LAST FIX',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 9,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Icon(
                                          Icons.directions_car_filled,
                                          size: 32,
                                          color: isOnline ? Colors.green.shade700 : Colors.grey.shade800,
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                ),
                AnimatedSlide(
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                  offset: isImmersive ? const Offset(0, 1.2) : Offset.zero,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    opacity: isImmersive ? 0.0 : 1.0,
                    child: IgnorePointer(
                      ignoring: isImmersive,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                          children: [
                            if (widget.lastUpdated != null)
                              Text(
                                'Last fix: ${widget.formatTime(widget.lastUpdated!)}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                                ),
                              ),
                            const Spacer(),
                            OutlinedButton.icon(
                              icon: const Icon(Icons.open_in_new, size: 16),
                              label: const Text('Open in Google Maps'),
                              onPressed: () async {
                                final uri = Uri.parse(
                                  'https://www.google.com/maps/search/?api=1&query=$lat,$lng',
                                );
                                if (await canLaunchUrl(uri)) {
                                  await launchUrl(uri, mode: LaunchMode.externalApplication);
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
