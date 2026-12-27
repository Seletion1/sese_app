// ignore_for_file: deprecated_member_use
import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../auth/hub_session_guard.dart';
import '../../../widgets/ai_review_report_card.dart';
import '../../../widgets/flag_revoke_verification_dialog.dart';
import '../../../widgets/hub_badge.dart';

/// Customer KYC verification audit queue.
///
/// Lists `users` documents with `customerVerificationStatus == 'pending_review'`
/// (also catches legacy `pending` value). Displays full KYC payload including
/// personal info, employment, government ID, and document photo chips.
///
/// Approve → sets `verified` + `isVerifiedCustomer: true` + writes
///   `verificationReviewedAt`.
/// Reject  → prompts admin for a structured reason, stores it as
///   `kycRejectionReason`, sets status back to `rejected`.
class CustomerApprovalsTab extends StatefulWidget {
  final FirebaseFirestore? firestore;

  const CustomerApprovalsTab({super.key, this.firestore});

  @override
  State<CustomerApprovalsTab> createState() => _CustomerApprovalsTabState();
}

class _CustomerApprovalsTabState extends State<CustomerApprovalsTab> {
  FirebaseFirestore get _db => widget.firestore ?? FirebaseFirestore.instance;

  @override
  void initState() {
    super.initState();
    // Force-refresh the ID token BEFORE the WatchStream opens.
    ensureFreshHubIdToken();
  }

  Stream<List<QueryDocumentSnapshot<Map<String, dynamic>>>> _queue() {
    try {
      final kycStream = _db
          .collection('users')
          .where(CustomerVerification.fieldStatus,
              whereIn: [
                CustomerVerification.pendingReview,
                CustomerVerification.pendingHumanReview,
                CustomerVerification.pending,
              ])
          .snapshots();
      final photoStream = _db
          .collection('users')
          .where('isPendingPhotoReview', isEqualTo: true)
          .snapshots();
      final editStream1 = _db
          .collection('users')
          .where('isPendingProfileUpdate', isEqualTo: true)
          .snapshots();
      final editStream2 = _db
          .collection('users')
          .where('hasPendingProfileEdit', isEqualTo: true)
          .snapshots();

      late final StreamController<List<QueryDocumentSnapshot<Map<String, dynamic>>>> controller;
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> kycDocs = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> photoDocs = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> editDocs1 = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> editDocs2 = {};
      StreamSubscription? sub1;
      StreamSubscription? sub2;
      StreamSubscription? sub3;
      StreamSubscription? sub4;

      DateTime ts(Map<String, dynamic> d) {
        final v = d['profileUpdateSubmittedAt'] ??
            d['photoResubmittedAt'] ??
            d['submittedAt'] ??
            d['kycSubmittedAt'] ??
            d['updatedAt'];
        if (v is Timestamp) return v.toDate();
        if (v is String) return DateTime.tryParse(v) ?? DateTime.fromMillisecondsSinceEpoch(0);
        return DateTime.fromMillisecondsSinceEpoch(0);
      }

      void emit() {
        final merged = <String, QueryDocumentSnapshot<Map<String, dynamic>>>{
          ...kycDocs,
          ...photoDocs,
          ...editDocs1,
          ...editDocs2,
        };
        final list = merged.values.toList()
          ..sort((a, b) => ts(a.data()).compareTo(ts(b.data())));
        if (!controller.isClosed) controller.add(list);
      }

      controller = StreamController<List<QueryDocumentSnapshot<Map<String, dynamic>>>>.broadcast(
        onListen: () {
          sub1 = kycStream.listen(
            (snap) {
              kycDocs = {for (final d in snap.docs) d.id: d};
              emit();
            },
            onError: (e) {
              if (photoDocs.isEmpty &&
                  editDocs1.isEmpty &&
                  editDocs2.isEmpty &&
                  !controller.isClosed) {
                controller.addError(e);
              }
            },
          );
          sub2 = photoStream.listen(
            (snap) {
              photoDocs = {for (final d in snap.docs) d.id: d};
              emit();
            },
            onError: (_) {},
          );
          sub3 = editStream1.listen(
            (snap) {
              editDocs1 = {for (final d in snap.docs) d.id: d};
              emit();
            },
            onError: (_) {},
          );
          sub4 = editStream2.listen(
            (snap) {
              editDocs2 = {for (final d in snap.docs) d.id: d};
              emit();
            },
            onError: (_) {},
          );
        },
        onCancel: () async {
          await sub1?.cancel();
          await sub2?.cancel();
          await sub3?.cancel();
          await sub4?.cancel();
          if (!controller.isClosed) await controller.close();
        },
      );

      return controller.stream;
    } catch (_) {
      return Stream.value(const []);
    }
  }

