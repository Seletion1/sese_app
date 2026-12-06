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
