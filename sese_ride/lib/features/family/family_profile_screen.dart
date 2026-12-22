import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:sese_core/sese_core.dart';
import '../sos/emergency_safety_contacts_screen.dart';
import '../sos/live_sos_tracking_screen.dart';
import 'emergency_contact_sheet.dart';

/// Two-way Family Profile screen for Parents/Guardians and Children/Minors.
///
/// Mirrors `FamilyProfileView.swift` in `seseRide` 1-to-1 with real-time
/// `family_links` Firestore listeners.
class FamilyProfileScreen extends StatefulWidget {
  final AppUser user;

  const FamilyProfileScreen({super.key, required this.user});

  @override
  State<FamilyProfileScreen> createState() => _FamilyProfileScreenState();
}

class _FamilyProfileScreenState extends State<FamilyProfileScreen> {
  final _service = FamilyProfileService();
  late String _phoneNormalized;
  bool _isMinorAccount = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _phoneNormalized =
        AgeVerificationRules.normalizePhone(widget.user.phoneNumber);
    _syncAndLoadUserAge();
  }

  Future<void> _syncAndLoadUserAge() async {
    await _service.syncUserPhoneAndClaimLinks(
      uid: widget.user.uid,
      fullName: widget.user.fullName,
      rawPhone: widget.user.phoneNumber,
    );
    try {
      final snap = await FirebaseFirestore.instance
          .collection('users')
          .doc(widget.user.uid)
          .get();
      final data = snap.data();
      if (data == null || !mounted) return;
      final kyc = data['kycData'] is Map
          ? Map<String, dynamic>.from(data['kycData'] as Map)
          : const <String, dynamic>{};
      final dob = AgeVerificationRules.parseDob(
        data['dateOfBirth'] ?? kyc['dateOfBirth'],
      );
      final rawPhone = (data['phoneNormalized'] ??
              data['phoneNumber'] ??
              widget.user.phoneNumber)
          .toString();
      final norm = AgeVerificationRules.normalizePhone(rawPhone);
      setState(() {
        if (norm.isNotEmpty) _phoneNormalized = norm;
        if (data['isMinor'] == true) {
          _isMinorAccount = true;
        } else if (dob != null) {
          _isMinorAccount = AgeVerificationRules.isMinor(dob);
        }
      });
    } catch (_) {}
  }

  void _snack(String msg, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: isError ? Colors.red : Colors.green,
      ),
    );
  }

  Future<void> _shareInviteLink(String targetName) async {
    final text =
        'Hi ${targetName.isNotEmpty ? targetName : 'there'}, I added you to my SeSe Ride Family Profile! '
        'Download SeSe Ride and sign up with your phone number so we can confirm our family link: https://seseride.com';
    await SharePlus.instance.share(ShareParams(text: text));
  }

  Future<void> _openAddParentSheet() async {
    final contact = await showMinorEmergencyContactSheet(
      context,
      userPhoneNormalized: _phoneNormalized,
      submitButtonLabel: 'Save & Send Family Request',
    );
    if (contact == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final link = await _service.createChildEmergencyLink(
        childUid: widget.user.uid,
        childName: widget.user.fullName,
        childPhone: widget.user.phoneNumber,
        contact: contact,
      );
      if (link.status == FamilyLink.statusPendingParentApproval) {
        _snack('Request sent to ${link.parentName} for confirmation.');
      } else {
        _snack(
          '${contact.fullName} saved! When they register on SeSe Ride, your link will appear automatically.',
        );
      }
    } catch (e) {
      _snack(e.toString().replaceFirst('Invalid argument(s): ', ''),
          isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openAddChildSheet() async {
    final result = await showModalBottomSheet<FamilyLink>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AddChildFamilySheet(
        service: _service,
        user: widget.user,
        phoneNormalized: _phoneNormalized,
      ),
    );

    if (result == null || !mounted) return;
    if (result.status == FamilyLink.statusPendingChildApproval) {
      _snack(
        'Request sent to ${result.childName}! Waiting for their confirmation.',
      );
    } else {
      // Child not registered yet — offer invite share dialog
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Invite Sent'),
          content: Text(
            '${result.childName} does not have a SeSe Ride account yet. '
            'Share the invite link so when they sign up with ${result.childPhoneNormalized}, your link request appears automatically.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Done'),
            ),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
              ),
              onPressed: () {
                Navigator.pop(ctx);
                _shareInviteLink(result.childName);
              },
              icon: const Icon(Icons.share_outlined, size: 18),
              label: const Text('Share SeSe Ride Invite Link'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _openSetOrResetPinDialog(FamilyLink link) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _GuardianPinSetupDialog(
        service: _service,
        link: link,
      ),
    );
    if (saved == true && mounted) {
      _snack(
        link.guardianPinSet
            ? '4-digit Guardian PIN updated and link locked.'
            : '4-digit Guardian Lock enabled.',
      );
    }
  }

  Future<void> _openChildPinUnlockDialog(
    FamilyLink link,
    int linkedParentCount,
  ) async {
    final isChildRemovingOnlyGuardian = _isMinorAccount &&
        link.isChildSide(widget.user.uid, _phoneNormalized) &&
        link.isLinked &&
        linkedParentCount <= 1;

    final actionTaken = await showDialog<String>(
      context: context,
      builder: (_) => _GuardianPinVerifyDialog(
        service: _service,
        link: link,
      ),
    );
    if (actionTaken == null || !mounted) return;
    if (actionTaken == 'remove') {
      _snack('Family link unlocked and removed.');
      if (isChildRemovingOnlyGuardian && mounted) {
        _openAddParentSheet();
      }
    } else if (actionTaken == 'unlock') {
      _snack('Guardian Lock unlocked.');
    }
  }

  Future<void> _parentToggleLock(FamilyLink link) async {
    final nextAction = link.isLockedByGuardian ? 'unlock' : 'lock';
    try {
      await _service.parentOverrideGuardianLink(
        linkId: link.id,
        action: nextAction,
      );
      _snack(
        nextAction == 'unlock'
            ? 'Guardian Lock turned off by Parent Override.'
            : 'Guardian Lock re-enabled.',
      );
    } on FirebaseFunctionsException catch (e) {
      _snack(e.message ?? 'Could not update Guardian Lock.', isError: true);
    } catch (e) {
      _snack('Could not update Guardian Lock: $e', isError: true);
    }
  }

  Future<void> _confirmUnlink(FamilyLink link, int linkedParentCount) async {
    final asParent = link.isParentSide(widget.user.uid, _phoneNormalized);

    // Locked links on the child side ALWAYS require 4-digit Guardian PIN verification
    if (!asParent && link.isLockedByGuardian) {
      await _openChildPinUnlockDialog(link, linkedParentCount);
      return;
    }

    final isChildRemovingOnlyGuardian = _isMinorAccount &&
        link.isChildSide(widget.user.uid, _phoneNormalized) &&
        link.isLinked &&
        linkedParentCount <= 1;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove / Unlink Family Member?'),
        content: Text(
          asParent && link.isLockedByGuardian
              ? 'Parent Account Override: You are authenticated as the Guardian, so you can remove this locked link directly without entering the 4-digit PIN.'
              : isChildRemovingOnlyGuardian
                  ? 'This is your only confirmed Parent/Guardian emergency contact. '
                      'After removing, please add a replacement emergency contact right away.'
                  : 'Are you sure you want to remove this family link?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove / Unlink'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      if (asParent && link.isLockedByGuardian) {
        await _service.parentOverrideGuardianLink(
          linkId: link.id,
          action: 'remove',
        );
      } else {
        await _service.unlinkFamilyMember(link.id);
      }
      _snack('Family link removed.');
      if (isChildRemovingOnlyGuardian && mounted) {
        _openAddParentSheet();
      }
    } on FirebaseFunctionsException catch (e) {
      _snack(e.message ?? 'Could not remove link.', isError: true);
    } catch (e) {
      _snack('Could not remove link: $e', isError: true);
    }
  }

  Future<void> _showChildActiveTripSummary(
      String childName, String tripId) async {
    try {
      final snap = await FirebaseFirestore.instance
          .collection('trips')
          .doc(tripId)
          .get();
      final d = snap.data();
      if (!mounted || d == null) return;
      final status = (d['status'] ?? 'ACTIVE').toString();
      final pickup = (d['pickupAddress'] ?? 'Pickup').toString();
      final dropoff = (d['dropoffAddress'] ?? 'Destination').toString();
      final driverName = (d['driverName'] ?? 'Assigned Driver').toString();

      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.directions_car, color: AppColors.seseGold),
              const SizedBox(width: 8),
              Expanded(child: Text("$childName's Active Trip")),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Status: $status',
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              Text('Driver: $driverName'),
              const SizedBox(height: 6),
              Text('From: $pickup'),
              const SizedBox(height: 4),
              Text('To: $dropoff'),
            ],
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Family Profile'),
      ),
      body: StreamBuilder<List<FamilyLink>>(
        stream: _service.streamFamilyLinks(
          uid: widget.user.uid,
          phoneNormalized: _phoneNormalized,
        ),
        builder: (context, snap) {
          final links = snap.data ?? const <FamilyLink>[];
          final actionRequired = links
              .where(
                  (l) => l.needsActionFrom(widget.user.uid, _phoneNormalized))
              .toList();
          final linkedMembers = links.where((l) => l.isLinked).toList();
          final outboundPending = links
              .where((l) =>
                  !l.isLinked &&
                  !l.needsActionFrom(widget.user.uid, _phoneNormalized))
              .toList();

          final linkedParentCount = linkedMembers
              .where((l) => l.isChildSide(widget.user.uid, _phoneNormalized))
              .length;

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // ── Header Summary Card ─────────────────────────────────────
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.seseGold.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: AppColors.seseGold.withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: AppColors.seseGold.withValues(alpha: 0.2),
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(Icons.shield_outlined,
                          color: AppColors.seseGold, size: 26),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'SeSe Family Safety Link',
                            style: theme.textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.bold),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _isMinorAccount
                                ? 'Keep a verified Parent or Guardian linked to your account for trip safety.'
                                : 'Link with your children or guardians for emergency contact & active trip visibility.',
                            style: theme.textTheme.bodySmall
                                ?.copyWith(color: cs.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // ── Live Incoming SOS Alerts from Family / Contacts ─────────
              StreamBuilder<List<SosAlert>>(
                stream: SosService.instance.streamIncomingActiveSos(
                  uid: widget.user.uid,
                  phoneNormalized: _phoneNormalized,
                ),
                builder: (ctx, sosSnap) {
                  final activeSos = sosSnap.data ?? const <SosAlert>[];
                  if (activeSos.isEmpty) return const SizedBox.shrink();
                  return Column(
                    children: [
                      ...activeSos.map(
                        (alert) => Card(
                          color: Colors.red.shade800,
                          margin: const EdgeInsets.only(bottom: 12),
                          child: ListTile(
                            leading: const Icon(Icons.warning_amber_rounded,
                                color: Colors.amber, size: 28),
                            title: Text(
                              'EMERGENCY SOS: ${alert.triggeredByName}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            subtitle: const Text(
                              'Tap to view live GPS location & trail.',
                              style: TextStyle(color: Colors.white70),
                            ),
                            trailing: const Icon(Icons.chevron_right,
                                color: Colors.white),
                            onTap: () => Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => LiveSosTrackingScreen(
                                  alertId: alert.alertId,
                                  viewerUid: widget.user.uid,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),

              // ── Direct Link to Emergency & Safety Contacts ──────────────
              Card(
                margin: const EdgeInsets.only(bottom: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                child: ListTile(
                  leading: Icon(Icons.shield_outlined, color: Colors.red.shade700),
                  title: const Text(
                    'Emergency & Safety Contacts (SOS)',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: const Text(
                    'Add up to 5 SOS contacts & manage quick SOS display.',
                    style: TextStyle(fontSize: 12),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) =>
                          EmergencySafetyContactsScreen(user: widget.user),
                    ),
                  ),
                ),
              ),

              // ── Action Buttons (+ Add a Child / + Add Parent) ───────────
              Row(
                children: [
                  if (!_isMinorAccount)
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _busy ? null : _openAddChildSheet,
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.seseGold,
                          foregroundColor: Colors.black,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        icon: const Icon(Icons.person_add_alt_1),
                        label: const Text('+ Add a Child',
                            style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ),
                  if (!_isMinorAccount) const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _busy ? null : _openAddParentSheet,
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.family_restroom),
                      label: Text(
                        _isMinorAccount
                            ? '+ Add Parent / Guardian'
                            : '+ Add Guardian',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),

              // ── 1. Action Required / Pending Requests ───────────────────
              if (actionRequired.isNotEmpty) ...[
                _sectionTitle(
                  'Action Required / Pending Requests (${actionRequired.length})',
                  Icons.notifications_active_outlined,
                  Colors.orange.shade800,
                ),
                const SizedBox(height: 8),
                ...actionRequired.map((link) => _pendingRequestCard(link)),
                const SizedBox(height: 18),
              ],

              // ── 2. My Linked Family / Children ──────────────────────────
              _sectionTitle(
                'My Linked Family (${linkedMembers.length})',
                Icons.verified_user_outlined,
                Colors.green.shade700,
              ),
              const SizedBox(height: 8),
              if (linkedMembers.isEmpty)
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    'No confirmed family members yet.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                )
              else
                ...linkedMembers.map(
                  (link) => _linkedMemberCard(link, linkedParentCount),
                ),

              // ── 3. Outbound Waiting / Invited ───────────────────────────
              if (outboundPending.isNotEmpty) ...[
                const SizedBox(height: 18),
                _sectionTitle(
                  'Waiting for Confirmation (${outboundPending.length})',
                  Icons.hourglass_top_outlined,
                  cs.primary,
                ),
                const SizedBox(height: 8),
                ...outboundPending
                    .map((link) => _outboundCard(link, linkedParentCount)),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _sectionTitle(String title, IconData icon, Color color) {
    return Row(
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: 6),
        Text(
          title,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 14.5,
            color: color,
          ),
        ),
      ],
    );
  }

  Widget _pendingRequestCard(FamilyLink link) {
    final asParent = link.isParentSide(widget.user.uid, _phoneNormalized);
    final otherName = asParent ? link.childName : link.parentName;
    final otherPhone =
        asParent ? link.childPhoneNormalized : link.parentPhoneNormalized;

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: Colors.orange.withValues(alpha: 0.45)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              asParent ? 'Pending Child Link Request' : 'Pending Parent Request',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 12.5,
                color: Colors.orange.shade800,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              otherName.isEmpty ? otherPhone : otherName,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            Text(
              '${link.relationship} • $otherPhone',
              style: TextStyle(
                fontSize: 13,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              asParent
                  ? '$otherName listed you as their ${link.relationship} / Emergency Contact on SeSe Ride.'
                  : '$otherName wants to link with you in Family Profile.',
              style: const TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.green,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: () async {
                      try {
                        await _service.confirmLink(
                          linkId: link.id,
                          currentUid: widget.user.uid,
                          currentName: widget.user.fullName,
                          asParent: asParent,
                        );
                        _snack('Family link confirmed!');
                      } catch (e) {
                        _snack('Failed to confirm: $e', isError: true);
                      }
                    },
                    child: Text(
                      asParent ? 'Confirm Parent Link' : 'Accept & Confirm',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(foregroundColor: Colors.red),
                  onPressed: () async {
                    try {
                      await _service.declineLink(link.id);
                      _snack('Request declined.');
                    } catch (e) {
                      _snack('Failed to decline: $e', isError: true);
                    }
                  },
                  child: Text(asParent ? 'Not My Child' : 'Decline'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _linkedMemberCard(FamilyLink link, int linkedParentCount) {
    final asParent = link.isParentSide(widget.user.uid, _phoneNormalized);
    final otherName = asParent ? link.childName : link.parentName;
    final otherPhone =
        asParent ? link.childPhoneNormalized : link.parentPhoneNormalized;

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: Colors.green.withValues(alpha: 0.14),
                  child: Icon(
                    asParent ? Icons.child_care : Icons.shield,
                    color: Colors.green.shade700,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        otherName.isEmpty ? otherPhone : otherName,
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 15),
                      ),
                      Text(
                        '${asParent ? 'Child' : link.relationship} • $otherPhone',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Chip(
                  label: const Text('Linked',
                      style: TextStyle(fontSize: 11, color: Colors.green)),
                  backgroundColor: Colors.green.withValues(alpha: 0.12),
                  side: BorderSide.none,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            if (asParent && (link.childUid ?? '').isNotEmpty)
              StreamBuilder<String?>(
                stream: _service.streamChildActiveTripId(link.childUid!),
                builder: (ctx, tripSnap) {
                  final activeTripId = tripSnap.data;
                  if (activeTripId == null || activeTripId.isEmpty) {
                    return const SizedBox.shrink();
                  }
                  return Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: FilledButton.tonalIcon(
                      onPressed: () =>
                          _showChildActiveTripSummary(otherName, activeTripId),
                      icon: const Icon(Icons.location_on_outlined, size: 18),
                      label: const Text('View Active Trip'),
                    ),
                  );
                },
              ),
            const SizedBox(height: 8),
            if (link.isLockedByGuardian)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: AppColors.seseGold.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: AppColors.seseGold.withValues(alpha: 0.45),
                        ),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.lock, size: 13, color: AppColors.seseGold),
                          SizedBox(width: 5),
                          Text(
                            'Guardian Locked (4-Digit PIN)',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.seseGold,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: [
                if (asParent) ...[
                  if (!link.guardianPinSet)
                    OutlinedButton.icon(
                      onPressed: () => _openSetOrResetPinDialog(link),
                      icon: const Icon(Icons.lock_outline, size: 16),
                      label: const Text('Set Guardian PIN'),
                    )
                  else ...[
                    OutlinedButton.icon(
                      onPressed: () => _openSetOrResetPinDialog(link),
                      icon: const Icon(Icons.pin_outlined, size: 16),
                      label: const Text('Reset PIN'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _parentToggleLock(link),
                      icon: Icon(
                        link.isLockedByGuardian
                            ? Icons.lock_open_outlined
                            : Icons.lock_outline,
                        size: 16,
                      ),
                      label: Text(
                        link.isLockedByGuardian ? 'Unlock' : 'Lock',
                      ),
                    ),
                  ],
                  TextButton.icon(
                    style: TextButton.styleFrom(foregroundColor: Colors.red),
                    onPressed: () => _confirmUnlink(link, linkedParentCount),
                    icon: const Icon(Icons.link_off, size: 16),
                    label: const Text('Remove / Unlink'),
                  ),
                ] else if (link.isLockedByGuardian) ...[
                  FilledButton.tonalIcon(
                    onPressed: () =>
                        _openChildPinUnlockDialog(link, linkedParentCount),
                    icon: const Icon(Icons.lock_outline, size: 16),
                    label: const Text('Unlock / Remove'),
                  ),
                ] else ...[
                  TextButton.icon(
                    style: TextButton.styleFrom(foregroundColor: Colors.red),
                    onPressed: () => _confirmUnlink(link, linkedParentCount),
                    icon: const Icon(Icons.link_off, size: 16),
                    label: const Text('Remove / Unlink'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _outboundCard(FamilyLink link, int linkedParentCount) {
    final asParent = link.isParentSide(widget.user.uid, _phoneNormalized);
    final otherName = asParent ? link.childName : link.parentName;
    final otherPhone =
        asParent ? link.childPhoneNormalized : link.parentPhoneNormalized;
    final isNotRegistered = link.status == FamilyLink.statusInvited ||
        link.status == FamilyLink.statusUnregistered;

    final statusLabel = switch (link.status) {
      FamilyLink.statusPendingChildApproval => "Waiting for child's confirmation",
      FamilyLink.statusPendingParentApproval => "Waiting for parent's confirmation",
      FamilyLink.statusInvited => 'Not on SeSe Ride yet — Invite pending',
      FamilyLink.statusUnregistered => 'Parent not registered yet — Saved',
      _ => link.status,
    };

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              otherName.isEmpty ? otherPhone : otherName,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
            ),
            Text(
              '${link.relationship} • $otherPhone',
              style: TextStyle(
                fontSize: 12.5,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              statusLabel,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: Colors.orange.shade800,
              ),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (isNotRegistered)
                  OutlinedButton.icon(
                    onPressed: () => _shareInviteLink(otherName),
                    icon: const Icon(Icons.share_outlined, size: 16),
                    label: const Text('Share Invite Link'),
                  ),
                const SizedBox(width: 8),
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: Colors.red),
                  onPressed: () => _confirmUnlink(link, linkedParentCount),
                  child: const Text('Cancel'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AddChildFamilySheet extends StatefulWidget {
  final FamilyProfileService service;
  final AppUser user;
  final String phoneNormalized;

  const _AddChildFamilySheet({
    required this.service,
    required this.user,
    required this.phoneNormalized,
  });

  @override
  State<_AddChildFamilySheet> createState() => _AddChildFamilySheetState();
}

class _AddChildFamilySheetState extends State<_AddChildFamilySheet> {
  final _nameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  String _relationship = 'Parent';
  String? _err;
  bool _sending = false;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Container(
      decoration: BoxDecoration(
        color: theme.scaffoldBackgroundColor,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      padding: EdgeInsets.fromLTRB(20, 14, 20, bottomInset + 20),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 14),
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Text(
              'Add a Child to Family Profile',
              style: theme.textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              'Send a link request to your child\'s SeSe Ride account or invite them to join.',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            if (_err != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.red.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(_err!,
                    style: const TextStyle(color: Colors.red, fontSize: 12.5)),
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              controller: _nameCtrl,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                labelText: "Child's Full Name",
                prefixIcon: const Icon(Icons.person_outline),
                filled: true,
                fillColor: cs.surfaceContainerHighest,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _phoneCtrl,
              keyboardType: TextInputType.phone,
              decoration: InputDecoration(
                labelText: "Child's Phone Number",
                hintText: 'e.g. +234 801 234 5678',
                prefixIcon: const Icon(Icons.phone_outlined),
                filled: true,
                fillColor: cs.surfaceContainerHighest,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _relationship,
              decoration: InputDecoration(
                labelText: 'Relationship',
                prefixIcon: const Icon(Icons.supervisor_account_outlined),
                filled: true,
                fillColor: cs.surfaceContainerHighest,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none,
                ),
              ),
              items: AgeVerificationRules.parentRelationships
                  .map((r) => DropdownMenuItem(value: r, child: Text(r)))
                  .toList(),
              onChanged: (v) {
                if (v != null) setState(() => _relationship = v);
              },
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: _sending
                  ? null
                  : () async {
                      final cName = _nameCtrl.text.trim();
                      final cPhone = _phoneCtrl.text.trim();
                      if (cName.length < 2) {
                        setState(() =>
                            _err = "Enter child's full name (min 2 chars).");
                        return;
                      }
                      final norm = AgeVerificationRules.normalizePhone(cPhone);
                      if (norm.isEmpty) {
                        setState(() => _err = 'Enter a valid phone number.');
                        return;
                      }
                      if (widget.phoneNormalized.isNotEmpty &&
                          norm == widget.phoneNormalized) {
                        setState(() => _err =
                            'Child phone number cannot match your own phone number.');
                        return;
                      }
                      setState(() {
                        _sending = true;
                        _err = null;
                      });
                      try {
                        final created =
                            await widget.service.sendParentInviteToChild(
                          parentUid: widget.user.uid,
                          parentName: widget.user.fullName,
                          parentPhone: widget.user.phoneNumber,
                          childName: cName,
                          childPhone: cPhone,
                          relationship: _relationship,
                        );
                        if (context.mounted) Navigator.of(context).pop(created);
                      } catch (e) {
                        if (!mounted) return;
                        setState(() {
                          _sending = false;
                          _err = e
                              .toString()
                              .replaceFirst('Invalid argument(s): ', '');
                        });
                      }
                    },
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              icon: const Icon(Icons.send_outlined),
              label: const Text('Send Request',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
  }
}

/// Parent-only modal to set or reset the 4-digit Guardian PIN (server-hashed
/// via `setOrResetGuardianPin`, never stored in plaintext on the client).
class _GuardianPinSetupDialog extends StatefulWidget {
  final FamilyProfileService service;
  final FamilyLink link;

  const _GuardianPinSetupDialog({
    required this.service,
    required this.link,
  });

  @override
  State<_GuardianPinSetupDialog> createState() =>
      _GuardianPinSetupDialogState();
}

class _GuardianPinSetupDialogState extends State<_GuardianPinSetupDialog> {
  final _pinCtrl = TextEditingController();
  final _confirmCtrl = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _pinCtrl.dispose();
    _confirmCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final pin = _pinCtrl.text.trim();
    final confirm = _confirmCtrl.text.trim();
    if (!RegExp(r'^\d{4}$').hasMatch(pin)) {
      setState(() => _error = 'Enter a 4-digit numeric PIN.');
      return;
    }
    if (pin != confirm) {
      setState(() => _error = 'PINs do not match.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.service.setOrResetGuardianPin(
        linkId: widget.link.id,
        newPin: pin,
      );
      if (mounted) Navigator.of(context).pop(true);
    } on FirebaseFunctionsException catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = e.message ?? 'Could not save Guardian PIN.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not save Guardian PIN: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isReset = widget.link.guardianPinSet;
    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.lock_outline, color: AppColors.seseGold),
          const SizedBox(width: 8),
          Expanded(
            child: Text(isReset ? 'Reset Guardian PIN' : 'Set 4-Digit Guardian Lock'),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isReset
                ? 'Choose a new 4-digit PIN. Because you are signed in as the Guardian, no previous PIN is required.'
                : 'Lock this Family Link with a 4-digit PIN so the linked child cannot remove or modify it without your PIN.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _pinCtrl,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: 4,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(
              labelText: '4-Digit Guardian PIN',
              border: OutlineInputBorder(),
              counterText: '',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _confirmCtrl,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: 4,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(
              labelText: 'Confirm 4-Digit PIN',
              border: OutlineInputBorder(),
              counterText: '',
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              style: const TextStyle(
                color: Colors.red,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.seseGold,
            foregroundColor: Colors.black,
          ),
          onPressed: _saving ? null : _submit,
          child: _saving
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.black,
                  ),
                )
              : Text(isReset ? 'Reset PIN' : 'Enable Lock'),
        ),
      ],
    );
  }
}

/// Child-side 4-digit obscured PIN verification modal for Guardian-locked links.
/// Enforces server-side verification, attempt limits, and 15-minute cooldowns.
class _GuardianPinVerifyDialog extends StatefulWidget {
  final FamilyProfileService service;
  final FamilyLink link;

  const _GuardianPinVerifyDialog({
    required this.service,
    required this.link,
  });

  @override
  State<_GuardianPinVerifyDialog> createState() =>
      _GuardianPinVerifyDialogState();
}

class _GuardianPinVerifyDialogState extends State<_GuardianPinVerifyDialog> {
  final _pinCtrl = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _verify(String action) async {
    final pin = _pinCtrl.text.trim();
    if (!RegExp(r'^\d{4}$').hasMatch(pin)) {
      setState(() => _error = 'Enter a 4-digit numeric Guardian PIN.');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.service.verifyAndUnlockGuardianLink(
        linkId: widget.link.id,
        pin: pin,
        action: action,
      );
      if (mounted) Navigator.of(context).pop(action);
    } on FirebaseFunctionsException catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = e.message ?? 'Incorrect 4-digit Guardian PIN.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = 'Verification failed: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final inCooldown = widget.link.isPinInCooldown;
    final mins = widget.link.remainingPinCooldownMinutes;

    return AlertDialog(
      title: const Row(
        children: [
          Icon(Icons.lock, color: AppColors.seseGold),
          SizedBox(width: 8),
          Expanded(child: Text('Guardian Lock PIN Required')),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'This Parent / Guardian link is protected. Enter the 4-digit Guardian PIN to unlock or remove it. '
            'Your Parent/Guardian can also unlock or reset the PIN directly from their own account.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 14),
          if (inCooldown)
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                'Too many incorrect PIN attempts. Try again in $mins minute${mins == 1 ? '' : 's'}.',
                style: const TextStyle(
                  color: Colors.red,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            )
          else
            TextField(
              controller: _pinCtrl,
              keyboardType: TextInputType.number,
              obscureText: true,
              maxLength: 4,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                labelText: '4-Digit Guardian PIN',
                border: OutlineInputBorder(),
                counterText: '',
              ),
            ),
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              style: const TextStyle(
                color: Colors.red,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(null),
          child: const Text('Cancel'),
        ),
        if (!inCooldown) ...[
          OutlinedButton(
            onPressed: _submitting ? null : () => _verify('unlock'),
            child: const Text('Unlock Only'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: _submitting ? null : () => _verify('remove'),
            child: _submitting
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text('Unlock & Remove'),
          ),
        ],
      ],
    );
  }
}
