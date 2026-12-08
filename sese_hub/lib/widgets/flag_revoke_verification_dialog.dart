import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';

/// Resolves the canonical avatar/selfie URL across current and legacy fields.
String resolveCanonicalPhotoUrl(Map<String, dynamic> data) {
  final kyc = data['kycData'];
  final kycSelfie =
      kyc is Map ? (kyc['selfieUrl'] ?? '').toString().trim() : '';
  final candidates = [
    data['photoUrl'],
    data['photoURL'],
    data['selfieUrl'],
    kycSelfie,
    data['profileImageUrl'],
    data['avatarUrl'],
  ];
  for (final c in candidates) {
    final val = (c ?? '').toString().trim();
    if (val.isNotEmpty) return val;
  }
  return '';
}

/// Renders a prominent compliance / revocation banner in Hub inspector modals
/// whenever a `complianceNote` or `rejectionReason` is present.
Widget buildComplianceNoticeCard(
  BuildContext context, {
  required String complianceNote,
  required String rejectionReason,
}) {
  final note = complianceNote.trim();
  final reason = rejectionReason.trim();
  if (note.isEmpty && reason.isEmpty) return const SizedBox.shrink();

  return Card(
    color: Colors.amber.shade50,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: Colors.amber.shade400),
    ),
    margin: const EdgeInsets.only(bottom: 16),
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.policy_outlined, color: Colors.amber.shade900, size: 20),
              const SizedBox(width: 8),
              Text(
                'Compliance & Review Notice',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Colors.amber.shade900,
                ),
              ),
            ],
          ),
          if (reason.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Rejection / Reversal Reason: $reason',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ],
          if (note.isNotEmpty && note != reason) ...[
            const SizedBox(height: 6),
            Text(
              'Compliance Note: $note',
              style: const TextStyle(fontSize: 13),
            ),
          ],
        ],
      ),
    ),
  );
}

/// Shows an admin dialog to log a compliance/complaint note or revoke/revert
/// verification via the `hubFlagOrRevokeVerification` Cloud Function.
Future<bool> showFlagOrRevokeVerificationDialog(
  BuildContext context, {
  required String targetCollection,
  required String targetUid,
  required String displayName,
  String? existingNote,
}) async {
  String selectedAction = 'revoke_rejected';
  bool notifyUser = true;
  final reasonCtrl = TextEditingController(text: existingNote ?? '');
  String? errorText;
  bool submitting = false;

  final updated = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (dialogCtx, setDialogState) => AlertDialog(
        title: Text('Compliance / Revoke — $displayName'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DropdownButtonFormField<String>(
                initialValue: selectedAction,
                decoration: const InputDecoration(
                  labelText: 'Action',
                  border: OutlineInputBorder(),
                ),
                items: const [
                  DropdownMenuItem(
                    value: 'revoke_rejected',
                    child: Text('Revoke Verification -> Rejected (Needs Fix)'),
                  ),
                  DropdownMenuItem(
                    value: 'revoke_pending',
                    child: Text('Revert Verification -> Pending Review'),
                  ),
                  DropdownMenuItem(
                    value: 'note',
                    child: Text('Log Compliance / Complaint Note Only'),
                  ),
                ],
                onChanged: submitting
                    ? null
                    : (val) {
                        if (val != null) {
                          setDialogState(() => selectedAction = val);
                        }
                      },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: reasonCtrl,
                maxLines: 3,
                enabled: !submitting,
                decoration: InputDecoration(
                  labelText: selectedAction == 'note'
                      ? 'Compliance / Complaint Note'
                      : 'Reason & Required Fix (shown to user)',
                  hintText: 'e.g. Blurry selfie or expired license, please re-upload.',
                  errorText: errorText,
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
              CheckboxListTile(
                value: notifyUser,
                enabled: !submitting,
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  'Send in-app notification to user',
                  style: TextStyle(fontSize: 13),
                ),
                onChanged: (v) =>
                    setDialogState(() => notifyUser = v ?? true),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: submitting ? null : () => Navigator.of(dialogCtx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: selectedAction == 'note'
                  ? Colors.amber.shade800
                  : Colors.red.shade700,
            ),
            onPressed: submitting
                ? null
                : () async {
                    final reason = reasonCtrl.text.trim();
                    if (reason.isEmpty) {
                      setDialogState(() {
                        errorText = 'Please enter a reason or note.';
                      });
                      return;
                    }
                    setDialogState(() {
                      submitting = true;
                      errorText = null;
                    });
                    try {
                      await FirebaseFunctions.instance
                          .httpsCallable(
                            'hubFlagOrRevokeVerification',
                            options: HttpsCallableOptions(
                              timeout: const Duration(seconds: 15),
                            ),
                          )
                          .call<Map<String, dynamic>>({
                        'targetCollection': targetCollection,
                        'targetUid': targetUid,
                        'action': selectedAction,
                        'reason': reason,
                        'note': reason,
                        'notifyUser': notifyUser,
                      });
                      if (dialogCtx.mounted) {
                        Navigator.of(dialogCtx).pop(true);
                      }
                    } catch (e) {
                      if (dialogCtx.mounted) {
                        setDialogState(() {
                          submitting = false;
                          errorText = 'Action failed: $e';
                        });
                      }
                    }
                  },
            child: Text(submitting ? 'Submitting...' : 'Confirm'),
          ),
        ],
      ),
    ),
  );

  reasonCtrl.dispose();
  if (updated == true && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Verification / compliance update recorded.'),
        backgroundColor: Colors.green,
      ),
    );
  }
  return updated == true;
}

