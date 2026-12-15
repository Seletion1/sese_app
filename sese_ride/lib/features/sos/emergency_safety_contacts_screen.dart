import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';
import '../family/family_profile_screen.dart';
import 'sos_shield_button.dart';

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

    final nameCtrl = TextEditingController(text: existing?.fullName ?? '');
    final phoneCtrl = TextEditingController(text: existing?.phoneNumber ?? '');
    String rel = existing?.relationship ?? 'Parent';
    if (!AgeVerificationRules.emergencyRelationships.contains(rel)) {
      rel = 'Parent';
    }
    bool notify = existing?.notifyOnSos ?? true;
    String? err;

    final saved = await showModalBottomSheet<SosEmergencyContact>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final theme = Theme.of(ctx);
          final cs = theme.colorScheme;
          return Container(
            decoration: BoxDecoration(
              color: theme.scaffoldBackgroundColor,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(24)),
            ),
            padding: EdgeInsets.fromLTRB(
              20,
              16,
              20,
              MediaQuery.of(ctx).viewInsets.bottom + 20,
            ),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    existing == null
                        ? 'Add Emergency Contact'
                        : 'Edit Emergency Contact',
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 12),
                  if (err != null) ...[
                    Text(err!,
                        style: const TextStyle(color: Colors.red, fontSize: 12.5)),
                    const SizedBox(height: 8),
                  ],
                  TextField(
                    controller: nameCtrl,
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
                    initialValue: rel,
                    decoration: InputDecoration(
                      labelText: 'Relationship',
                      prefixIcon:
                          const Icon(Icons.supervisor_account_outlined),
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
                      if (v != null) setModalState(() => rel = v);
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: phoneCtrl,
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
                    value: notify,
                    activeThumbColor: AppColors.seseGold,
                    onChanged: (v) => setModalState(() => notify = v),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.seseGold,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed: () {
                      final n = nameCtrl.text.trim();
                      final p = phoneCtrl.text.trim();
                      if (n.length < 2) {
                        setModalState(
                            () => err = 'Enter full name (min 2 characters).');
                        return;
                      }
                      final norm = AgeVerificationRules.normalizePhone(p);
                      if (norm.isEmpty) {
                        setModalState(() => err = 'Enter a valid phone number.');
                        return;
                      }
                      if (_userPhoneNorm.isNotEmpty && norm == _userPhoneNorm) {
                        setModalState(() =>
                            err = 'Cannot add your own phone number.');
                        return;
                      }
                      Navigator.of(ctx).pop(
                        SosEmergencyContact(
                          id: existing?.id ??
                              'sos_${DateTime.now().millisecondsSinceEpoch}',
                          fullName: n,
                          relationship: rel,
                          phoneNumber: p,
                          phoneNormalized: norm,
                          notifyOnSos: notify,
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
        },
      ),
    );

    nameCtrl.dispose();
    phoneCtrl.dispose();

    if (saved == null) return;
    final updated = List<SosEmergencyContact>.from(currentContacts);
    final idx = updated.indexWhere((c) => c.id == saved.id);
    if (idx >= 0) {
      updated[idx] = saved;
    } else {
      updated.add(saved);
    }
    try {
      await _sos.saveEmergencyContacts(uid: widget.user.uid, contacts: updated);
      _snack('Emergency contact saved.');
    } catch (e) {
      _snack('Failed to save: $e', isError: true);
    }
  }

  Future<void> _deleteContact(
    List<SosEmergencyContact> currentContacts,
    SosEmergencyContact target,
  ) async {
    final updated = currentContacts.where((c) => c.id != target.id).toList();
    try {
      await _sos.saveEmergencyContacts(uid: widget.user.uid, contacts: updated);
      _snack('Contact removed.');
    } catch (e) {
      _snack('Failed to remove: $e', isError: true);
    }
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
                            child: Text(
                              'SOS Safety Shield',
                              style: theme.textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.bold),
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
                      const SizedBox(height: 8),
                      Text(
                        profile.isMinor
                            ? 'SOS protection is permanently active across all screens and trips for accounts under 18 and cannot be hidden.'
                            : 'SOS is always active during rides and deliveries. Tap or press-and-hold (2.5s) the red shield in an emergency.',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      if (!profile.isMinor) ...[
                        const Divider(height: 20),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text(
                            'Show Quick SOS Button on Idle Home Screen',
                            style: TextStyle(
                                fontWeight: FontWeight.w600, fontSize: 14),
                          ),
                          subtitle: const Text(
                            'When off, the button hides only while idle on the home map. It automatically reappears during active trips.',
                            style: TextStyle(fontSize: 12),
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
                child: ListTile(
                  leading: const Icon(Icons.family_restroom_outlined,
                      color: AppColors.seseGold),
                  title: const Text('Manage Family Profile',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                  subtitle: const Text(
                    'Confirmed linked parents & children automatically receive your SOS alerts.',
                    style: TextStyle(fontSize: 12),
                  ),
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
                            trailing: const Text('Auto SOS',
                                style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.green)),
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
                    child: Text(
                      'My Emergency Contacts (${profile.savedContacts.length}/${SosService.maxSavedContacts})',
                      style: theme.textTheme.titleSmall
                          ?.copyWith(fontWeight: FontWeight.bold),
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
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    'Add up to ${SosService.maxSavedContacts} trusted contacts who will receive your live GPS location immediately if you trigger SOS.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                )
              else
                ...profile.savedContacts.map(
                  (c) => Card(
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: CircleAvatar(
                        backgroundColor: Colors.red.withValues(alpha: 0.12),
                        child: const Icon(Icons.contact_phone_outlined,
                            color: Colors.red),
                      ),
                      title: Text(c.fullName,
                          style: const TextStyle(fontWeight: FontWeight.bold)),
                      subtitle:
                          Text('${c.relationship} • ${c.phoneNormalized}'),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.edit_outlined, size: 20),
                            onPressed: () => _openAddOrEditContactSheet(
                              profile.savedContacts,
                              existing: c,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline,
                                color: Colors.red, size: 20),
                            onPressed: () =>
                                _deleteContact(profile.savedContacts, c),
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
