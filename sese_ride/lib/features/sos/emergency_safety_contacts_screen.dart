import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';
import '../family/family_profile_screen.dart';
import 'sos_button_layout_controller.dart';
import 'sos_shield_button.dart';

/// Opens a clean modal sheet showing a pending Emergency Contact Request with
/// **Accept** and **Decline** buttons. Used both from FCM push notification
/// taps and from the Notification Inbox.
Future<void> showEmergencyContactRequestModal(
  BuildContext context, {
  required String requestId,
  String? fallbackRequesterFirstName,
  String? fallbackRelationship,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _IncomingEmergencyRequestModal(
      requestId: requestId,
      fallbackRequesterFirstName: fallbackRequesterFirstName,
      fallbackRelationship: fallbackRelationship,
    ),
  );
}

/// Universal Emergency & Safety Contacts screen accessible from Settings and
/// Family Profile for all users (Adults, Minors, and Drivers).
///
/// Mirrors `EmergencySafetyContactsView.swift` in `seseRide`.
class EmergencySafetyContactsScreen extends StatefulWidget {
  final AppUser user;

  const EmergencySafetyContactsScreen({super.key, required this.user});

  @override
  State<EmergencySafetyContactsScreen> createState() =>
      _EmergencySafetyContactsScreenState();
}

