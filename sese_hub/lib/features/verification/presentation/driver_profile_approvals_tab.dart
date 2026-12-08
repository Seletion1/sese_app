import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../auth/hub_session_guard.dart';
import '../../../widgets/ai_review_report_card.dart';
import '../../../widgets/flag_revoke_verification_dialog.dart';
import '../../../widgets/hub_badge.dart';

/// Driver profile audit queue (Step 2 onboarding submissions).
///
/// Lists `drivers` documents awaiting manual document audit
/// (`verificationStatus` in `pending` / `pending_onboarding` / legacy
/// `PENDING`), rendering personal details, government ID captures, the
/// camera-only live selfie, and the emergency contact. Approving sets
/// `isProfileVerified: true`, `isActive: true`, and `verificationStatus:
/// 'approved'`; `canGoOnline` is recomputed (true only when a vehicle is
/// hub-approved too). Rejecting records `verificationStatus: 'rejected'`.
class DriverProfileApprovalsTab extends StatefulWidget {
  final FirebaseFirestore? firestore;

  const DriverProfileApprovalsTab({super.key, this.firestore});

  @override
  State<DriverProfileApprovalsTab> createState() =>
      _DriverProfileApprovalsTabState();
}

class _DriverProfileApprovalsTabState
    extends State<DriverProfileApprovalsTab> {
  FirebaseFirestore get _db => widget.firestore ?? FirebaseFirestore.instance;
  bool _showIncompleteOnboarding = false;

  @override
  void initState() {
    super.initState();
    // Force-refresh the ID token BEFORE the three WatchStreams open.
    ensureFreshHubIdToken();
  }

  Stream<List<QueryDocumentSnapshot<Map<String, dynamic>>>> _queue({
    required bool showIncomplete,
  }) {
    try {
      final stream1 = _db
          .collection('drivers')
          .where('profileStatus', isEqualTo: 'pending_verification')
          .snapshots();
      final stream2 = _db
          .collection('drivers')
          .where('isPendingReview', isEqualTo: true)
          .snapshots();
      final stream3 = _db
          .collection('drivers')
          .where(DriverVerification.fieldStatus, whereIn: [
            DriverVerification.pending,
            DriverVerification.pendingReview,
            DriverVerification.pendingHumanReview,
            'submitted',
            DriverVerification.pendingOnboarding,
            'PENDING',
          ])
          .snapshots();
      final stream4 = _db
          .collection('drivers')
          .where(DriverVerification.fieldIsPendingPhotoReview, isEqualTo: true)
          .snapshots();
      final stream5 = _db
          .collection('drivers')
          .where('isPendingProfileUpdate', isEqualTo: true)
          .snapshots();
      final stream6 = _db
          .collection('drivers')
          .where('hasPendingProfileEdit', isEqualTo: true)
          .snapshots();

      late final StreamController<List<QueryDocumentSnapshot<Map<String, dynamic>>>> controller;
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> map1 = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> map2 = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> map3 = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> map4 = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> map5 = {};
      Map<String, QueryDocumentSnapshot<Map<String, dynamic>>> map6 = {};

      StreamSubscription? sub1;
      StreamSubscription? sub2;
      StreamSubscription? sub3;
      StreamSubscription? sub4;
      StreamSubscription? sub5;
      StreamSubscription? sub6;

      void emit() {
        final combined = <String, QueryDocumentSnapshot<Map<String, dynamic>>>{};
        for (final doc in [
          ...map1.values,
          ...map2.values,
          ...map3.values,
          ...map4.values,
          ...map5.values,
          ...map6.values,
        ]) {
          final matches = showIncomplete
              ? DriverVerification.isIncompleteOnboardingDoc(doc.data())
              : DriverVerification.isPendingDriverKycDoc(doc.data());
          if (!matches) {
            continue;
          }
          combined[doc.id] = doc;
        }
        if (!controller.isClosed) {
          controller.add(combined.values.toList());
        }
      }

      controller = StreamController<List<QueryDocumentSnapshot<Map<String, dynamic>>>>.broadcast(
        onListen: () {
          sub1 = stream1.listen((snap) {
            map1 = {for (var d in snap.docs) d.id: d};
            emit();
          }, onError: (e) {
            if (map2.isEmpty && map3.isEmpty && map4.isEmpty) {
              controller.addError(e);
            }
          });
          sub2 = stream2.listen((snap) {
            map2 = {for (var d in snap.docs) d.id: d};
            emit();
          }, onError: (e) {
            if (map1.isEmpty && map3.isEmpty && map4.isEmpty) {
              controller.addError(e);
            }
          });
          sub3 = stream3.listen((snap) {
            map3 = {for (var d in snap.docs) d.id: d};
            emit();
          }, onError: (e) {
            if (map1.isEmpty && map2.isEmpty && map4.isEmpty) {
              controller.addError(e);
            }
          });
          sub4 = stream4.listen((snap) {
            map4 = {for (var d in snap.docs) d.id: d};
            emit();
          }, onError: (e) {
            if (map1.isEmpty && map2.isEmpty && map3.isEmpty) {
              controller.addError(e);
            }
          });
          sub5 = stream5.listen((snap) {
            map5 = {for (var d in snap.docs) d.id: d};
            emit();
          }, onError: (_) {});
          sub6 = stream6.listen((snap) {
            map6 = {for (var d in snap.docs) d.id: d};
            emit();
          }, onError: (_) {});
        },
        onCancel: () async {
          await sub1?.cancel();
          await sub2?.cancel();
          await sub3?.cancel();
          await sub4?.cancel();
          await sub5?.cancel();
          await sub6?.cancel();
          if (!controller.isClosed) {
            await controller.close();
          }
        },
      );

      return controller.stream;
    } catch (_) {
      return Stream.value(const []);
    }
  }

  Future<void> _recomputeCanGoOnline(String driverId) async {
    try {
      final doc = await _db.collection('drivers').doc(driverId).get();
      final data = doc.data();
      if (data == null) return;
      final canGoOnline = data[DriverVerification.fieldProfileVerified] ==
              true &&
          data[DriverVerification.fieldVehicleVerified] == true;
      await _db.collection('drivers').doc(driverId).set(
        {DriverVerification.fieldCanGoOnline: canGoOnline},
        SetOptions(merge: true),
      );
    } catch (_) {}
  }

  Future<void> _mirrorDriverStatusToUser(
    String driverId,
    Map<String, dynamic> fields,
  ) async {
    try {
      final userRef = _db.collection('users').doc(driverId);
      final snap = await userRef.get();
      if (snap.exists) {
        await userRef.set(fields, SetOptions(merge: true));
      }
    } catch (_) {}
  }

  Future<void> _approve(
    String driverId,
    String name, {
    Map<String, dynamic>? data,
  }) async {
    try {
      final pendingPhotoUrl =
          (data?[DriverVerification.fieldPendingPhotoUrl] ?? '')
              .toString()
              .trim();
      final rawStatus =
          (data?[DriverVerification.fieldStatus] ?? '').toString().trim().toLowerCase();
      final isFullKycPending = rawStatus == 'pending_review' ||
          rawStatus == 'pending_human_review' ||
          rawStatus == 'pending' ||
          rawStatus == 'submitted' ||
          data?['isPendingReview'] == true;
      final isPhotoOnlyApprove = pendingPhotoUrl.isNotEmpty &&
          !isFullKycPending &&
          data?[DriverVerification.fieldProfileVerified] != true;

      String reviewer = '';
      try {
        final u = FirebaseAuth.instance.currentUser;
        reviewer = (u?.email?.isNotEmpty == true ? u!.email! : u?.uid) ?? '';
      } catch (_) {}
      final update = isPhotoOnlyApprove
          ? <String, dynamic>{
              'photoUrl': pendingPhotoUrl,
              'selfieUrl': pendingPhotoUrl,
              DriverVerification.fieldPendingPhotoUrl: FieldValue.delete(),
              DriverVerification.fieldIsPendingPhotoReview: false,
              DriverVerification.fieldPhotoVerificationStatus: 'approved',
              DriverVerification.fieldPhotoRejectionReason: FieldValue.delete(),
              DriverVerification.fieldLastPhotoApprovedAt:
                  FieldValue.serverTimestamp(),
              'updatedAt': FieldValue.serverTimestamp(),
            }
          : <String, dynamic>{
              'profileStatus': 'approved',
              DriverVerification.fieldStatus: DriverVerification.approved,
              DriverVerification.fieldProfileVerified: true,
              'isPendingReview': false,
              'isActive': true,
              'complianceBlocked': false,
              'complianceBlockedReason': '',
              'rejectionReason': '',
              'profileRejectionReason': '',
              'reviewedAt': FieldValue.serverTimestamp(),
              'reviewedBy': reviewer,
              'profileApprovedAt': FieldValue.serverTimestamp(),
              DriverVerification.fieldLastPhotoApprovedAt:
                  FieldValue.serverTimestamp(),
              if (pendingPhotoUrl.isNotEmpty) ...{
                'photoUrl': pendingPhotoUrl,
                'selfieUrl': pendingPhotoUrl,
                DriverVerification.fieldPendingPhotoUrl: FieldValue.delete(),
                DriverVerification.fieldIsPendingPhotoReview: false,
                DriverVerification.fieldPhotoVerificationStatus: 'approved',
                DriverVerification.fieldPhotoRejectionReason: FieldValue.delete(),
              },
            };
      await _db.collection('drivers').doc(driverId).set(
            update,
            SetOptions(merge: true),
          );
      await _mirrorDriverStatusToUser(driverId, update);
      await _recomputeCanGoOnline(driverId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(pendingPhotoUrl.isNotEmpty
              ? 'Driver $name photo & profile APPROVED.'
              : 'Driver $name profile APPROVED.'),
          backgroundColor: Colors.green.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error approving profile: $e'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
  }

  Future<void> _reject(
    String driverId,
    String name, {
    Map<String, dynamic>? data,
  }) async {
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) => _DriverProfileRejectionDialog(name: name),
    );
    if (reason == null || reason.isEmpty) return;
    try {
      final pendingPhotoUrl =
          (data?[DriverVerification.fieldPendingPhotoUrl] ?? '')
              .toString()
              .trim();
      final rawStatus =
          (data?[DriverVerification.fieldStatus] ?? '').toString().trim().toLowerCase();
      final isFullKycPending = rawStatus == 'pending_review' ||
          rawStatus == 'pending_human_review' ||
          rawStatus == 'pending' ||
          rawStatus == 'submitted' ||
          data?['isPendingReview'] == true;
      final isPhotoOnlyResubmission = pendingPhotoUrl.isNotEmpty &&
          (data?[DriverVerification.fieldProfileVerified] == true ||
              !isFullKycPending);
      final update = isPhotoOnlyResubmission
          ? <String, dynamic>{
              DriverVerification.fieldIsPendingPhotoReview: false,
              DriverVerification.fieldPhotoVerificationStatus: 'rejected',
              DriverVerification.fieldPhotoRejectionReason: reason,
              DriverVerification.fieldPendingPhotoUrl: FieldValue.delete(),
            }
          : <String, dynamic>{
              'profileStatus': 'rejected',
              DriverVerification.fieldStatus: DriverVerification.rejected,
              DriverVerification.fieldProfileVerified: false,
              'isPendingReview': false,
              'canGoOnline': false,
              'isActive': false,
              'rejectionReason': reason,
              'profileRejectionReason': reason,
              'reviewedAt': FieldValue.serverTimestamp(),
              'reviewedBy': () {
                try {
                  final u = FirebaseAuth.instance.currentUser;
                  return (u?.email?.isNotEmpty == true ? u!.email! : u?.uid) ?? '';
                } catch (_) {
                  return '';
                }
              }(),
              if (pendingPhotoUrl.isNotEmpty) ...{
                DriverVerification.fieldIsPendingPhotoReview: false,
                DriverVerification.fieldPhotoVerificationStatus: 'rejected',
                DriverVerification.fieldPhotoRejectionReason: reason,
                DriverVerification.fieldPendingPhotoUrl: FieldValue.delete(),
              },
            };
      await _db.collection('drivers').doc(driverId).set(
            update,
            SetOptions(merge: true),
          );
      await _mirrorDriverStatusToUser(driverId, update);
      await _recomputeCanGoOnline(driverId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(isPhotoOnlyResubmission
              ? 'Driver $name resubmitted photo REJECTED.'
              : 'Driver $name profile REJECTED.'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error rejecting profile: $e'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
            children: [
              FilterChip(
                key: const Key('filter_ready_for_review'),
                label: const Text('Ready for Review'),
                selected: !_showIncompleteOnboarding,
                onSelected: (_) {
                  if (_showIncompleteOnboarding) {
                    setState(() => _showIncompleteOnboarding = false);
                  }
                },
              ),
              const SizedBox(width: 8),
              FilterChip(
                key: const Key('filter_incomplete_signups'),
                label: const Text('Incomplete Sign-Ups'),
                selected: _showIncompleteOnboarding,
                onSelected: (_) {
                  if (!_showIncompleteOnboarding) {
                    setState(() => _showIncompleteOnboarding = true);
                  }
                },
              ),
            ],
          ),
        ),
        Expanded(
          child: StreamBuilder<List<QueryDocumentSnapshot<Map<String, dynamic>>>>(
            stream: _queue(showIncomplete: _showIncompleteOnboarding),
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting &&
                  !snapshot.hasData) {
                return const SeseListSkeleton(itemCount: 4);
              }
              if (snapshot.hasError) {
                if (isHubSessionExpiredError(snapshot.error)) {
                  return const HubSessionExpiredView(
                      contextLabel: 'driver profiles');
                }
                return Center(
                  child: Text('Failed to load driver profiles: ${snapshot.error}'),
                );
              }
              final docs = snapshot.data ?? [];
              if (docs.isEmpty) {
                return Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.check_circle_outline,
                          size: 64, color: Colors.green),
                      const SizedBox(height: 16),
                      Text(
                        _showIncompleteOnboarding
                            ? 'No incomplete driver sign-ups.'
                            : 'No pending driver profiles ready for review.',
                      ),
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
                          Text(
                            _showIncompleteOnboarding
                                ? 'Incomplete Sign-Ups (KYC Not Submitted)'
                                : 'Driver Profile Verification Queue',
                            style: const TextStyle(
                                fontWeight: FontWeight.bold, fontSize: 16),
                          ),
                          HubCountBadge(count: docs.length),
                        ],
                      ),
                    );
                  }
                  final doc = docs[index - 1];
                  final data = doc.data();
                  final combinedName =
                      '${data['firstName'] ?? ''} ${data['lastName'] ?? ''}'.trim();
                  final name = (data['fullName'] ?? '').toString().trim().isNotEmpty
                      ? data['fullName'].toString().trim()
                      : (combinedName.isNotEmpty
                          ? combinedName
                          : ((data['displayName'] ?? '').toString().trim().isNotEmpty
                              ? data['displayName'].toString().trim()
                              : ((data['email'] ?? '').toString().trim().isNotEmpty
                                  ? data['email'].toString().trim()
                                  : doc.id)));
                  return _DriverProfileCard(
                    key: Key('driver_profile_card_${doc.id}'),
                    driverId: doc.id,
                    data: data,
                    firestore: _db,
                    onRecomputeCanGoOnline: _recomputeCanGoOnline,
                    onQuickApprove: _showIncompleteOnboarding
                        ? null
                        : () => _approve(doc.id, name, data: data),
                    onQuickReject: () => _reject(doc.id, name, data: data),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Local state holder for a single field's hub review decision.
class _FieldDecision {
  final String status; // 'approved' | 'rejected'
  final String reason; // required when rejected
  const _FieldDecision({required this.status, this.reason = ''});
  bool get isApproved => status == 'approved';
  bool get isRejected => status == 'rejected';
}

/// Stateful card representing one driver pending profile review.
///
/// Renders per-field approve/reject toggles for identity fields and
/// document thumbnails, then submits a consolidated `fieldReviewStatus`
/// map to Firestore with an overall `verificationStatus` derived from
/// the individual decisions.
class _DriverProfileCard extends StatefulWidget {
  final String driverId;
  final Map<String, dynamic> data;
  final FirebaseFirestore firestore;
  final Future<void> Function(String driverId) onRecomputeCanGoOnline;
  final VoidCallback? onQuickApprove;
  final VoidCallback? onQuickReject;

  const _DriverProfileCard({
    super.key,
    required this.driverId,
    required this.data,
    required this.firestore,
    required this.onRecomputeCanGoOnline,
    this.onQuickApprove,
    this.onQuickReject,
  });

  @override
  State<_DriverProfileCard> createState() => _DriverProfileCardState();
}

class _DriverProfileCardState extends State<_DriverProfileCard> {
  /// Map of fieldId → current decision for this review session.
  final Map<String, _FieldDecision> _decisions = {};

  /// Text controllers for rejection reasons; keyed by fieldId.
  final Map<String, TextEditingController> _reasonControllers = {};

  bool _submitting = false;

  @override
  void dispose() {
    for (final c in _reasonControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  TextEditingController _reasonCtrl(String fieldId) {
    return _reasonControllers.putIfAbsent(
        fieldId, () => TextEditingController());
  }

  void _decide(String fieldId, String status) {
    setState(() {
      _decisions[fieldId] =
          _FieldDecision(status: status, reason: _reasonCtrl(fieldId).text.trim());
    });
  }

  Future<void> _submitReview() async {
    if (_submitting) return;
    // Build fieldReviewStatus map from current decisions
    final Map<String, Map<String, dynamic>> fieldReviewStatus = {};
    for (final entry in _decisions.entries) {
      final reason = entry.value.isRejected
          ? _reasonCtrl(entry.key).text.trim()
          : null;
      if (entry.value.isRejected && (reason == null || reason.isEmpty)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Please provide a rejection reason for "${entry.key}".'),
            backgroundColor: Colors.red.shade700,
          ),
        );
        return;
      }
      fieldReviewStatus[entry.key] = {
        'status': entry.value.status,
        if (reason != null && reason.isNotEmpty) 'reason': reason,
      };
    }

    final pendingPhotoUrl =
        (widget.data[DriverVerification.fieldPendingPhotoUrl] ?? '')
            .toString()
            .trim();
    final rawStatus = (widget.data[DriverVerification.fieldStatus] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final isFullKycPending = rawStatus == 'pending_review' ||
        rawStatus == 'pending_human_review' ||
        rawStatus == 'pending' ||
        rawStatus == 'submitted' ||
        widget.data['isPendingReview'] == true;
    final isPhotoOnlyResubmission = pendingPhotoUrl.isNotEmpty &&
        (widget.data[DriverVerification.fieldProfileVerified] == true ||
            !isFullKycPending);
    final photoDecisionKey =
        pendingPhotoUrl.isNotEmpty ? 'pendingPhoto' : 'selfie';

    final anyRejected = _decisions.values.any((d) => d.isRejected);
    final allKeyFieldsApproved = isPhotoOnlyResubmission
        ? (_decisions['pendingPhoto']?.isApproved == true)
        : ['homeAddress', 'idFront', photoDecisionKey]
            .every((f) => _decisions[f]?.isApproved == true);

    String overallStatus;
    bool isProfileVerified;
    if (isPhotoOnlyResubmission) {
      overallStatus = _decisions['pendingPhoto']?.isRejected == true
          ? DriverVerification.rejected
          : (_decisions['pendingPhoto']?.isApproved == true
              ? DriverVerification.approved
              : DriverVerification.pending);
      isProfileVerified =
          widget.data[DriverVerification.fieldProfileVerified] == true;
    } else if (anyRejected) {
      overallStatus = DriverVerification.rejected;
      isProfileVerified = false;
    } else if (allKeyFieldsApproved && _decisions.isNotEmpty) {
      overallStatus = DriverVerification.approved;
      isProfileVerified = true;
    } else {
      overallStatus = DriverVerification.pending;
      isProfileVerified = false;
    }

    final rejectedSummary = _decisions.entries
        .where((e) => e.value.isRejected)
        .map((e) {
          final reason = _reasonCtrl(e.key).text.trim();
          return '${e.key}: $reason';
        })
        .join('; ');

    setState(() => _submitting = true);
    try {
      final Map<String, dynamic> update;
      if (isPhotoOnlyResubmission) {
        if (overallStatus == DriverVerification.approved) {
          update = <String, dynamic>{
            DriverVerification.fieldReviewStatus: fieldReviewStatus,
            'photoUrl': pendingPhotoUrl,
            'selfieUrl': pendingPhotoUrl,
            DriverVerification.fieldPendingPhotoUrl: FieldValue.delete(),
            DriverVerification.fieldIsPendingPhotoReview: false,
            DriverVerification.fieldPhotoVerificationStatus: 'approved',
            DriverVerification.fieldPhotoRejectionReason: FieldValue.delete(),
            DriverVerification.fieldLastPhotoApprovedAt:
                FieldValue.serverTimestamp(),
          };
        } else if (overallStatus == DriverVerification.rejected) {
          update = <String, dynamic>{
            DriverVerification.fieldReviewStatus: fieldReviewStatus,
            DriverVerification.fieldPendingPhotoUrl: FieldValue.delete(),
            DriverVerification.fieldIsPendingPhotoReview: false,
            DriverVerification.fieldPhotoVerificationStatus: 'rejected',
            DriverVerification.fieldPhotoRejectionReason: rejectedSummary,
          };
        } else {
          update = <String, dynamic>{
            DriverVerification.fieldReviewStatus: fieldReviewStatus,
          };
        }
      } else {
        update = <String, dynamic>{
          DriverVerification.fieldReviewStatus: fieldReviewStatus,
          DriverVerification.fieldStatus: overallStatus,
          DriverVerification.fieldProfileVerified: isProfileVerified,
          'isPendingReview': false,
          'isActive': isProfileVerified,
        };
        if (overallStatus == DriverVerification.approved) {
          update['profileApprovedAt'] = FieldValue.serverTimestamp();
          update[DriverVerification.fieldLastPhotoApprovedAt] =
              FieldValue.serverTimestamp();
          update['profileStatus'] = 'approved';
          if (pendingPhotoUrl.isNotEmpty) {
            update['photoUrl'] = pendingPhotoUrl;
            update['selfieUrl'] = pendingPhotoUrl;
            update[DriverVerification.fieldPendingPhotoUrl] =
                FieldValue.delete();
            update[DriverVerification.fieldIsPendingPhotoReview] = false;
            update[DriverVerification.fieldPhotoVerificationStatus] =
                'approved';
            update[DriverVerification.fieldPhotoRejectionReason] =
                FieldValue.delete();
          }
        } else if (overallStatus == DriverVerification.rejected) {
          update[DriverVerification.fieldProfileRejectionReason] =
              rejectedSummary;
          update['profileStatus'] = 'rejected';
          if (pendingPhotoUrl.isNotEmpty) {
            update[DriverVerification.fieldIsPendingPhotoReview] = false;
            update[DriverVerification.fieldPhotoVerificationStatus] =
                'rejected';
            update[DriverVerification.fieldPhotoRejectionReason] =
                rejectedSummary;
            update[DriverVerification.fieldPendingPhotoUrl] =
                FieldValue.delete();
          }
        }
      }
      await widget.firestore.collection('drivers').doc(widget.driverId).set(
            update,
            SetOptions(merge: true),
          );
      try {
        final userRef = widget.firestore.collection('users').doc(widget.driverId);
        final snap = await userRef.get();
        if (snap.exists) {
          await userRef.set(update, SetOptions(merge: true));
        }
      } catch (_) {}
      await widget.onRecomputeCanGoOnline(widget.driverId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Review submitted: $overallStatus'),
          backgroundColor: overallStatus == DriverVerification.approved
              ? Colors.green.shade800
              : Colors.red.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error submitting review: $e'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Widget _fieldReviewRow(String fieldId, String label, String value) {
    final decision = _decisions[fieldId];
    final isApproved = decision?.isApproved == true;
    final isRejected = decision?.isRejected == true;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label,
                      style: const TextStyle(
                          fontWeight: FontWeight.w600, fontSize: 12)),
                  Text(value.isEmpty ? '—' : value,
                      style: const TextStyle(fontSize: 12)),
                ],
              ),
            ),
            // Approve toggle
            GestureDetector(
              key: Key('approve_${fieldId}_${widget.driverId}'),
              onTap: () => _decide(fieldId, 'approved'),
              child: Container(
                margin: const EdgeInsets.only(left: 4),
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: isApproved
                      ? Colors.green.shade600
                      : Colors.green.shade50,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.green.shade300),
                ),
                child: Text('✓',
                    style: TextStyle(
                        color: isApproved ? Colors.white : Colors.green.shade700,
                        fontWeight: FontWeight.bold,
                        fontSize: 13)),
              ),
            ),
            // Reject toggle
            GestureDetector(
              key: Key('reject_${fieldId}_${widget.driverId}'),
              onTap: () => _decide(fieldId, 'rejected'),
              child: Container(
                margin: const EdgeInsets.only(left: 4),
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color:
                      isRejected ? Colors.red.shade600 : Colors.red.shade50,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.red.shade300),
                ),
                child: Text('✗',
                    style: TextStyle(
                        color:
                            isRejected ? Colors.white : Colors.red.shade700,
                        fontWeight: FontWeight.bold,
                        fontSize: 13)),
              ),
            ),
          ],
        ),
        if (isRejected) ...[
          const SizedBox(height: 4),
          TextField(
            controller: _reasonCtrl(fieldId),
            decoration: InputDecoration(
              hintText: 'Rejection reason for $label (required)',
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              isDense: true,
              border: const OutlineInputBorder(),
            ),
            style: const TextStyle(fontSize: 12),
            onChanged: (v) {
              _decisions[fieldId] =
                  _FieldDecision(status: 'rejected', reason: v.trim());
            },
          ),
        ],
        const SizedBox(height: 6),
      ],
    );
  }

  String _formatAddress(Map<String, dynamic> data) {
    final street =
        (data['homeAddress'] ?? data['address'] ?? '').toString().trim();
    final region = (data['stateOrRegion'] ?? '').toString().trim();
    final country = (data['country'] ?? '').toString().trim();
    final parts = [street, region, country].where((p) => p.isNotEmpty).toList();
    return parts.join(', ');
  }

  String _formatDate(dynamic raw) {
    if (raw == null) return '';
    final parsed = DocumentComplianceSummary.parseDate(raw);
    if (parsed != null) {
      final m = parsed.month.toString().padLeft(2, '0');
      final d = parsed.day.toString().padLeft(2, '0');
      return '${parsed.year}-$m-$d';
    }
    final s = raw.toString().trim();
    return s;
  }

  String _formatId(Map<String, dynamic> data) {
    final idType = (data['idType'] ?? '').toString().trim();
    final idNumber = (data['idNumber'] ?? '').toString().trim();
    if (idType.isEmpty && idNumber.isEmpty) return '';
    if (idType.isEmpty) return idNumber;
    if (idNumber.isEmpty) return idType;
    return '$idType: $idNumber';
  }

  String _formatKin(Map<String, dynamic> kin) {
    final name = (kin['name'] ?? '').toString().trim();
    final rel = (kin['relationship'] ?? '').toString().trim();
    final phone = (kin['phone'] ?? '').toString().trim();
    final left = rel.isNotEmpty && name.isNotEmpty
        ? '$name ($rel)'
        : (name.isNotEmpty ? name : rel);
    final parts = [left, phone].where((p) => p.isNotEmpty).toList();
    return parts.join(' • ');
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.data;
    final combinedName =
        '${data['firstName'] ?? ''} ${data['lastName'] ?? ''}'.trim();
    final name = (data['fullName'] ?? '').toString().trim().isNotEmpty
        ? data['fullName'].toString().trim()
        : (combinedName.isNotEmpty
            ? combinedName
            : ((data['displayName'] ?? '').toString().trim().isNotEmpty
                ? data['displayName'].toString().trim()
                : ((data['email'] ?? '').toString().trim().isNotEmpty
                    ? data['email'].toString().trim()
                    : widget.driverId)));
    final isIncomplete = DriverVerification.isIncompleteOnboardingDoc(data);
    final kin = data['emergencyContact'] is Map
        ? Map<String, dynamic>.from(data['emergencyContact'] as Map)
        : <String, dynamic>{};
    final selfieOrProfileUrl =
        (data['selfieUrl'] ?? data['photoUrl'] ?? data['photoURL'] ?? '')
            .toString()
            .trim();
    final contactParts = [
      (data['phoneNumber'] ?? data['phoneNumberE164'] ?? data['phone'] ?? '')
          .toString()
          .trim(),
      (data['email'] ?? '').toString().trim(),
    ].where((p) => p.isNotEmpty).toList();

    final pendingPhotoUrl = (data['pendingPhotoUrl'] ?? '').toString().trim();
    final isPhotoResubmission = data['isPendingPhotoReview'] == true ||
        data['photoVerificationStatus'] == 'pending_review' ||
        pendingPhotoUrl.isNotEmpty;
    final hasStagedProfileEdit = DriverVerification.hasPendingProfileEdit(data);
    final isVerifiedProfileEditOnly = hasStagedProfileEdit &&
        (data[DriverVerification.fieldProfileVerified] == true ||
            data['isVerified'] == true) &&
        !isPhotoResubmission;

    return Card(
      key: Key('driver_profile_${widget.driverId}'),
      margin: const EdgeInsets.only(bottom: 16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header row
            Row(
              children: [
                CircleAvatar(
                  backgroundColor:
                      Theme.of(context).colorScheme.primaryContainer,
                  child: Text(
                    name.isNotEmpty ? name[0].toUpperCase() : 'D',
                    style:
                        const TextStyle(fontWeight: FontWeight.bold),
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
                      if (contactParts.isNotEmpty)
                        Text(
                          contactParts.join(' • '),
                          style: const TextStyle(
                              color: Colors.grey, fontSize: 12),
                        ),
                    ],
                  ),
                ),
                Chip(
                  label: Text(
                    isVerifiedProfileEditOnly
                        ? 'Profile Update'
                        : (isPhotoResubmission
                            ? 'Resubmitted Photo'
                            : (isIncomplete
                                ? 'Incomplete Sign-Up'
                                : 'KYC Submitted')),
                  ),
                  backgroundColor: isVerifiedProfileEditOnly
                      ? Colors.blue.shade100
                      : (isPhotoResubmission
                          ? Colors.amber.shade100
                          : (isIncomplete
                              ? Colors.grey.shade200
                              : Colors.orange.shade100)),
                  labelStyle: TextStyle(
                    color: isVerifiedProfileEditOnly
                        ? Colors.blue.shade900
                        : (isPhotoResubmission
                            ? Colors.amber.shade900
                            : (isIncomplete
                                ? Colors.grey.shade800
                                : Colors.orange.shade900)),
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            if (hasStagedProfileEdit) ...[
              const SizedBox(height: 12),
              PendingProfileUpdatesCard(
                targetCollection: 'drivers',
                targetUid: widget.driverId,
                liveData: data,
              ),
            ],
            if (isIncomplete) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.amber.shade200),
                ),
                child: Text(
                  'Account created only — driver has not submitted Step 2 KYC details yet.',
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.amber.shade900,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            AiReviewReportCard(data: data),
            const Text('Per-Field Review',
                style: TextStyle(
                    fontWeight: FontWeight.bold, fontSize: 13)),
            const Divider(),
            _fieldReviewRow('homeAddress', 'Address', _formatAddress(data)),
            _fieldReviewRow('dateOfBirth', 'Date of Birth',
                _formatDate(data['dateOfBirth'])),
            _fieldReviewRow(
                'gender', 'Gender', (data['gender'] ?? '').toString().trim()),
            _fieldReviewRow('id', 'ID', _formatId(data)),
            if (_formatDate(data['idExpiryDate']).isNotEmpty)
              _fieldReviewRow('idExpiry', 'ID Expiry',
                  _formatDate(data['idExpiryDate'])),
            if (_formatDate(data['licenseExpiry']).isNotEmpty &&
                _formatDate(data['licenseExpiry']) !=
                    _formatDate(data['idExpiryDate']))
              _fieldReviewRow('licenseExpiry', "Driver's License Expiry",
                  _formatDate(data['licenseExpiry'])),
            if (_formatDate(data['inspectionExpiry']).isNotEmpty)
              _fieldReviewRow('inspectionExpiry', 'Inspection Expiry',
                  _formatDate(data['inspectionExpiry'])),
            if (_formatDate(data['insuranceExpiry']).isNotEmpty)
              _fieldReviewRow('insuranceExpiry', 'Insurance Expiry',
                  _formatDate(data['insuranceExpiry'])),
            _fieldReviewRow(
                'emergencyContact', 'Next of Kin', _formatKin(kin)),
            if ((kin['address'] ?? '').toString().trim().isNotEmpty)
              _fieldReviewRow('kinAddress', 'Kin Address',
                  kin['address'].toString().trim()),
            const SizedBox(height: 8),
            // Document thumbnail chips with per-field approve/reject (tappable/zoomable)
            if ((data['idFrontUrl'] ?? '').toString().trim().isNotEmpty) ...[
              _fieldReviewRow('idFront', 'ID Front', ''),
              CachedDocumentThumbnailChip(
                imageUrl: data['idFrontUrl'].toString().trim(),
                label: 'ID Front',
                fallbackIcon: Icons.badge_outlined,
              ),
              const SizedBox(height: 6),
            ],
            if ((data['idBackUrl'] ?? '').toString().trim().isNotEmpty) ...[
              _fieldReviewRow('idBack', 'ID Back', ''),
              CachedDocumentThumbnailChip(
                imageUrl: data['idBackUrl'].toString().trim(),
                label: 'ID Back',
                fallbackIcon: Icons.badge_outlined,
              ),
              const SizedBox(height: 6),
            ],
            if (pendingPhotoUrl.isNotEmpty) ...[
              _fieldReviewRow('pendingPhoto', 'Resubmitted Profile Photo', ''),
              Row(
                children: [
                  if (selfieOrProfileUrl.isNotEmpty) ...[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Active Photo',
                              style: TextStyle(fontSize: 11, color: Colors.grey)),
                          const SizedBox(height: 4),
                          CachedDocumentThumbnailChip(
                            imageUrl: selfieOrProfileUrl,
                            label: 'Active Photo',
                            fallbackIcon: Icons.photo_camera_outlined,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Resubmitted Photo',
                            style: TextStyle(fontSize: 11, color: Colors.amber)),
                        const SizedBox(height: 4),
                        CachedDocumentThumbnailChip(
                          imageUrl: pendingPhotoUrl,
                          label: 'Resubmitted Photo',
                          fallbackIcon: Icons.camera_alt_outlined,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
            ] else if (selfieOrProfileUrl.isNotEmpty) ...[
              _fieldReviewRow('selfie', 'Live Selfie / Profile Photo', ''),
              CachedDocumentThumbnailChip(
                imageUrl: selfieOrProfileUrl,
                label: 'Live Selfie / Profile Photo',
                fallbackIcon: Icons.photo_camera_outlined,
              ),
              const SizedBox(height: 6),
            ],
            if ((data['licenseRenewalUrl'] ?? '').toString().trim().isNotEmpty ||
                (data['inspectionRenewalUrl'] ?? '')
                    .toString()
                    .trim()
                    .isNotEmpty ||
                (data['insuranceRenewalUrl'] ?? '')
                    .toString()
                    .trim()
                    .isNotEmpty) ...[
              const SizedBox(height: 4),
              const Text('Uploaded Renewals',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if ((data['licenseRenewalUrl'] ?? '')
                      .toString()
                      .trim()
                      .isNotEmpty)
                    CachedDocumentThumbnailChip(
                      imageUrl: data['licenseRenewalUrl'].toString().trim(),
                      label: "Driver's License Renewal",
                      fallbackIcon: Icons.badge_outlined,
                    ),
                  if ((data['inspectionRenewalUrl'] ?? '')
                      .toString()
                      .trim()
                      .isNotEmpty)
                    CachedDocumentThumbnailChip(
                      imageUrl: data['inspectionRenewalUrl'].toString().trim(),
                      label: 'Inspection Renewal',
                      fallbackIcon: Icons.fact_check_outlined,
                    ),
                  if ((data['insuranceRenewalUrl'] ?? '')
                      .toString()
                      .trim()
                      .isNotEmpty)
                    CachedDocumentThumbnailChip(
                      imageUrl: data['insuranceRenewalUrl'].toString().trim(),
                      label: 'Insurance Renewal',
                      fallbackIcon: Icons.verified_user_outlined,
                    ),
                ],
              ),
              const SizedBox(height: 6),
            ],
            // Vehicle / Bike Details section
            _DriverVehiclesSummary(
              driverId: widget.driverId,
              firestore: widget.firestore,
              fallbackVehicleType:
                  (data['initialVehicleType'] ?? data['vehicleType'] ?? '')
                      .toString()
                      .trim(),
              fallbackLicenseNo: (data['licenseNo'] ??
                      data['licenseNumber'] ??
                      ((data['idType'] ?? '')
                              .toString()
                              .toLowerCase()
                              .contains('license')
                          ? (data['idNumber'] ?? '')
                          : ''))
                  .toString()
                  .trim(),
            ),
            const SizedBox(height: 12),
            if (!isIncomplete && !isVerifiedProfileEditOnly)
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: Key('submit_review_${widget.driverId}'),
                  icon: _submitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white),
                        )
                      : const Icon(Icons.rate_review_outlined),
                  label: Text(_submitting
                      ? 'Submitting…'
                      : 'Submit Field Review'),
                  onPressed: _submitting ? null : _submitReview,
                ),
              ),
            if (!isVerifiedProfileEditOnly &&
                (widget.onQuickApprove != null ||
                    widget.onQuickReject != null)) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  if (widget.onQuickReject != null)
                    Expanded(
                      child: OutlinedButton(
                        key: Key('quick_reject_${widget.driverId}'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.red.shade700,
                        ),
                        onPressed: _submitting ? null : widget.onQuickReject,
                        child: const Text('Quick Reject'),
                      ),
                    ),
                  if (widget.onQuickReject != null && widget.onQuickApprove != null)
                    const SizedBox(width: 8),
                  if (widget.onQuickApprove != null)
                    Expanded(
                      child: OutlinedButton(
                        key: Key('quick_approve_${widget.driverId}'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.green.shade700,
                        ),
                        onPressed: _submitting ? null : widget.onQuickApprove,
                        child: const Text('Quick Approve'),
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DriverProfileRejectionDialog extends StatefulWidget {  final String name;
  const _DriverProfileRejectionDialog({required this.name});

  @override
  State<_DriverProfileRejectionDialog> createState() =>
      _DriverProfileRejectionDialogState();
}

class _DriverProfileRejectionDialogState
    extends State<_DriverProfileRejectionDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Reject ${widget.name} profile?'),
      content: TextField(
        controller: _controller,
        decoration: const InputDecoration(
          labelText: 'Rejection reason (required)',
        ),
        maxLines: 3,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text.trim()),
          child: const Text('Reject'),
        ),
      ],
    );
  }
}