/// Renders staged `pendingProfileUpdates` (old -> proposed diff) with Hub
/// Approve / Reject controls calling `hubReviewProfileUpdate`.
class PendingProfileUpdatesCard extends StatefulWidget {
  final String targetCollection;
  final String targetUid;
  final Map<String, dynamic> liveData;

  const PendingProfileUpdatesCard({
    super.key,
    required this.targetCollection,
    required this.targetUid,
    required this.liveData,
  });

  @override
  State<PendingProfileUpdatesCard> createState() =>
      _PendingProfileUpdatesCardState();
}

class _PendingProfileUpdatesCardState extends State<PendingProfileUpdatesCard> {
  bool _busy = false;

  Future<void> _review(bool approved) async {
    String reason = '';
    if (!approved) {
      final ctrl = TextEditingController();
      final res = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Reject Profile Changes'),
          content: TextField(
            controller: ctrl,
            maxLines: 2,
            decoration: const InputDecoration(
              labelText: 'Reason for rejecting edit',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('Reject Edit'),
            ),
          ],
        ),
      );
      ctrl.dispose();
      if (res == null) return;
      reason = res;
    }

    setState(() => _busy = true);
    try {
      await FirebaseFunctions.instance
          .httpsCallable(
            'hubReviewProfileUpdate',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
          )
          .call<Map<String, dynamic>>({
        'targetCollection': widget.targetCollection,
        'targetUid': widget.targetUid,
        'approved': approved,
        if (reason.isNotEmpty) 'rejectionReason': reason,
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(approved
              ? 'Staged profile edits approved and published!'
              : 'Staged profile edits rejected; live profile unchanged.'),
          backgroundColor: approved ? Colors.green.shade700 : Colors.orange.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Review failed: $e'),
          backgroundColor: Colors.red.shade700,
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _prettyFieldLabel(String key) {
    switch (key) {
      case 'driversLicenseNumber':
      case 'licenseNo':
        return "Driver's License No";
      case 'vehicleType':
      case 'initialVehicleType':
        return 'Registered Vehicle Type';
      case 'fullName':
        return 'Full Name';
      case 'dateOfBirth':
        return 'Date of Birth';
      case 'homeAddress':
      case 'residentialAddress':
        return 'Residential Address';
      case 'phoneNumber':
        return 'Primary Phone';
      case 'secondaryPhoneNumber':
        return 'Secondary Phone';
      case 'orgName':
        return 'Organisation / Company';
      case 'firstName':
        return 'First Name';
      case 'middleName':
        return 'Middle Name';
      case 'lastName':
        return 'Last Name';
      case 'nationalIdentificationNumber':
        return 'NIN';
      default:
        return key;
    }
  }

  @override
  Widget build(BuildContext context) {
    final raw = widget.liveData['pendingProfileChanges'] ??
        widget.liveData['pendingProfileUpdates'];
    if (raw is! Map || raw.isEmpty) return const SizedBox.shrink();
    final pending = Map<String, dynamic>.from(raw);

    return Card(
      color: Colors.blue.shade50,
      margin: const EdgeInsets.only(bottom: 16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.blue.shade300),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.edit_note_rounded, color: Colors.blue.shade900),
                const SizedBox(width: 8),
                Text(
                  'Pending Profile Edit Review',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: Colors.blue.shade900,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ...pending.entries.map((e) {
              final oldVal = (widget.liveData[e.key] ?? '—').toString();
              final newVal = (e.value ?? '—').toString();
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  '${_prettyFieldLabel(e.key)}: "$oldVal" → "$newVal"',
                  style: const TextStyle(fontSize: 12),
                ),
              );
            }),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _busy ? null : () => _review(false),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.red.shade700,
                    ),
                    child: const Text('Reject / Request Correction'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: _busy ? null : () => _review(true),
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.green.shade700,
                    ),
                    child: Text(_busy ? 'Working...' : 'Approve & Lock Field'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Renders staged `pendingDocumentRenewals` on a driver document with Hub
/// Approve / Reject actions calling `hubReviewDocumentRenewal`.
class PendingDocumentRenewalsCard extends StatefulWidget {
  final String driverId;
  final Map<String, dynamic> driverData;

  const PendingDocumentRenewalsCard({
    super.key,
    required this.driverId,
    required this.driverData,
  });

  @override
  State<PendingDocumentRenewalsCard> createState() =>
      _PendingDocumentRenewalsCardState();
}

class _PendingDocumentRenewalsCardState
    extends State<PendingDocumentRenewalsCard> {
  String? _busyKey;

  Future<void> _review(String renewalKey, bool approved) async {
    String reason = '';
    if (!approved) {
      final ctrl = TextEditingController();
      final res = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Reject Document Renewal'),
          content: TextField(
            controller: ctrl,
            maxLines: 2,
            decoration: const InputDecoration(
              labelText: 'Rejection reason',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
              onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
              child: const Text('Reject'),
            ),
          ],
        ),
      );
      ctrl.dispose();
      if (res == null) return;
      reason = res;
    }

    setState(() => _busyKey = renewalKey);
    try {
      await FirebaseFunctions.instance
          .httpsCallable(
            'hubReviewDocumentRenewal',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
          )
          .call<Map<String, dynamic>>({
        'driverId': widget.driverId,
        'renewalKey': renewalKey,
        'approved': approved,
        if (reason.isNotEmpty) 'rejectionReason': reason,
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(approved
              ? 'Document renewal verified and approved!'
              : 'Document renewal rejected; driver notified.'),
          backgroundColor: approved ? Colors.green.shade700 : Colors.orange.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Renewal review failed: $e'),
          backgroundColor: Colors.red.shade700,
        ),
      );
    } finally {
      if (mounted) setState(() => _busyKey = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final raw = widget.driverData['pendingDocumentRenewals'];
    if (raw is! Map || raw.isEmpty) return const SizedBox.shrink();
    final renewals = Map<String, dynamic>.from(raw);

    return Card(
      color: Colors.teal.shade50,
      margin: const EdgeInsets.only(bottom: 16),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: Colors.teal.shade300),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.fact_check_outlined, color: Colors.teal.shade900),
                const SizedBox(width: 8),
                Text(
                  'Pending Document Renewals',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: Colors.teal.shade900,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ...renewals.entries.map((entry) {
              final key = entry.key;
              final item = entry.value is Map
                  ? Map<String, dynamic>.from(entry.value as Map)
                  : const <String, dynamic>{};
              final label = (item['slotLabel'] ?? item['docKey'] ?? key).toString();
              final exp = (item['proposedExpiresAt'] ?? '').toString();
              final isBusy = _busyKey == key;
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '$label • Proposed Expiry: ${exp.length >= 10 ? exp.substring(0, 10) : exp}',
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: isBusy ? null : () => _review(key, false),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.red.shade700,
                            ),
                            child: const Text('Reject'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton(
                            onPressed: isBusy ? null : () => _review(key, true),
                            style: FilledButton.styleFrom(
                              backgroundColor: Colors.green.shade700,
                            ),
                            child: Text(isBusy ? 'Saving...' : 'Verify ✓'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            }),
          ],
        ),
      ),
    );
  }
}