class _EmergencySafetyContactsScreenState
    extends State<EmergencySafetyContactsScreen> {
  final _sos = SosService.instance;
  final _family = FamilyProfileService();
  final Set<String> _busyRequestIds = <String>{};

  String get _userPhoneNorm =>
      AgeVerificationRules.normalizePhone(widget.user.phoneNumber);

  void _snack(String msg, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: isError ? Colors.red : Colors.green,
      ),
    );
  }

  Future<void> _openAddOrEditContactSheet(
    List<SosEmergencyContact> currentContacts, {
    SosEmergencyContact? existing,
  }) async {
    if (existing == null &&
        currentContacts.length >= SosService.maxSavedContacts) {
      _snack(
        'You can save up to ${SosService.maxSavedContacts} emergency contacts.',
        isError: true,
      );
      return;
    }

    final saved = await showModalBottomSheet<SosEmergencyContact>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _EmergencyContactEditorSheet(
        existing: existing,
        userPhoneNorm: _userPhoneNorm,
      ),
    );

    if (saved == null) return;
    try {
      final result = await _sos.upsertEmergencyContact(
        id: existing?.id,
        fullName: saved.fullName,
        relationship: saved.relationship,
        phoneNumber: saved.phoneNumber,
        notifyOnSos: saved.notifyOnSos,
      );
      final status = (result['status'] ?? '').toString().toLowerCase();
      if (status == SosEmergencyContact.statusPending) {
        _snack(
          'Request sent to ${saved.fullName}. Waiting for them to accept.',
        );
      } else if (status == SosEmergencyContact.statusConfirmed) {
        _snack('${saved.fullName} is confirmed as your emergency contact.');
      } else {
        _snack(
          '${saved.fullName} saved as an external contact (not on Sese Ride yet).',
        );
      }
    } on FirebaseFunctionsException catch (e) {
      _snack(e.message ?? 'Failed to save emergency contact.', isError: true);
    } catch (e) {
      _snack('Failed to save: $e', isError: true);
    }
  }

  Future<void> _resendContactRequest(SosEmergencyContact target) async {
    try {
      final result = await _sos.upsertEmergencyContact(
        id: target.id,
        fullName: target.fullName,
        relationship: target.relationship,
        phoneNumber: target.phoneNumber,
        notifyOnSos: target.notifyOnSos,
        resend: true,
      );
      final status = (result['status'] ?? '').toString().toLowerCase();
      if (status == SosEmergencyContact.statusPending) {
        _snack('Request resent to ${target.fullName}.');
      } else {
        _snack('${target.fullName} saved (not on Sese Ride yet).');
      }
    } on FirebaseFunctionsException catch (e) {
      _snack(e.message ?? 'Could not resend request.', isError: true);
    } catch (e) {
      _snack('Could not resend: $e', isError: true);
    }
  }

  Future<void> _deleteContact(
    List<SosEmergencyContact> currentContacts,
    SosEmergencyContact target,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove Emergency Contact?'),
        content: Text(
          'Are you sure you want to remove ${target.fullName} from your emergency contacts?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _sos.deleteEmergencyContact(contactId: target.id);
      _snack('Contact removed.');
    } on FirebaseFunctionsException catch (e) {
      _snack(e.message ?? 'Failed to remove contact.', isError: true);
    } catch (e) {
      _snack('Failed to remove: $e', isError: true);
    }
  }

  Future<void> _respondToIncomingRequest(
    EmergencyContactRequest req, {
    required bool accept,
  }) async {
    if (_busyRequestIds.contains(req.id)) return;
    setState(() => _busyRequestIds.add(req.id));
    try {
      await _sos.respondEmergencyContactRequest(
        requestId: req.id,
        accept: accept,
      );
      _snack(
        accept
            ? 'Accepted ${req.requesterFirstName}\'s emergency contact request.'
            : 'Declined ${req.requesterFirstName}\'s request.',
      );
    } on FirebaseFunctionsException catch (e) {
      _snack(e.message ?? 'Could not update request.', isError: true);
    } catch (e) {
      _snack('Could not update request: $e', isError: true);
    } finally {
      if (mounted) setState(() => _busyRequestIds.remove(req.id));
    }
  }

  Widget _buildStatusBadge(SosEmergencyContact contact, ColorScheme cs) {
    late final String label;
    late final Color fg;
    late final Color bg;
    late final IconData icon;

    switch (contact.status) {
      case SosEmergencyContact.statusConfirmed:
        label = 'Confirmed';
        fg = Colors.green.shade700;
        bg = Colors.green.withValues(alpha: 0.14);
        icon = Icons.verified_outlined;
        break;
      case SosEmergencyContact.statusPending:
        label = 'Pending';
        fg = Colors.orange.shade800;
        bg = Colors.orange.withValues(alpha: 0.14);
        icon = Icons.hourglass_top_rounded;
        break;
      case SosEmergencyContact.statusDeclined:
        label = 'Declined';
        fg = Colors.red.shade700;
        bg = Colors.red.withValues(alpha: 0.14);
        icon = Icons.cancel_outlined;
        break;
      default:
        label = 'Not on Sese Ride';
        fg = cs.onSurfaceVariant;
        bg = cs.surfaceContainerHighest;
        icon = Icons.sms_outlined;
        break;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: fg),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Emergency & Safety Contacts'),
      ),
      body: StreamBuilder<UserSafetyProfile>(
        stream: _sos.streamUserSafetyProfile(widget.user.uid),
        builder: (context, snap) {
          final profile = snap.data ?? const UserSafetyProfile();

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // ── Incoming Emergency Contact Requests ─────────────────────
              StreamBuilder<List<EmergencyContactRequest>>(
                stream:
                    _sos.streamIncomingEmergencyContactRequests(widget.user.uid),
                builder: (context, reqSnap) {
                  final incoming = reqSnap.data ?? const [];
                  if (incoming.isEmpty) return const SizedBox.shrink();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Pending Emergency Contact Requests (${incoming.length})',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      ...incoming.map((req) {
                        final isBusy = _busyRequestIds.contains(req.id);
                        return Card(
                          margin: const EdgeInsets.only(bottom: 10),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                            side: BorderSide(
                              color: AppColors.seseGold.withValues(alpha: 0.6),
                            ),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    CircleAvatar(
                                      backgroundColor: AppColors.seseGold
                                          .withValues(alpha: 0.16),
                                      child: const Icon(
                                        Icons.shield_outlined,
                                        color: AppColors.seseGold,
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Text.rich(
                                        TextSpan(
                                          style: theme.textTheme.bodyMedium,
                                          children: [
                                            TextSpan(
                                              text: req.requesterFirstName,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                            const TextSpan(
                                                text: ' added you as their '),
                                            TextSpan(
                                              text: req.relationship,
                                              style: const TextStyle(
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                            const TextSpan(text: '.'),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  'If you accept, you will receive live SOS emergency alerts if they need help.',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                Row(
                                  children: [
                                    Expanded(
                                      child: OutlinedButton(
                                        onPressed: isBusy
                                            ? null
                                            : () => _respondToIncomingRequest(
                                                  req,
                                                  accept: false,
                                                ),
                                        child: const Text('Decline'),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: FilledButton(
                                        style: FilledButton.styleFrom(
                                          backgroundColor: AppColors.seseGold,
                                          foregroundColor: Colors.black,
                                        ),
                                        onPressed: isBusy
                                            ? null
                                            : () => _respondToIncomingRequest(
                                                  req,
                                                  accept: true,
                                                ),
                                        child: isBusy
                                            ? const SizedBox(
                                                width: 16,
                                                height: 16,
                                                child:
                                                    CircularProgressIndicator(
                                                  strokeWidth: 2,
                                                  color: Colors.black,
                                                ),
                                              )
                                            : const Text(
                                                'Accept',
                                                style: TextStyle(
                                                  fontWeight: FontWeight.bold,
                                                ),
                                              ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        );
                      }),
                      const SizedBox(height: 8),
                    ],
                  );
                },
              ),

              // ── SOS Visibility Policy Card ──────────────────────────────
              Card(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.shield, color: Colors.red.shade700),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    'SOS Safety Shield',
                                    style: theme.textTheme.titleMedium
                                        ?.copyWith(fontWeight: FontWeight.bold),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 2),
                                SettingsInfoButton(
                                  tooltipId: 'sos_safety_shield',
                                  title: 'SOS Safety Shield',
                                  userId: widget.user.uid,
                                ),
                              ],
                            ),
                          ),
                          SosShieldButton(
                            user: widget.user,
                            role: widget.user.role == UserRole.driver
                                ? 'driver'
                                : 'customer',
                            isOnActiveTrip: true,
                          ),
                        ],
                      ),
                      if (!profile.isMinor) ...[
                        const Divider(height: 20),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Flexible(
                                child: Text(
                                  'Show Quick SOS Button',
                                  style: TextStyle(
                                      fontWeight: FontWeight.w600, fontSize: 14),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              const SizedBox(width: 2),
                              SettingsInfoButton(
                                tooltipId: 'sos_show_quick_button',
                                title: 'Show Quick SOS Button',
                                userId: widget.user.uid,
                              ),
                            ],
                          ),
                          value: profile.showSosOnIdleHome,
                          activeThumbColor: AppColors.seseGold,
                          onChanged: (v) => _sos.setShowSosOnIdleHome(
                            uid: widget.user.uid,
                            isMinor: profile.isMinor,
                            value: v,
                          ),
                        ),
                      ],
                      const Divider(height: 20),
                      ListenableBuilder(
                        listenable: SosButtonLayoutController.instance,
                        builder: (context, _) {
                          final layout = SosButtonLayoutController.instance;
                          final scaleLabel =
                              '${layout.buttonSize.round()} dp (${layout.scaleFactor.toStringAsFixed(1)}×)';
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'SOS Button Customization',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  const Text(
                                    'Button Size',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 14,
                                    ),
                                  ),
                                  Text(
                                    scaleLabel,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.bold,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                              Slider(
                                value: layout.buttonSize,
                                min: SosButtonLayoutController.minButtonSize,
                                max: SosButtonLayoutController.maxButtonSize,
                                divisions: 18,
                                activeColor: AppColors.seseGold,
                                label: scaleLabel,
                                onChanged: (v) => layout.setButtonSize(v),
                              ),
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Flexible(
                                      child: Text(
                                        'Lock SOS Button Position',
                                        style: TextStyle(
                                          fontWeight: FontWeight.w600,
                                          fontSize: 14,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    const SizedBox(width: 2),
                                    SettingsInfoButton(
                                      tooltipId: 'sos_lock_position',
                                      title: 'Lock SOS Button Position',
                                      userId: widget.user.uid,
                                    ),
                                  ],
                                ),
                                value: layout.isPositionLocked,
                                activeThumbColor: AppColors.seseGold,
                                onChanged: (v) => layout.setPositionLocked(v),
                              ),
                              const SizedBox(height: 4),
                              Align(
                                alignment: Alignment.centerRight,
                                child: OutlinedButton.icon(
                                  onPressed: () async {
                                    await layout.reset();
                                    if (!context.mounted) return;
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          'SOS button position and size reset to default.',
                                        ),
                                        duration: Duration(seconds: 2),
                                      ),
                                    );
                                  },
                                  icon: const Icon(Icons.restart_alt, size: 16),
                                  label: const Text('Reset Position & Size'),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),

              // ── Direct Link to Family Profile ───────────────────────────
              Card(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                child: SettingsTile(
                  leading: const Icon(Icons.family_restroom_outlined,
                      color: AppColors.seseGold),
                  title: 'Manage Family Profile',
                  titleStyle: const TextStyle(fontWeight: FontWeight.bold),
                  tooltipId: 'sos_manage_family_profile',
                  userId: widget.user.uid,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => FamilyProfileScreen(user: widget.user),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 18),

              // ── Locked Primary Guardian (Minors) ────────────────────────
              if (profile.kycGuardianContact != null) ...[
                Text(
                  'Primary Guardian Contact (Auto-Included)',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: Colors.green.shade700,
                  ),
                ),
                const SizedBox(height: 8),
                Card(
                  child: ListTile(
                    leading: const CircleAvatar(
                      backgroundColor: Color(0x224CAF50),
                      child: Icon(Icons.lock_outline, color: Colors.green),
                    ),
                    title: Text(profile.kycGuardianContact!.fullName,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                    subtitle: Text(
                      '${profile.kycGuardianContact!.relationship} • ${profile.kycGuardianContact!.phoneNormalized}',
                    ),
                    trailing: const Chip(
                      label: Text('Primary', style: TextStyle(fontSize: 11)),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],

              // ── Auto-Inherited Linked Family Members ────────────────────
              StreamBuilder<List<FamilyLink>>(
                stream: _family.streamFamilyLinks(
                  uid: widget.user.uid,
                  phoneNormalized: _userPhoneNorm,
                ),
                builder: (ctx, famSnap) {
                  final linked = (famSnap.data ?? const <FamilyLink>[])
                      .where((l) => l.isLinked)
                      .toList();
                  if (linked.isEmpty) return const SizedBox.shrink();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Linked Family Recipients (${linked.length})',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.bold,
                          color: AppColors.seseGold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      ...linked.map((l) {
                        final asParent =
                            l.isParentSide(widget.user.uid, _userPhoneNorm);
                        final name = asParent ? l.childName : l.parentName;
                        final phone = asParent
                            ? l.childPhoneNormalized
                            : l.parentPhoneNormalized;
                        return Card(
                          child: ListTile(
                            leading: const Icon(Icons.verified_user,
                                color: Colors.green),
                            title: Text(name.isEmpty ? phone : name),
                            subtitle: Text('${l.relationship} • $phone'),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (l.isLockedByGuardian) ...[
                                  const Icon(Icons.lock,
                                      size: 14, color: AppColors.seseGold),
                                  const SizedBox(width: 4),
                                ],
                                const Text('Auto SOS',
                                    style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.green)),
                              ],
                            ),
                          ),
                        );
                      }),
                      const SizedBox(height: 16),
                    ],
                  );
                },
              ),

              // ── User Saved Emergency Contacts (up to 5) ─────────────────
              Row(
                children: [
                  Expanded(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            'My Emergency Contacts (${profile.savedContacts.length}/${SosService.maxSavedContacts})',
                            style: theme.textTheme.titleSmall
                                ?.copyWith(fontWeight: FontWeight.bold),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 2),
                        SettingsInfoButton(
                          tooltipId: 'sos_my_emergency_contacts',
                          title: 'My Emergency Contacts',
                          userId: widget.user.uid,
                        ),
                      ],
                    ),
                  ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.seseGold,
                      foregroundColor: Colors.black,
                    ),
                    onPressed: profile.savedContacts.length >=
                            SosService.maxSavedContacts
                        ? null
                        : () =>
                            _openAddOrEditContactSheet(profile.savedContacts),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('Add Contact'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (profile.savedContacts.isEmpty)
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    'No emergency contacts added yet.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                )
              else
                ...profile.savedContacts.map(
                  (c) => Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 12, 10, 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              CircleAvatar(
                                backgroundColor:
                                    Colors.red.withValues(alpha: 0.12),
                                child: const Icon(
                                  Icons.contact_phone_outlined,
                                  color: Colors.red,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      c.fullName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.titleSmall
                                          ?.copyWith(
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '${c.relationship} • ${c.phoneNormalized}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: _buildStatusBadge(c, cs),
                                ),
                              ),
                              if (c.isDeclined || c.isSavedExternal)
                                IconButton(
                                  tooltip: c.isDeclined
                                      ? 'Resend Request'
                                      : 'Check & Send Request',
                                  visualDensity: VisualDensity.compact,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: 36,
                                  ),
                                  icon: Icon(
                                    c.isDeclined
                                        ? Icons.refresh
                                        : Icons.send_outlined,
                                    size: 20,
                                  ),
                                  onPressed: () => _resendContactRequest(c),
                                ),
                              IconButton(
                                tooltip: 'Edit',
                                visualDensity: VisualDensity.compact,
                                constraints: const BoxConstraints(
                                  minWidth: 36,
                                  minHeight: 36,
                                ),
                                icon: const Icon(Icons.edit_outlined, size: 20),
                                onPressed: () => _openAddOrEditContactSheet(
                                  profile.savedContacts,
                                  existing: c,
                                ),
                              ),
                              IconButton(
                                tooltip: 'Remove',
                                visualDensity: VisualDensity.compact,
                                constraints: const BoxConstraints(
                                  minWidth: 36,
                                  minHeight: 36,
                                ),
                                icon: const Icon(
                                  Icons.delete_outline,
                                  color: Colors.red,
                                  size: 20,
                                ),
                                onPressed: () =>
                                    _deleteContact(profile.savedContacts, c),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
          );
        },
      ),
    );
  }
}

