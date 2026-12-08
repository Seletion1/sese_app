import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../../widgets/ai_review_report_card.dart';
import '../../../widgets/flag_revoke_verification_dialog.dart';

/// Admin audit list showing every Driver and Customer automatically approved
/// by `ai_auto_verifier`. Admins can open each record one-by-one, inspect the
/// AI check breakdown + submitted documents, tap "Confirm AI Approval", or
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

  FirebaseFirestore get _db => widget.firestore ?? FirebaseFirestore.instance;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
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
        title: const Text('AI Auto-Approval Audit List'),
        bottom: TabBar(
          controller: _tabController,
          tabs: const [
            Tab(icon: Icon(Icons.directions_car_outlined), text: 'Drivers'),
            Tab(icon: Icon(Icons.person_outline), text: 'Customers'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildCollectionList('drivers'),
          _buildCollectionList('users'),
        ],
      ),
    );
  }

  Widget _buildCollectionList(String collection) {
    final stream = _db
        .collection(collection)
        .where('verifiedBy', whereIn: const [
          'ai_gemini_3_5_flash_lite',
          'ai_auto_verifier',
        ])
        .limit(100)
        .snapshots();

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: stream,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Could not load AI approvals: ${snapshot.error}',
                textAlign: TextAlign.center,
              ),
            ),
          );
        }

        final docs = (snapshot.data?.docs ?? []).toList()
          ..sort((a, b) {
            final ta = _extractTimestamp(a.data());
            final tb = _extractTimestamp(b.data());
            return tb.compareTo(ta); // newest first
          });

        if (docs.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.auto_awesome_outlined,
                    size: 48,
                    color: Colors.grey,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'No AI auto-approved ${collection == 'drivers' ? 'drivers' : 'customers'} yet.',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Accounts auto-approved by Gemini AI will appear here for one-by-one admin confirmation.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: Colors.grey),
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
            final kind = (report?['submissionKind'] ?? 'initial_kyc')
                .toString()
                .replaceAll('_', ' ');

            return Card(
              elevation: 1.5,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: isConfirmed
                      ? const Color(0xFFA7F3D0)
                      : const Color(0xFFFDE68A),
                ),
              ),
              child: ListTile(
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                leading: CircleAvatar(
                  backgroundColor: const Color(0xFFFEF3C7),
                  backgroundImage:
                      photoUrl.isNotEmpty ? NetworkImage(photoUrl) : null,
                  child: photoUrl.isEmpty
                      ? const Icon(Icons.person, color: Color(0xFFC2850A))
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
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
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
                      _miniPill(
                        kind,
                        const Color(0xFF4B5563),
                        const Color(0xFFF3F4F6),
                      ),
                    ],
                  ),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _openInspectionSheet(
                  context,
                  collection: collection,
                  uid: doc.id,
                  data: data,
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
    required String collection,
    required String uid,
    required String displayName,
  }) async {
    final adminEmail = FirebaseAuth.instance.currentUser?.email ??
        FirebaseAuth.instance.currentUser?.uid ??
        'hub_admin';
    try {
      await _db.collection(collection).doc(uid).set(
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
            content: Text('Failed to confirm approval: $e'),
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
    addImg('Driver License', data['licenseRenewalUrl'] ?? data['driverLicenseUrl']);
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
                          collection: collection,
                          uid: uid,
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
                ),
              ],
            );
          },
        );
      },
    );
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