  String _currentReviewer() {
    try {
      final u = FirebaseAuth.instance.currentUser;
      return (u?.email?.isNotEmpty == true ? u!.email! : u?.uid) ?? '';
    } catch (_) {
      return '';
    }
  }

  bool _isPhotoOnlyReview(Map<String, dynamic>? data) {
    if (data == null) return false;
    final status = (data[CustomerVerification.fieldStatus] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final isFullKycPending = CustomerVerification.isPending(status);
    final pendingPhoto = (data['pendingPhotoUrl'] ?? '').toString().trim();
    final isPendingPhoto =
        data['isPendingPhotoReview'] == true || pendingPhoto.isNotEmpty;
    return isPendingPhoto && !isFullKycPending;
  }

  bool _isProfileEditOnly(Map<String, dynamic>? data) {
    if (data == null) return false;
    final status = (data[CustomerVerification.fieldStatus] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final isFullKycPending = CustomerVerification.isPending(status);
    return DriverVerification.hasPendingProfileEdit(data) && !isFullKycPending;
  }

  Future<void> _approve(
    String uid,
    String name, {
    Map<String, dynamic>? data,
  }) async {
    try {
      if (_isPhotoOnlyReview(data)) {
        await FirebaseFunctions.instance
            .httpsCallable(
              'hubReviewCustomerPhoto',
              options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
            )
            .call<Map<String, dynamic>>({
          'customerId': uid,
          'approved': true,
        });
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$name profile photo APPROVED ✓ (6-month lock started)'),
            backgroundColor: Colors.green.shade800,
          ),
        );
        return;
      }

      final pendingPhoto = (data?['pendingPhotoUrl'] ?? '').toString().trim();
      final kyc = data?[CustomerVerification.fieldKycData];
      final kycSelfie =
          kyc is Map ? (kyc['selfieUrl'] ?? '').toString().trim() : '';
      final hasPhoto = pendingPhoto.isNotEmpty ||
          (data?['photoUrl'] ?? '').toString().trim().isNotEmpty ||
          kycSelfie.isNotEmpty;

      await _db.collection('users').doc(uid).set(
        {
          'verificationStatus': 'approved',
          CustomerVerification.fieldStatus: CustomerVerification.verified,
          'isPendingReview': false,
          'isProfileVerified': true,
          CustomerVerification.fieldIsVerified: true,
          'complianceBlocked': false,
          'complianceBlockedReason': '',
          'rejectionReason': '',
          CustomerVerification.fieldRejectionReason: '',
          'reviewedAt': FieldValue.serverTimestamp(),
          'reviewedBy': _currentReviewer(),
          'verificationReviewedAt': FieldValue.serverTimestamp(),
          if (hasPhoto) ...{
            'lastPhotoApprovedAt': FieldValue.serverTimestamp(),
            'photoVerificationStatus': 'approved',
            'isPendingPhotoReview': false,
            'photoRejectionReason': '',
          },
          if (pendingPhoto.isNotEmpty) ...{
            'photoUrl': pendingPhoto,
            'pendingPhotoUrl': FieldValue.delete(),
          },
        },
        SetOptions(merge: true),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Customer $name VERIFIED ✓'),
          backgroundColor: Colors.green.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
  }

  Future<void> _reject(
    String uid,
    String name, {
    Map<String, dynamic>? data,
  }) async {
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) => _KycRejectionDialog(name: name),
    );
    if (reason == null || reason.isEmpty) return;
    try {
      if (_isPhotoOnlyReview(data)) {
        await FirebaseFunctions.instance
            .httpsCallable(
              'hubReviewCustomerPhoto',
              options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
            )
            .call<Map<String, dynamic>>({
          'customerId': uid,
          'approved': false,
          'rejectionReason': reason,
        });
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$name profile photo REJECTED.'),
            backgroundColor: Colors.red.shade800,
          ),
        );
        return;
      }