class _EmergencyContactEditorSheet extends StatefulWidget {
  final SosEmergencyContact? existing;
  final String userPhoneNorm;

  const _EmergencyContactEditorSheet({
    required this.existing,
    required this.userPhoneNorm,
  });

  @override
  State<_EmergencyContactEditorSheet> createState() =>
      _EmergencyContactEditorSheetState();
}

class _EmergencyContactEditorSheetState
    extends State<_EmergencyContactEditorSheet> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _phoneCtrl;
  late String _rel;
  late bool _notify;
  String? _err;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.existing?.fullName ?? '');
    _phoneCtrl =
        TextEditingController(text: widget.existing?.phoneNumber ?? '');
    final initialRel = widget.existing?.relationship ?? 'Parent';
    _rel = AgeVerificationRules.emergencyRelationships.contains(initialRel)
        ? initialRel
        : 'Parent';
    _notify = widget.existing?.notifyOnSos ?? true;
  }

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
    return Material(
      color: theme.scaffoldBackgroundColor,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          16,
          20,
          MediaQuery.of(context).viewInsets.bottom + 20,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.existing == null
                  ? 'Add Emergency Contact'
                  : 'Edit Emergency Contact',
              style: theme.textTheme.titleMedium
                  ?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            if (_err != null) ...[
              Text(_err!,
                  style: const TextStyle(color: Colors.red, fontSize: 12.5)),
              const SizedBox(height: 8),
            ],
            TextField(
              controller: _nameCtrl,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                labelText: 'Full Name',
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
            DropdownButtonFormField<String>(
              initialValue: _rel,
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
              items: AgeVerificationRules.emergencyRelationships
                  .map((r) => DropdownMenuItem(value: r, child: Text(r)))
                  .toList(),
              onChanged: (v) {
                if (v != null) setState(() => _rel = v);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _phoneCtrl,
              keyboardType: TextInputType.phone,
              decoration: InputDecoration(
                labelText: 'Phone Number',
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
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Notify on SOS Alert'),
              value: _notify,
              activeThumbColor: AppColors.seseGold,
              onChanged: (v) => setState(() => _notify = v),
            ),
            const SizedBox(height: 12),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(vertical: 14),
              ),
              onPressed: () {
                final n = _nameCtrl.text.trim();
                final p = _phoneCtrl.text.trim();
                if (n.length < 2) {
                  setState(
                      () => _err = 'Enter full name (min 2 characters).');
                  return;
                }
                final norm = AgeVerificationRules.normalizePhone(p);
                if (norm.isEmpty) {
                  setState(() => _err = 'Enter a valid phone number.');
                  return;
                }
                if (widget.userPhoneNorm.isNotEmpty &&
                    norm == widget.userPhoneNorm) {
                  setState(
                      () => _err = 'Cannot add your own phone number.');
                  return;
                }
                Navigator.of(context).pop(
                  SosEmergencyContact(
                    id: widget.existing?.id ??
                        'sos_${DateTime.now().millisecondsSinceEpoch}',
                    fullName: n,
                    relationship: _rel,
                    phoneNumber: p,
                    phoneNormalized: norm,
                    notifyOnSos: _notify,
                  ),
                );
              },
              child: const Text('Save Contact',
                  style: TextStyle(fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }
}

class _IncomingEmergencyRequestModal extends StatefulWidget {
  final String requestId;
  final String? fallbackRequesterFirstName;
  final String? fallbackRelationship;

  const _IncomingEmergencyRequestModal({
    required this.requestId,
    this.fallbackRequesterFirstName,
    this.fallbackRelationship,
  });

  @override
  State<_IncomingEmergencyRequestModal> createState() =>
      _IncomingEmergencyRequestModalState();
}

class _IncomingEmergencyRequestModalState
    extends State<_IncomingEmergencyRequestModal> {
  EmergencyContactRequest? _req;
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final req = await SosService.instance
        .fetchEmergencyContactRequest(widget.requestId);
    if (!mounted) return;
    setState(() {
      _req = req;
      _loading = false;
    });
  }

  Future<void> _respond(bool accept) async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await SosService.instance.respondEmergencyContactRequest(
        requestId: widget.requestId,
        accept: accept,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            accept
                ? 'Emergency contact request accepted.'
                : 'Emergency contact request declined.',
          ),
          backgroundColor: accept ? Colors.green : Colors.orange.shade800,
        ),
      );
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.message ?? 'Could not process your response.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = 'Could not process your response: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final requesterFirst = _req?.requesterFirstName ??
        ((widget.fallbackRequesterFirstName ?? '').trim().isNotEmpty
            ? widget.fallbackRequesterFirstName!.trim()
            : 'Someone');
    final relationship = _req?.relationship ??
        ((widget.fallbackRelationship ?? '').trim().isNotEmpty
            ? widget.fallbackRelationship!.trim()
            : 'Emergency Contact');
    final alreadyHandled = _req != null && !_req!.isPending;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: AppColors.seseGold.withValues(alpha: 0.16),
                  child: const Icon(
                    Icons.shield_outlined,
                    color: AppColors.seseGold,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Emergency Contact Request',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 20),
                child: Center(child: CircularProgressIndicator()),
              )
            else ...[
              Text.rich(
                TextSpan(
                  style: theme.textTheme.bodyLarge,
                  children: [
                    TextSpan(
                      text: requesterFirst,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const TextSpan(text: ' added you as their '),
                    TextSpan(
                      text: relationship,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const TextSpan(text: '.'),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Accepting confirms you will receive live SOS alerts and location updates if they ever trigger an emergency.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: const TextStyle(color: Colors.red, fontSize: 12.5),
                ),
              ],
              const SizedBox(height: 18),
              if (alreadyHandled)
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    _req!.isConfirmed
                        ? 'You already accepted this request.'
                        : 'You already declined this request.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _submitting ? null : () => _respond(false),
                        child: const Text('Decline'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.seseGold,
                          foregroundColor: Colors.black,
                        ),
                        onPressed: _submitting ? null : () => _respond(true),
                        child: _submitting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.black,
                                ),
                              )
                            : const Text(
                                'Accept',
                                style: TextStyle(fontWeight: FontWeight.bold),
                              ),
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
