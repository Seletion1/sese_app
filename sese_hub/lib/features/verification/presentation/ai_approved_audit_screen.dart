import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../../widgets/ai_review_report_card.dart';
import '../../../widgets/flag_revoke_verification_dialog.dart';

enum _AiAuditFilter { approved, flaggedOrDeclined }

/// Admin audit list showing every Driver, Customer, and Vehicle evaluated by
/// the Gemini AI verification agent — split cleanly between:
/// 1. **AI Approved** (`verifiedBy in ['ai_gemini_3_5_flash_lite', 'ai_auto_verifier']`)
/// 2. **AI Flagged / Declined** (`pending_human_review` or `rejected` with an AI report)
///
/// Admins can open each record one-by-one, inspect the AI check breakdown +
/// submitted documents, tap "Confirm AI Approval" / "Approve Vehicle", or
/// immediately revoke/flag compliance.
class AiApprovedAuditScreen extends StatefulWidget {
  final FirebaseFirestore? firestore;

  const AiApprovedAuditScreen({super.key, this.firestore});

  @override
  State<AiApprovedAuditScreen> createState() => _AiApprovedAuditScreenState();
}

class _AiApprovedAuditScreenState extends State<AiApprovedAuditScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  _AiAuditFilter _filter = _AiAuditFilter.approved;

  FirebaseFirestore get _db => widget.firestore ?? FirebaseFirestore.instance;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('AI Verification Audit List'),
        bottom: TabBar(
          controller: _tabController,
          tabs: const [
            Tab(icon: Icon(Icons.drive_eta_outlined), text: 'Drivers'),
            Tab(icon: Icon(Icons.person_outline), text: 'Customers'),
            Tab(icon: Icon(Icons.directions_car_filled_outlined), text: 'Vehicles'),
          ],
        ),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
            child: SegmentedButton<_AiAuditFilter>(
              segments: const [
                ButtonSegment<_AiAuditFilter>(
                  value: _AiAuditFilter.approved,
                  icon: Icon(Icons.verified_outlined, size: 18),
                  label: Text('AI Approved'),
                ),
                ButtonSegment<_AiAuditFilter>(
                  value: _AiAuditFilter.flaggedOrDeclined,
                  icon: Icon(Icons.flag_outlined, size: 18),
                  label: Text('AI Flagged / Declined'),
                ),
              ],
              selected: {_filter},
              onSelectionChanged: (next) {
                if (next.isNotEmpty) {
                  setState(() => _filter = next.first);
                }
              },
            ),
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                _buildCollectionList('drivers'),
                _buildCollectionList('users'),
                _buildVehiclesList(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCollectionList(String collection) {
    final Query<Map<String, dynamic>> query = _filter == _AiAuditFilter.approved
        ? _db
            .collection(collection)
            .where('verifiedBy', whereIn: const [
              'ai_gemini_3_5_flash_lite',
              'ai_auto_verifier',
            ])
            .limit(100)
        : _db
            .collection(collection)
            .where('verificationStatus', whereIn: const [
              'pending_human_review',
              'rejected',
            ])
            .limit(100);

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: query.snapshots(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Could not load AI records: ${FriendlyErrorMapper.format(snapshot.error)}',
                textAlign: TextAlign.center,
              ),
            ),
          );
        }

        final docs = (snapshot.data?.docs ?? []).where((doc) {
          if (_filter == _AiAuditFilter.approved) return true;
          final d = doc.data();
          final hasReport = d['aiReviewReport'] is Map;
          final hasReason =
              (d['aiEscalationReason'] ?? '').toString().trim().isNotEmpty;
          return hasReport || hasReason;
        }).toList()
          ..sort((a, b) {
            final ta = _extractTimestamp(a.data());
            final tb = _extractTimestamp(b.data());
            return tb.compareTo(ta);
          });

        if (docs.isEmpty) {
          final entity = collection == 'drivers' ? 'drivers' : 'customers';
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _filter == _AiAuditFilter.approved
                        ? Icons.auto_awesome_outlined
                        : Icons.fact_check_outlined,
                    size: 48,
                    color: Colors.grey,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _filter == _AiAuditFilter.approved
                        ? 'No AI auto-approved $entity yet.'
                        : 'No AI-flagged or declined $entity right now.',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _filter == _AiAuditFilter.approved
                        ? 'Accounts auto-approved by Gemini AI will appear here for admin confirmation.'
                        : 'Submissions the AI flagged for human review or mismatched documents appear here.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            ),
          );
        }

        return ListView.separated(
          padding: const EdgeInsets.all(14),
          itemCount: docs.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, index) {
            final doc = docs[index];
            final data = doc.data();
            final name = _resolveDisplayName(data, doc.id);
            final seqId = (data['sequentialId'] ?? '').toString().trim();
            final photoUrl =
                (data['photoUrl'] ?? data['selfieUrl'] ?? '').toString().trim();
            final report = AiReviewReportCard.extractReport(data);
            final confNum = report?['overallConfidence'];
            final confPct =
                confNum is num ? (confNum.toDouble() * 100).round() : null;
            final confirmedBy =
                (data['aiApprovalConfirmedBy'] ?? '').toString().trim();
            final isConfirmed = confirmedBy.isNotEmpty;
            final isApproved = _filter == _AiAuditFilter.approved;
            final statusStr =
                (data['verificationStatus'] ?? '').toString().toLowerCase();
            final kind = (report?['submissionKind'] ?? 'initial_kyc')
                .toString()
                .replaceAll('_', ' ');
            final escalationReason =
                (data['aiEscalationReason'] ?? '').toString().trim();

            return Card(
              elevation: 1.5,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: isApproved
                      ? (isConfirmed
                          ? const Color(0xFFA7F3D0)
                          : const Color(0xFFFDE68A))
                      : const Color(0xFFFECACA),
                ),
              ),
              child: ListTile(
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                leading: CircleAvatar(
                  backgroundColor: isApproved
                      ? const Color(0xFFFEF3C7)
                      : const Color(0xFFFEE2E2),
                  backgroundImage:
                      photoUrl.isNotEmpty ? NetworkImage(photoUrl) : null,
                  child: photoUrl.isEmpty
                      ? Icon(
                          Icons.person,
                          color: isApproved
                              ? const Color(0xFFC2850A)
                              : const Color(0xFFB91C1C),
                        )
                      : null,
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        name,
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (seqId.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE0F2FE),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          seqId,
                          style: const TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFF0369A1),
                          ),
                        ),
                      ),
                  ],
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          if (isApproved) ...[
                            _miniPill(
                              confPct != null
                                  ? 'AI Approved ($confPct%)'
                                  : 'AI Approved',
                              const Color(0xFF059669),
                              const Color(0xFFECFDF5),
                            ),
                            _miniPill(
                              isConfirmed ? 'Admin Confirmed ✓' : 'Tap to Confirm',
                              isConfirmed
                                  ? const Color(0xFF1D4ED8)
                                  : const Color(0xFFB45309),
                              isConfirmed
                                  ? const Color(0xFFEFF6FF)
                                  : const Color(0xFFFFFBEB),
                            ),
                          ] else ...[
                            _miniPill(
                              statusStr == 'rejected'
                                  ? 'Declined / Rejected'
                                  : 'AI Flagged for Review',
                              const Color(0xFFB91C1C),
                              const Color(0xFFFEF2F2),
                            ),
                            if (confPct != null)
                              _miniPill(
                                'Confidence: $confPct%',
                                const Color(0xFFB45309),
                                const Color(0xFFFFFBEB),
                              ),
                          ],
                          _miniPill(
                            kind,
                            const Color(0xFF4B5563),
                            const Color(0xFFF3F4F6),
                          ),
                        ],
                      ),
                      if (!isApproved && escalationReason.isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Text(
                          escalationReason,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: Color(0xFF991B1B),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _openInspectionSheet(
                  context,
                  collection: collection,
                  uid: doc.id,
                  data: data,
                  isApproved: isApproved,
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildVehiclesList() {
    final Query<Map<String, dynamic>> query = _filter == _AiAuditFilter.approved
        ? _db
            .collectionGroup('vehicles')
            .where('verifiedBy', whereIn: const [
              'ai_gemini_3_5_flash_lite',
              'ai_auto_verifier',
            ])
            .limit(100)
        : _db
            .collectionGroup('vehicles')
            .where('verificationStatus', whereIn: const [
              'PENDING_HUMAN_REVIEW',
              'REJECTED',
              'pending_human_review',
              'rejected',
            ])
            .limit(100);

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: query.snapshots(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Could not load AI vehicle records: ${FriendlyErrorMapper.format(snapshot.error)}',
                textAlign: TextAlign.center,
              ),
            ),
          );
        }

        final docs = (snapshot.data?.docs ?? []).where((doc) {
          if (_filter == _AiAuditFilter.approved) return true;
          final d = doc.data();
          final hasReport = d['aiReviewReport'] is Map;
          final hasReason =
              (d['aiEscalationReason'] ?? '').toString().trim().isNotEmpty;
          return hasReport || hasReason;
        }).toList()
          ..sort((a, b) {
            final ta = _extractTimestamp(a.data());
            final tb = _extractTimestamp(b.data());
            return tb.compareTo(ta);
          });

        if (docs.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _filter == _AiAuditFilter.approved
                        ? Icons.directions_car_outlined
                        : Icons.car_crash_outlined,
                    size: 48,
                    color: Colors.grey,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    _filter == _AiAuditFilter.approved
                        ? 'No AI auto-approved vehicles yet.'
                        : 'No AI-flagged or declined vehicles right now.',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    _filter == _AiAuditFilter.approved
                        ? 'Vehicles auto-approved by Gemini AI will appear here for admin confirmation.'
                        : 'Vehicles flagged by AI for blurry/mismatched plates or expired papers appear here.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ],
              ),
            ),
          );
        }

        return ListView.separated(
          padding: const EdgeInsets.all(14),
          itemCount: docs.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, index) {
            final doc = docs[index];
            final data = doc.data();
            final driverId = (data['driverId'] ?? doc.reference.parent.parent?.id ?? '')
                .toString()
                .trim();
            final make = (data['make'] ?? '').toString().trim();
            final model = (data['model'] ?? '').toString().trim();
            final year = (data['year'] ?? '').toString().trim();
            final plate =
                (data['licensePlate'] ?? data['plateNumber'] ?? '').toString().trim();
            final category =
                (data['category'] ?? data['vehicleType'] ?? 'car').toString().trim();
            final title = [year, make, model].where((s) => s.isNotEmpty).join(' ');
            final displayTitle = title.isNotEmpty ? title : 'Vehicle ${doc.id}';
            final report = AiReviewReportCard.extractReport(data);
            final confNum = report?['overallConfidence'];
            final confPct =
                confNum is num ? (confNum.toDouble() * 100).round() : null;
            final confirmedBy =
                (data['aiApprovalConfirmedBy'] ?? '').toString().trim();
            final isConfirmed = confirmedBy.isNotEmpty;
            final isApproved = _filter == _AiAuditFilter.approved;
            final statusStr =
                (data['verificationStatus'] ?? '').toString().toUpperCase();
            final escalationReason =
                (data['aiEscalationReason'] ?? '').toString().trim();

            return Card(
              elevation: 1.5,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: isApproved
                      ? (isConfirmed
                          ? const Color(0xFFA7F3D0)
                          : const Color(0xFFFDE68A))
                      : const Color(0xFFFECACA),
                ),
              ),
              child: ListTile(
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                leading: CircleAvatar(
                  backgroundColor: isApproved
                      ? const Color(0xFFECFDF5)
                      : const Color(0xFFFEE2E2),
                  child: Icon(
                    Icons.directions_car,
                    color: isApproved
                        ? const Color(0xFF059669)
                        : const Color(0xFFB91C1C),
                  ),
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        displayTitle,
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (plate.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFE0F2FE),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          plate,
                          style: const TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFF0369A1),
                          ),
                        ),
                      ),
                  ],
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          if (isApproved) ...[
                            _miniPill(
                              confPct != null
                                  ? 'AI Approved ($confPct%)'
                                  : 'AI Approved',
                              const Color(0xFF059669),
                              const Color(0xFFECFDF5),
                            ),
                            _miniPill(
                              isConfirmed ? 'Admin Confirmed ✓' : 'Tap to Confirm',
                              isConfirmed
                                  ? const Color(0xFF1D4ED8)
                                  : const Color(0xFFB45309),
                              isConfirmed
                                  ? const Color(0xFFEFF6FF)
                                  : const Color(0xFFFFFBEB),
                            ),
                          ] else ...[
                            _miniPill(
                              statusStr == 'REJECTED'
                                  ? 'Declined / Rejected'
                                  : 'AI Flagged for Review',
                              const Color(0xFFB91C1C),
                              const Color(0xFFFEF2F2),
                            ),
                          ],
                          _miniPill(
                            category.toUpperCase(),
                            const Color(0xFF4B5563),
                            const Color(0xFFF3F4F6),
                          ),
                        ],
                      ),
                      if (!isApproved && escalationReason.isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Text(
                          escalationReason,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: Color(0xFF991B1B),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _openVehicleInspectionSheet(
                  context,
                  docRef: doc.reference,
                  driverId: driverId,
                  vehicleTitle: displayTitle,
                  data: data,
                  isApproved: isApproved,
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _miniPill(String text, Color fg, Color bg) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: fg,
        ),
      ),
    );
  }

  DateTime _extractTimestamp(Map<String, dynamic> d) {
    final v = d['aiCheckedAt'] ?? d['reviewedAt'] ?? d['updatedAt'];
    if (v is Timestamp) return v.toDate();
    if (v is String) {
      return DateTime.tryParse(v) ?? DateTime.fromMillisecondsSinceEpoch(0);
    }
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  String _resolveDisplayName(Map<String, dynamic> data, String uid) {
    final kyc = data['kycData'] is Map
        ? Map<String, dynamic>.from(data['kycData'] as Map)
        : <String, dynamic>{};
    final candidates = [
      data['fullName'],
      '${data['firstName'] ?? ''} ${data['lastName'] ?? ''}'.trim(),
      kyc['fullName'],
      '${kyc['firstName'] ?? ''} ${kyc['lastName'] ?? ''}'.trim(),
      data['displayName'],
      data['email'],
    ];
    for (final c in candidates) {
      final s = (c ?? '').toString().trim();
      if (s.isNotEmpty) return s;
    }
    return uid;
  }

  Future<void> _confirmAiApproval(
    BuildContext sheetContext, {
    required DocumentReference<Map<String, dynamic>> docRef,
    required String displayName,
  }) async {
    final adminEmail = FirebaseAuth.instance.currentUser?.email ??
        FirebaseAuth.instance.currentUser?.uid ??
        'hub_admin';
    try {
      await docRef.set(
        {
          'aiApprovalConfirmedBy': adminEmail,
          'aiApprovalConfirmedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );
      if (sheetContext.mounted) {
        Navigator.of(sheetContext).pop();
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Confirmed AI approval for $displayName'),
            backgroundColor: const Color(0xFF059669),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(FriendlyErrorMapper.format(e)),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    }
  }

  void _openInspectionSheet(
    BuildContext context, {
    required String collection,
    required String uid,
    required Map<String, dynamic> data,
    required bool isApproved,
  }) {
    final displayName = _resolveDisplayName(data, uid);
    final kyc = data['kycData'] is Map
        ? Map<String, dynamic>.from(data['kycData'] as Map)
        : <String, dynamic>{};
    final confirmedBy = (data['aiApprovalConfirmedBy'] ?? '').toString().trim();

    final docsToShow = <MapEntry<String, String>>[];
    void addImg(String label, dynamic raw) {
      final url = (raw ?? '').toString().trim();
      if (url.isNotEmpty) docsToShow.add(MapEntry(label, url));
    }

    addImg('Live Selfie', data['selfieUrl'] ?? data['photoUrl'] ?? kyc['selfieUrl']);
    addImg('ID Front', data['idFrontUrl'] ?? kyc['idFrontUrl'] ?? kyc['idDocumentUrl']);
    addImg('ID Back', data['idBackUrl'] ?? kyc['idBackUrl']);
    addImg(
      "Driver's License Front",
      data['driversLicenseFrontUrl'] ??
          data['driverLicenseFrontUrl'] ??
          data['licenseRenewalUrl'] ??
          data['driverLicenseUrl'],
    );
    addImg(
      "Driver's License Back",
      data['driversLicenseBackUrl'] ?? data['driverLicenseBackUrl'],
    );
    addImg('Proof of Address', kyc['proofOfAddressUrl']);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.82,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          builder: (_, scrollCtrl) {
            return ListView(
              controller: scrollCtrl,
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Text(
                  displayName,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${collection == 'drivers' ? 'Driver' : 'Customer'} • ID: ${(data['sequentialId'] ?? uid).toString()}',
                  style: const TextStyle(fontSize: 12.5, color: Colors.grey),
                ),
                if (confirmedBy.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFF93C5FD)),
                    ),
                    child: Text(
                      '✓ Confirmed by Human Admin: $confirmedBy',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF1D4ED8),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                AiReviewReportCard(data: data),
                _detailRow('Email', (data['email'] ?? kyc['email'] ?? 'N/A').toString()),
                _detailRow('Phone', (data['phoneNumber'] ?? data['phoneNumberE164'] ?? 'N/A').toString()),
                _detailRow('Gov ID / NIN', (data['nationalIdentificationNumber'] ?? data['nin'] ?? kyc['idNumber'] ?? 'N/A').toString()),
                _detailRow('Date of Birth', (data['dateOfBirth'] ?? kyc['dateOfBirth'] ?? 'N/A').toString()),
                _detailRow('Address', (data['residentialAddress'] ?? kyc['residentialAddress'] ?? 'N/A').toString()),
                if (collection == 'drivers')
                  _detailRow(
                    'Active Vehicle',
                    '${data['activeVehicleCategory'] ?? data['vehicleType'] ?? 'N/A'} (${data['activeVehiclePlateNumber'] ?? data['plateNumber'] ?? '—'})',
                  ),
                if (docsToShow.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Submitted Photos & Documents',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: docsToShow
                        .map(
                          (e) => CachedDocumentThumbnailChip(
                            imageUrl: e.value,
                            label: e.key,
                            fallbackIcon: Icons.badge_outlined,
                          ),
                        )
                        .toList(),
                  ),
                ],
                const SizedBox(height: 20),
                if (isApproved)
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          icon: const Icon(Icons.verified_outlined, size: 18),
                          label: Text(
                            confirmedBy.isNotEmpty
                                ? 'Re-Confirm Approval'
                                : 'Confirm AI Approval',
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF059669),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          onPressed: () => _confirmAiApproval(
                            sheetCtx,
                            docRef: _db.collection(collection).doc(uid),
                            displayName: displayName,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: OutlinedButton.icon(
                          icon: Icon(
                            Icons.policy_outlined,
                            size: 18,
                            color: Colors.red.shade700,
                          ),
                          label: Text(
                            'Revoke / Flag',
                            style: TextStyle(color: Colors.red.shade700),
                          ),
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(color: Colors.red.shade300),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          onPressed: () async {
                            Navigator.of(sheetCtx).pop();
                            await showFlagOrRevokeVerificationDialog(
                              context,
                              targetCollection: collection,
                              targetUid: uid,
                              displayName: displayName,
                            );
                          },
                        ),
                      ),
                    ],
                  )
                else
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          icon: const Icon(Icons.check_circle_outline, size: 18),
                          label: const Text('Review & Approve'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF059669),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          onPressed: () => _approveFlaggedAccount(
                            sheetCtx,
                            collection: collection,
                            uid: uid,
                            displayName: displayName,
                            data: data,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton.icon(
                          icon: const Icon(Icons.cancel_outlined, size: 18),
                          label: const Text('Accept Rejection'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.red.shade700,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          onPressed: () => _acceptRejectionForAccount(
                            sheetCtx,
                            collection: collection,
                            uid: uid,
                            displayName: displayName,
                            aiReason: (data['aiEscalationReason'] ??
                                    data['aiReviewSummary'] ??
                                    'Submitted documents did not match account details.')
                                .toString()
                                .trim(),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            );
          },
        );
      },
    );
  }

  void _openVehicleInspectionSheet(
    BuildContext context, {
    required DocumentReference<Map<String, dynamic>> docRef,
    required String driverId,
    required String vehicleTitle,
    required Map<String, dynamic> data,
    required bool isApproved,
  }) {
    final confirmedBy = (data['aiApprovalConfirmedBy'] ?? '').toString().trim();
    final rawDocs = data['documents'] is Map
        ? Map<String, dynamic>.from(data['documents'] as Map)
        : <String, dynamic>{};
    final docsToShow = <MapEntry<String, String>>[];
    for (final entry in rawDocs.entries) {
      final url = (entry.value ?? '').toString().trim();
      if (url.isNotEmpty) {
        docsToShow.add(MapEntry(entry.key, url));
      }
    }

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.82,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          builder: (_, scrollCtrl) {
            return ListView(
              controller: scrollCtrl,
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 28),
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Text(
                  vehicleTitle,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Vehicle • Driver ID: $driverId',
                  style: const TextStyle(fontSize: 12.5, color: Colors.grey),
                ),
                if (confirmedBy.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFF93C5FD)),
                    ),
                    child: Text(
                      '✓ Confirmed by Human Admin: $confirmedBy',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF1D4ED8),
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                AiReviewReportCard(data: data),
                _detailRow('Category', (data['category'] ?? data['vehicleType'] ?? 'N/A').toString()),
                _detailRow('License Plate', (data['licensePlate'] ?? data['plateNumber'] ?? 'N/A').toString()),
                _detailRow('Color', (data['color'] ?? 'N/A').toString()),
                _detailRow('Status', (data['verificationStatus'] ?? 'N/A').toString()),
                if (docsToShow.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Submitted Vehicle Documents & Photos',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: docsToShow
                        .map(
                          (e) => CachedDocumentThumbnailChip(
                            imageUrl: e.value,
                            label: e.key,
                            fallbackIcon: Icons.directions_car_outlined,
                          ),
                        )
                        .toList(),
                  ),
                ],
                const SizedBox(height: 20),
                if (isApproved)
                  ElevatedButton.icon(
                    icon: const Icon(Icons.verified_outlined, size: 18),
                    label: Text(
                      confirmedBy.isNotEmpty
                          ? 'Re-Confirm Vehicle Approval'
                          : 'Confirm AI Vehicle Approval',
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF059669),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onPressed: () => _confirmAiApproval(
                      sheetCtx,
                      docRef: docRef,
                      displayName: vehicleTitle,
                    ),
                  )
                else
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          icon: const Icon(Icons.check_circle_outline, size: 18),
                          label: const Text('Review & Approve'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF059669),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          onPressed: () => _approveFlaggedVehicle(
                            sheetCtx,
                            docRef: docRef,
                            driverId: driverId,
                            vehicleTitle: vehicleTitle,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ElevatedButton.icon(
                          icon: const Icon(Icons.cancel_outlined, size: 18),
                          label: const Text('Accept Rejection'),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.red.shade700,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                          ),
                          onPressed: () => _acceptRejectionForVehicle(
                            sheetCtx,
                            docRef: docRef,
                            vehicleTitle: vehicleTitle,
                            aiReason: (data['aiEscalationReason'] ??
                                    data['aiReviewSummary'] ??
                                    'Vehicle documents or photos did not pass verification.')
                                .toString()
                                .trim(),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _approveFlaggedAccount(
    BuildContext sheetCtx, {
    required String collection,
    required String uid,
    required String displayName,
    required Map<String, dynamic> data,
  }) async {
    final adminUid = FirebaseAuth.instance.currentUser?.uid ?? 'admin';
    final now = FieldValue.serverTimestamp();
    try {
      if (collection == 'drivers') {
        await _db.collection('drivers').doc(uid).set({
          'verificationStatus': 'approved',
          'profileStatus': 'approved',
          'isVerified': true,
          'isProfileVerified': true,
          'approved': true,
          'isActive': true,
          'isPendingReview': false,
          'rejectionReason': '',
          'verifiedBy': adminUid,
          'reviewedBy': adminUid,
          'reviewedAt': now,
          'updatedAt': now,
        }, SetOptions(merge: true));
      } else {
        await _db.collection('users').doc(uid).set({
          'customerVerificationStatus': 'verified',
          'verificationStatus': 'approved',
          'isVerifiedCustomer': true,
          'isProfileVerified': true,
          'isVerified': true,
          'isPendingReview': false,
          'kycRejectionReason': '',
          'rejectionReason': '',
          'verifiedBy': adminUid,
          'reviewedBy': adminUid,
          'reviewedAt': now,
          'updatedAt': now,
        }, SetOptions(merge: true));
      }
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Approved $displayName after manual review.'),
            backgroundColor: const Color(0xFF059669),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(FriendlyErrorMapper.format(e))),
        );
      }
    }
  }

  Future<void> _acceptRejectionForAccount(
    BuildContext sheetCtx, {
    required String collection,
    required String uid,
    required String displayName,
    required String aiReason,
  }) async {
    final reason = await _confirmRejectionReasonDialog(
      sheetCtx,
      title: 'Accept AI Rejection for $displayName?',
      initialReason: aiReason,
    );
    if (reason == null) return;
    final adminUid = FirebaseAuth.instance.currentUser?.uid ?? 'admin';
    final now = FieldValue.serverTimestamp();
    try {
      if (collection == 'drivers') {
        await _db.collection('drivers').doc(uid).set({
          'verificationStatus': 'rejected',
          'profileStatus': 'rejected',
          'isVerified': false,
          'isProfileVerified': false,
          'approved': false,
          'isPendingReview': false,
          'rejectionReason': reason,
          'reviewedBy': adminUid,
          'reviewedAt': now,
          'updatedAt': now,
        }, SetOptions(merge: true));
      } else {
        await _db.collection('users').doc(uid).set({
          'customerVerificationStatus': 'rejected',
          'verificationStatus': 'rejected',
          'isVerifiedCustomer': false,
          'isProfileVerified': false,
          'isVerified': false,
          'isPendingReview': false,
          'kycRejectionReason': reason,
          'rejectionReason': reason,
          'reviewedBy': adminUid,
          'reviewedAt': now,
          'updatedAt': now,
        }, SetOptions(merge: true));
      }
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Rejected $displayName with reason saved.'),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(FriendlyErrorMapper.format(e))),
        );
      }
    }
  }

  Future<void> _approveFlaggedVehicle(
    BuildContext sheetCtx, {
    required DocumentReference<Map<String, dynamic>> docRef,
    required String driverId,
    required String vehicleTitle,
  }) async {
    final adminUid = FirebaseAuth.instance.currentUser?.uid ?? 'admin';
    final now = FieldValue.serverTimestamp();
    try {
      await docRef.set({
        'verificationStatus': 'APPROVED',
        'isVerified': true,
        'rejectionReason': '',
        'verifiedBy': adminUid,
        'reviewedBy': adminUid,
        'reviewedAt': now,
        'updatedAt': now,
      }, SetOptions(merge: true));
      if (driverId.isNotEmpty) {
        await _db.collection('drivers').doc(driverId).set({
          'isVehicleVerified': true,
          'updatedAt': now,
        }, SetOptions(merge: true));
      }
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Approved vehicle $vehicleTitle after manual review.'),
            backgroundColor: const Color(0xFF059669),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(FriendlyErrorMapper.format(e))),
        );
      }
    }
  }

  Future<void> _acceptRejectionForVehicle(
    BuildContext sheetCtx, {
    required DocumentReference<Map<String, dynamic>> docRef,
    required String vehicleTitle,
    required String aiReason,
  }) async {
    final reason = await _confirmRejectionReasonDialog(
      sheetCtx,
      title: 'Accept AI Rejection for $vehicleTitle?',
      initialReason: aiReason,
    );
    if (reason == null) return;
    final adminUid = FirebaseAuth.instance.currentUser?.uid ?? 'admin';
    final now = FieldValue.serverTimestamp();
    try {
      await docRef.set({
        'verificationStatus': 'REJECTED',
        'isVerified': false,
        'rejectionReason': reason,
        'reviewedBy': adminUid,
        'reviewedAt': now,
        'updatedAt': now,
      }, SetOptions(merge: true));
      if (sheetCtx.mounted) Navigator.of(sheetCtx).pop();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Rejected vehicle $vehicleTitle with reason saved.'),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(FriendlyErrorMapper.format(e))),
        );
      }
    }
  }

  Future<String?> _confirmRejectionReasonDialog(
    BuildContext ctx, {
    required String title,
    required String initialReason,
  }) async {
    final ctrl = TextEditingController(text: initialReason);
    final res = await showDialog<String>(
      context: ctx,
      builder: (dCtx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
        content: TextField(
          controller: ctrl,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Rejection reason sent to user',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dCtx).pop(),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              final text = ctrl.text.trim();
              Navigator.of(dCtx).pop(
                text.isEmpty ? 'Verification documents could not be approved.' : text,
              );
            },
            child: const Text('Confirm Rejection'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return res;
  }

  Widget _detailRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 115,
            child: Text(
              '$label:',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: Color(0xFF4B5563),
              ),
            ),
          ),
          Expanded(
            child: Text(
              value.trim().isEmpty ? 'N/A' : value.trim(),
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
        ],
      ),
    );
  }
}