      await _db.collection('users').doc(uid).set(
        {
          'verificationStatus': CustomerVerification.rejected,
          CustomerVerification.fieldStatus: CustomerVerification.rejected,
          'isPendingReview': false,
          'isProfileVerified': false,
          CustomerVerification.fieldIsVerified: false,
          'rejectionReason': reason,
          CustomerVerification.fieldRejectionReason: reason,
          'reviewedAt': FieldValue.serverTimestamp(),
          'reviewedBy': _currentReviewer(),
          'verificationReviewedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Customer $name REJECTED.'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(FriendlyErrorMapper.format(e)),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<QueryDocumentSnapshot<Map<String, dynamic>>>>(
      stream: _queue(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting && !snapshot.hasData) {
          return const SeseListSkeleton(itemCount: 4);
        }
        if (snapshot.hasError) {
          if (isHubSessionExpiredError(snapshot.error)) {
            return const HubSessionExpiredView(
                contextLabel: 'customer verifications');
          }
          return Center(
            child: Text('Failed to load: ${FriendlyErrorMapper.format(snapshot.error)}'),
          );
        }
        final docs = snapshot.data ?? [];
        if (docs.isEmpty) {
          return const Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.check_circle_outline,
                    size: 64, color: Colors.green),
                SizedBox(height: 16),
                Text('No pending customer verifications.'),
              ],
            ),
          );
        }
        return ListView.builder(
          padding: const EdgeInsets.all(16),
          itemCount: docs.length + 1,
          itemBuilder: (context, index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Row(
                  children: [
                    const Text(
                      'Customer Verification Queue',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    HubCountBadge(count: docs.length),
                  ],
                ),
              );
            }
            final doc = docs[index - 1];
            final data = doc.data();
            final kyc = data[CustomerVerification.fieldKycData];
            final kycMap = kyc is Map
                ? Map<String, dynamic>.from(kyc)
                : <String, dynamic>{};

            final combinedName =
                '${data['firstName'] ?? ''} ${data['lastName'] ?? ''}'.trim();
            final name = (kycMap['fullName'] ?? data['fullName'] ?? '')
                    .toString()
                    .trim()
                    .isNotEmpty
                ? (kycMap['fullName'] ?? data['fullName']).toString().trim()
                : (combinedName.isNotEmpty
                    ? combinedName
                    : ((data['displayName'] ?? '').toString().trim().isNotEmpty
                        ? data['displayName'].toString().trim()
                        : ((data['email'] ?? '').toString().trim().isNotEmpty
                            ? data['email'].toString().trim()
                            : ((data['sequentialId'] ?? '')
                                    .toString()
                                    .trim()
                                    .isNotEmpty
                                ? data['sequentialId'].toString().trim()
                                : 'Customer (Pending ID)'))));

            final phone = (data['phoneNumber'] ??
                    data['phoneNumberE164'] ??
                    data['phone'] ??
                    data['primaryPhone'] ??
                    data['contactPhone'] ??
                    kycMap['phone'] ??
                    kycMap['phoneNumber'] ??
                    kycMap['primaryPhone'] ??
                    '')
                .toString()
                .trim();
            final secondaryPhone = (data['secondaryPhone'] ??
                    data['secondaryPhoneNumber'] ??
                    kycMap['secondaryPhone'] ??
                    '')
                .toString()
                .trim();
            final email = (data['email'] ??
                    data['userEmail'] ??
                    data['contactEmail'] ??
                    data['emailAddress'] ??
                    kycMap['email'] ??
                    kycMap['userEmail'] ??
                    kycMap['contactEmail'] ??
                    kycMap['emailAddress'] ??
                    '')
                .toString()
                .trim();

            final contactParts = <String>[];
            if (phone.isNotEmpty) contactParts.add(phone);
            if (secondaryPhone.isNotEmpty && secondaryPhone != phone) {
              contactParts.add('Sec: $secondaryPhone');
            }
            if (email.isNotEmpty) contactParts.add(email);

            final pendingPhotoUrl = (data['pendingPhotoUrl'] ?? '').toString().trim();
            final isPhotoOnly = _isPhotoOnlyReview(data);
            final isProfileEditOnly = _isProfileEditOnly(data);
            final hasStagedEdit = DriverVerification.hasPendingProfileEdit(data);

            return Card(
              key: Key('customer_approval_${doc.id}'),
              margin: const EdgeInsets.only(bottom: 16),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ── Header row ──────────────────────────────────────────
                    Row(
                      children: [
                        CircleAvatar(
                          backgroundColor:
                              Theme.of(context).colorScheme.primaryContainer,
                          child: Text(
                            name.isNotEmpty ? name[0].toUpperCase() : 'C',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(name,
                                        style: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 16)),
                                  ),
                                  if ((data['sequentialId'] ?? '').toString().isNotEmpty) ...[
                                    const SizedBox(width: 8),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: Colors.blue.shade50,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(color: Colors.blue.shade300),
                                      ),
                                      child: Text(
                                        (data['sequentialId'] ?? '').toString(),
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.blue.shade800,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              Text(
                                contactParts.isNotEmpty
                                    ? contactParts.join(' · ')
                                    : 'No phone or email provided',
                                style: const TextStyle(
                                    color: Colors.grey, fontSize: 12),
                              ),
                            ],
                          ),
                        ),
                        Chip(
                          label: Text(
                            isProfileEditOnly
                                ? 'profile edit'
                                : (isPhotoOnly ? 'photo update' : 'pending'),
                          ),
                          backgroundColor: isProfileEditOnly || isPhotoOnly
                              ? Colors.blue.shade100
                              : Colors.orange.shade100,
                          labelStyle: TextStyle(
                              color: isProfileEditOnly || isPhotoOnly
                                  ? Colors.blue.shade900
                                  : Colors.orange.shade900,
                              fontSize: 11),
                        ),
                      ],
                    ),

                    if (hasStagedEdit) ...[
                      const SizedBox(height: 12),
                      PendingProfileUpdatesCard(
                        targetCollection: 'users',
                        targetUid: doc.id,
                        liveData: data,
                      ),
                    ],

                    const SizedBox(height: 16),

                    // ── Personal info ───────────────────────────────────────
                    _sectionLabel('Personal Information'),
                    Builder(builder: (context) {
                      final rawDob = kycMap['dateOfBirth'] ?? data['dateOfBirth'] ?? '';
                      final parsedDob = AgeVerificationRules.parseDob(rawDob);
                      final age = parsedDob != null
                          ? AgeVerificationRules.calculateAge(parsedDob)
                          : null;
                      final isMinor = data['isMinor'] == true ||
                          (age != null && age < AgeVerificationRules.minAdultAge);
                      final ec = EmergencyContactModel.fromMap(
                        data['emergencyContact'] ?? kycMap['emergencyContact'],
                      );
                      final phoneNorm = (data['phoneNormalized'] ??
                              AgeVerificationRules.normalizePhone(
                                  (data['phoneNumber'] ?? '').toString()))
                          .toString();

                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (isMinor) ...[
                            Container(
                              margin: const EdgeInsets.only(bottom: 8),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 6),
                              decoration: BoxDecoration(
                                color: Colors.deepPurple.shade50,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                    color: Colors.deepPurple.shade200),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.family_restroom,
                                      size: 16,
                                      color: Colors.deepPurple.shade700),
                                  const SizedBox(width: 6),
                                  Text(
                                    age != null
                                        ? 'MINOR ACCOUNT (Age $age)'
                                        : 'MINOR ACCOUNT (Under 18)',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.deepPurple.shade800,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          _fact('DOB', rawDob.toString()),
                          if (ec != null) ...[
                            _sectionLabel('Parent / Guardian Emergency Contact'),
                            _fact('Contact Name', ec.fullName),
                            _fact('Relationship', ec.relationship),
                            _fact('Phone', ec.phoneNormalized),
                            _fact(
                              'Guardian Confirmed',
                              ec.guardianConfirmed ? 'Yes' : 'No',
                            ),
                          ],
                          StreamBuilder<List<FamilyLink>>(
                            stream: FamilyProfileService().streamFamilyLinks(
                              uid: doc.id,
                              phoneNormalized: phoneNorm,
                            ),
                            builder: (ctx, famSnap) {
                              final famLinks = famSnap.data ?? const [];
                              if (famLinks.isEmpty) {
                                return const SizedBox.shrink();
                              }
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  _sectionLabel(
                                      'Linked Family Status (${famLinks.length})'),
                                  ...famLinks.map((l) => _fact(
                                        l.relationship,
                                        '${l.parentName.isNotEmpty ? l.parentName : l.parentPhoneNormalized} (${l.status})',
                                      )),
                                ],
                              );
                            },
                          ),
                        ],
                      );
                    }),
                    _fact('Gender', kycMap['gender'] ?? ''),
                    _fact('Address', kycMap['residentialAddress'] ?? data['homeAddress'] ?? ''),

                    // ── Employment ──────────────────────────────────────────
                    if ((kycMap['occupation'] ?? '').toString().isNotEmpty) ...[
                      _sectionLabel('Employment / Organisation'),
                      _fact('Occupation', kycMap['occupation'] ?? ''),
                      _fact('Org Name', kycMap['orgName'] ?? ''),
                      _fact('Org Address', kycMap['orgAddress'] ?? ''),
                    ],

                    // ── ID ──────────────────────────────────────────────────
                    _sectionLabel('Government ID'),
                    _fact(
                      'ID',
                      '${kycMap['idType'] ?? data['verificationIdType'] ?? ''}: '
                          '${kycMap['idNumber'] ?? data['verificationIdNumber'] ?? ''}',
                    ),

                    const SizedBox(height: 10),

                    // ── AI First-Pass Review Findings ───────────────────────
                    AiReviewReportCard(data: data),

                    // ── Document photo chips ────────────────────────────────
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _docChip('Proof of Address',
                            Icons.home_outlined,
                            kycMap['proofOfAddressUrl'] ?? ''),
                        _docChip('ID Front',
                            Icons.badge_outlined,
                            kycMap['idFrontUrl'] ?? data['idFrontUrl'] ?? ''),
                        _docChip('ID Back',
                            Icons.badge_outlined,
                            kycMap['idBackUrl'] ?? data['idBackUrl'] ?? ''),
                        _docChip('Live Selfie',
                            Icons.photo_camera_outlined,
                            kycMap['selfieUrl'] ??
                                data['verificationSelfieUrl'] ??
                                data['selfieUrl'] ?? ''),
                        if (pendingPhotoUrl.isNotEmpty) ...[
                          _docChip('Pending Profile Photo',
                              Icons.add_a_photo_outlined, pendingPhotoUrl),
                          _docChip('Current Photo', Icons.person_outline,
                              (data['photoUrl'] ?? '').toString().trim()),
                        ],
                      ],
                    ),

                    const SizedBox(height: 12),

                    // ── Action buttons ──────────────────────────────────────
                    if (!isProfileEditOnly || isPhotoOnly)
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton(
                              onPressed: () => _reject(doc.id, name, data: data),
                              style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.red.shade700),
                              child: Text(isPhotoOnly ? 'Reject Photo' : 'Reject'),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: FilledButton(
                              onPressed: () => _approve(doc.id, name, data: data),
                              style: FilledButton.styleFrom(
                                  backgroundColor: Colors.green.shade700),
                              child: Text(
                                  isPhotoOnly ? 'Approve Photo ✓' : 'Verify ✓'),
                            ),
                          ),
                        ],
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

  Widget _sectionLabel(String label) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 4),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.bold,
          color: Theme.of(context).colorScheme.primary,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  Widget _fact(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(label,
                style: const TextStyle(
                    fontWeight: FontWeight.w600, fontSize: 12)),
          ),
          Expanded(
            child: Text(value.isEmpty ? '—' : value,
                style: const TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget _docChip(String label, IconData icon, String url) {
    if (url.isEmpty) return const SizedBox.shrink();
    return CachedDocumentThumbnailChip(
      imageUrl: url,
      label: label,
      fallbackIcon: icon,
    );
  }
}

// ── Rejection dialog ──────────────────────────────────────────────────────────

class _KycRejectionDialog extends StatefulWidget {
  final String name;

  const _KycRejectionDialog({required this.name});

  @override
  State<_KycRejectionDialog> createState() => _KycRejectionDialogState();
}

class _KycRejectionDialogState extends State<_KycRejectionDialog> {
  final _ctrl = TextEditingController();
  String _preset = '';

  static const _reasons = [
    'Blurry or unreadable document image',
    'Name mismatch between ID and form',
    'Invalid or expired ID number',
    'Selfie does not match ID photo',
    'Proof of address insufficient',
    'Other (specify below)',
  ];

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  String get _finalReason =>
      _preset.isEmpty || _preset == 'Other (specify below)'
          ? _ctrl.text.trim()
          : _preset;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Reject ${widget.name}?'),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Select a reason:',
                style: TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            ..._reasons.map((r) => RadioListTile<String>(
                  title: Text(r, style: const TextStyle(fontSize: 13)),
                  value: r,
                  groupValue: _preset,
                  dense: true,
                  onChanged: (v) => setState(() => _preset = v ?? ''),
                )),
            const SizedBox(height: 8),
            TextField(
              controller: _ctrl,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: 'Additional notes (optional)',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _finalReason.isEmpty
              ? null
              : () => Navigator.pop(context, _finalReason),
          style: FilledButton.styleFrom(
              backgroundColor: Colors.red.shade700),
          child: const Text('Reject'),
        ),
      ],
    );
  }
}