/// Renders a driver's submitted vehicle/bike details and zoomable document/photo
/// thumbnails from `drivers/{driverId}/vehicles`, with fallback to root fields.
class _DriverVehiclesSummary extends StatelessWidget {
  final String driverId;
  final FirebaseFirestore firestore;
  final String fallbackVehicleType;
  final String fallbackLicenseNo;

  const _DriverVehiclesSummary({
    required this.driverId,
    required this.firestore,
    required this.fallbackVehicleType,
    required this.fallbackLicenseNo,
  });

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: firestore
          .collection('drivers')
          .doc(driverId)
          .collection('vehicles')
          .snapshots(),
      builder: (context, snap) {
        final docs = snap.data?.docs ?? const [];
        if (docs.isEmpty &&
            fallbackVehicleType.isEmpty &&
            fallbackLicenseNo.isEmpty) {
          return const SizedBox.shrink();
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 8),
            const Text('Vehicle / Bike Details',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
            const SizedBox(height: 4),
            if (docs.isEmpty)
              Text(
                [
                  if (fallbackVehicleType.isNotEmpty) fallbackVehicleType,
                  if (fallbackLicenseNo.isNotEmpty)
                    'License: $fallbackLicenseNo',
                ].join(' • '),
                style: const TextStyle(fontSize: 12, color: Colors.black87),
              )
            else
              ...docs.map((vDoc) {
                final v = vDoc.data();
                final category = (v['category'] ?? '').toString().trim();
                final makeModel =
                    '${v['make'] ?? ''} ${v['model'] ?? ''}'.trim();
                final plate = (v['licensePlate'] ?? '').toString().trim();
                final vStatus =
                    (v['verificationStatus'] ?? v['status'] ?? '')
                        .toString()
                        .trim();
                final summary = [
                  if (category.isNotEmpty) category.toUpperCase(),
                  if (makeModel.isNotEmpty) makeModel,
                  if (plate.isNotEmpty) 'Plate: $plate',
                  if (vStatus.isNotEmpty) '($vStatus)',
                ].join(' • ');
                final docsMap = v['documents'] is Map
                    ? Map<String, dynamic>.from(v['documents'] as Map)
                    : <String, dynamic>{};
                final photoUrls = docsMap.entries
                    .where((e) => e.value.toString().trim().isNotEmpty)
                    .toList();
                final rawExpiries = v['documentExpiries'] is Map
                    ? Map<String, dynamic>.from(v['documentExpiries'] as Map)
                    : <String, dynamic>{};
                final parsedExpiries = <MapEntry<String, DateTime>>[];
                for (final e in rawExpiries.entries) {
                  final dt = DocumentComplianceSummary.parseDate(e.value);
                  if (dt != null) {
                    parsedExpiries.add(MapEntry(e.key, dt));
                  }
                }
                final vehicleCategory = VehicleCategory.fromString(category);
                final reqSlots =
                    VehicleDocumentRequirements.forCategory(vehicleCategory)
                        .slots;
                final slotLabelMap = {
                  for (final s in reqSlots) s.key: s.label,
                };
                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        summary.isEmpty ? vDoc.id : summary,
                        style: const TextStyle(fontSize: 12),
                      ),
                      if (photoUrls.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: photoUrls
                              .map(
                                (e) => CachedDocumentThumbnailChip(
                                  imageUrl: e.value.toString().trim(),
                                  label: slotLabelMap[e.key] ?? e.key,
                                  fallbackIcon: Icons.directions_bike_outlined,
                                ),
                              )
                              .toList(),
                        ),
                      ],
                      if (parsedExpiries.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: parsedExpiries.map((e) {
                            final d = e.value;
                            final expired = !d.isAfter(DateTime.now());
                            final soon = !expired &&
                                d.difference(DateTime.now()) <=
                                    const Duration(days: 7);
                            final label = slotLabelMap[e.key] ?? e.key;
                            final dateStr =
                                '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 8, vertical: 3),
                              decoration: BoxDecoration(
                                color: expired
                                    ? Colors.red.shade50
                                    : soon
                                        ? Colors.orange.shade50
                                        : Colors.green.shade50,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: expired
                                      ? Colors.red.shade300
                                      : soon
                                          ? Colors.orange.shade300
                                          : Colors.green.shade300,
                                ),
                              ),
                              child: Text(
                                '$label exp: $dateStr${expired ? " (EXPIRED)" : ""}',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: expired
                                      ? Colors.red.shade900
                                      : soon
                                          ? Colors.orange.shade900
                                          : Colors.green.shade900,
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                      ],
                    ],
                  ),
                );
              }),
          ],
        );
      },
    );
  }
}
