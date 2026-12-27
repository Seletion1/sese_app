import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';
import '../../auth/hub_session_guard.dart';
import '../services/hub_access_service.dart';

/// Staff Management console. Super Admins (`isSuperAdmin` / primary owners)
/// can provision new staff and tap any other staff card to edit tier,
/// scoped permissions, jurisdiction scope, suspend/reactivate, or permanently
/// revoke access. `firestore.rules` enforces Super-Admin-only writes and
/// self-protection server-side.
class StaffManagementScreen extends StatefulWidget {
  final String staffEmail;
  final bool isSuperAdmin;
  final HubAccessService accessService;

  const StaffManagementScreen({
    super.key,
    required this.staffEmail,
    this.isSuperAdmin = false,
    HubAccessService? accessService,
  }) : accessService = accessService ?? const _DefaultAccess();

  @override
  State<StaffManagementScreen> createState() => _StaffManagementScreenState();
}

/// Lazily constructs the production service so the widget stays
/// instantiable in tests without Firebase.
class _DefaultAccess extends HubAccessService {
  const _DefaultAccess() : super();
}

class _StaffManagementScreenState extends State<StaffManagementScreen> {
  bool get _canManage =>
      widget.isSuperAdmin || isPrimaryOwnerEmail(widget.staffEmail);

  @override
  void initState() {
    super.initState();
    // Force-refresh the ID token BEFORE the staff WatchStream opens.
    ensureFreshHubIdToken();
  }

  CollectionReference<Map<String, dynamic>>? get _staffCollection {
    try {
      return FirebaseFirestore.instance.collection('hub_staff');
    } catch (_) {
      return null;
    }
  }

  Future<void> _openAddStaffModal() async {
    if (!_canManage) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AddStaffDialog(
        provisionerEmail: widget.staffEmail,
        isSuperAdmin: _canManage,
        accessService: widget.accessService,
      ),
    );
  }

  Future<void> _openManageStaffSheet(HubStaffRecord record) async {
    if (!_canManage) return;
    final isSelf = record.email.trim().toLowerCase() ==
        widget.staffEmail.trim().toLowerCase();
    if (isSelf) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => EditStaffAccessSheet(
        actorEmail: widget.staffEmail,
        isSuperAdmin: _canManage,
        record: record,
        accessService: widget.accessService,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final col = _staffCollection;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Staff Management'),
        actions: [
          if (_canManage)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: FilledButton.icon(
                icon: const Icon(Icons.person_add_alt),
                label: const Text('Add Staff'),
                onPressed: _openAddStaffModal,
              ),
            ),
        ],
      ),
      body: col == null
          ? const Center(child: Text('Firestore unavailable.'))
          : StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: col.snapshots(),
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting && !snapshot.hasData) {
                  return const SeseListSkeleton(itemCount: 4);
                }
                if (snapshot.hasError) {
                  if (isHubSessionExpiredError(snapshot.error)) {
                    return const HubSessionExpiredView(
                        contextLabel: 'staff list');
                  }
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        'Failed to load staff: ${FriendlyErrorMapper.format(snapshot.error)}',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  );
                }
                final docs = snapshot.data?.docs ?? [];
                if (docs.isEmpty) {
                  return const Center(
                    child: Text(
                      'No provisioned staff yet.\nUse Add Staff to register the first member.',
                      textAlign: TextAlign.center,
                    ),
                  );
                }
                return ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: docs.length,
                  itemBuilder: (context, index) {
                    final record = HubStaffRecord.fromMap(docs[index].data());
                    final isSelf = record.email.trim().toLowerCase() ==
                        widget.staffEmail.trim().toLowerCase();
                    return StaffRecordCard(
                      record: record,
                      isSelf: isSelf,
                      canManage: _canManage && !isSelf,
                      onTap: (_canManage && !isSelf)
                          ? () => _openManageStaffSheet(record)
                          : null,
                    );
                  },
                );
              },
            ),
    );
  }
}

class StaffRecordCard extends StatelessWidget {
  final HubStaffRecord record;
  final bool isSelf;
  final bool canManage;
  final VoidCallback? onTap;

  const StaffRecordCard({
    super.key,
    required this.record,
    this.isSelf = false,
    this.canManage = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final role = parseHubStaffRole(record.roleRaw);
    final roleLabel = record.isRevoked
        ? 'Revoked'
        : role == UserRole.superRole
            ? 'Super'
            : role == UserRole.admin
                ? 'Admin'
                : 'Agent';

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        onTap: onTap,
        leading: UserAvatar(displayName: record.email, radius: 20),
        title: Row(
          children: [
            Expanded(
              child: Text(
                record.email,
                style:
                    const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (isSelf) ...[
              const SizedBox(width: 6),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: Colors.amber.shade100,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.amber.shade400),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.lock_outline,
                        size: 12, color: Colors.amber.shade900),
                    const SizedBox(width: 4),
                    Text(
                      'You (Protected)',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: Colors.amber.shade900,
                      ),
                    ),
                  ],
                ),
              ),
            ] else if (canManage) ...[
              const SizedBox(width: 6),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Manage',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                  Icon(
                    Icons.chevron_right,
                    size: 18,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ],
              ),
            ],
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (record.sequentialId.isNotEmpty)
                  Chip(
                    avatar: const Icon(Icons.tag, size: 14),
                    label: Text(
                      record.sequentialId,
                      style: const TextStyle(
                          fontSize: 11, fontWeight: FontWeight.bold),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                Chip(
                  label: Text(
                    roleLabel,
                    style: const TextStyle(
                        fontSize: 11, fontWeight: FontWeight.bold),
                  ),
                  visualDensity: VisualDensity.compact,
                ),
                _StaffStatusBadge(record: record),
                // Jurisdiction scope chip (Global vs country code).
                Chip(
                  avatar: Icon(
                    record.countryScope == countryScopeGlobal
                        ? Icons.public
                        : Icons.flag_outlined,
                    size: 14,
                  ),
                  label: Text(
                    record.countryScope == countryScopeGlobal
                        ? 'Global'
                        : record.countryScope,
                    style: const TextStyle(
                        fontSize: 11, fontWeight: FontWeight.bold),
                  ),
                  visualDensity: VisualDensity.compact,
                ),
                for (final perm in record.assignedPermissions.take(4))
                  Chip(
                    label: Text(
                      hubModuleCatalog[perm] ??
                          hubSectionCatalog[perm] ??
                          perm,
                      style: const TextStyle(fontSize: 11),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                if (record.assignedPermissions.length > 4)
                  Chip(
                    label: Text(
                        '+${record.assignedPermissions.length - 4} more',
                        style: const TextStyle(fontSize: 11)),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
            if (record.assignedBy.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'Provisioned by ${record.assignedBy}',
                  style: TextStyle(
                      fontSize: 11, color: Colors.grey.shade600),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StaffStatusBadge extends StatelessWidget {
  final HubStaffRecord record;
  const _StaffStatusBadge({required this.record});

  @override
  Widget build(BuildContext context) {
    final String label;
    final Color bgColor;
    final Color textColor;

    if (record.isRevoked) {
      label = 'REVOKED';
      bgColor = Colors.red.shade50;
      textColor = Colors.red.shade800;
    } else if (record.isSuspended) {
      label = 'SUSPENDED';
      bgColor = Colors.orange.shade50;
      textColor = Colors.orange.shade900;
    } else if (!record.active) {
      label = 'INACTIVE';
      bgColor = Colors.grey.shade200;
      textColor = Colors.grey.shade800;
    } else {
      label = 'Active';
      bgColor = Colors.green.shade50;
      textColor = Colors.green.shade800;
    }

    return Chip(
      backgroundColor: bgColor,
      side: BorderSide(color: textColor.withValues(alpha: 0.35)),
      label: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.bold,
          color: textColor,
        ),
      ),
      visualDensity: VisualDensity.compact,
    );
  }
}

/// "Add Staff / Provision User" modal: Gmail pre-authorization with
/// explicit module check-offs.
///
/// Rendered only from the owner-exclusive Staff console, and
/// [HubAccessService.provisionStaff] re-verifies the provisioner email
/// before writing — a Super-role non-owner can never reach this code
/// path, and the server rejects forged writes regardless. `staff_manage`
/// is offered for Super-role grantees only.
class AddStaffDialog extends StatefulWidget {
  final String provisionerEmail;
  final bool isSuperAdmin;
  final HubAccessService accessService;

  const AddStaffDialog({
    super.key,
    required this.provisionerEmail,
    this.isSuperAdmin = false,
    required this.accessService,
  });

  @override
  State<AddStaffDialog> createState() => AddStaffDialogState();
}

enum AdminTier { superAdmin, scopedSubAdmin }

class AddStaffDialogState extends State<AddStaffDialog> {
  final _formKey = GlobalKey<FormState>();
  final _emailCtrl = TextEditingController();
  final _countryCtrl = TextEditingController();
  AdminTier _selectedTier = AdminTier.scopedSubAdmin;
  UserRole _role = UserRole.admin;
  final Set<String> _permissions = {
    permSupportChat,
    permEditFares,
  };

  /// Jurisdiction scope: true = Global, false = specific country code.
  bool _scopeIsGlobal = true;
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _emailCtrl.dispose();
    _countryCtrl.dispose();
    super.dispose();
  }

  void _onTierChanged(AdminTier tier) {
    setState(() {
      _selectedTier = tier;
      if (tier == AdminTier.superAdmin) {
        _role = UserRole.superRole;
        _permissions.addAll(hubModuleCatalog.keys);
      } else {
        _role = UserRole.admin;
        _permissions.remove(permStaffManage);
      }
    });
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final finalPerms = _selectedTier == AdminTier.superAdmin
          ? hubModuleCatalog.keys.toList()
          : _permissions.toList();
      final scope = _scopeIsGlobal
          ? countryScopeGlobal
          : normalizeCountryScope(_countryCtrl.text);

      await widget.accessService.provisionStaff(
        provisionerEmail: widget.provisionerEmail,
        callerIsSuperAdmin: widget.isSuperAdmin,
        candidateEmail: _emailCtrl.text,
        role: _role,
        assignedPermissions: finalPerms,
        countryScope: scope,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${_emailCtrl.text.trim().toLowerCase()} provisioned as '
            '${_selectedTier == AdminTier.superAdmin ? "Super Admin" : "Scoped Sub-Admin"}.',
          ),
          backgroundColor: Colors.green.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      debugPrint('StaffManagementDialog error: $e');
      setState(() {
        _error =
            'Unable to provision staff member. Please check details and try again.';
        _submitting = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      // 16px insets keep the form edge-to-edge on phones (the default 40
      // insets + fixed content left a narrow column).
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: const Text('Add Admin / Provision Staff'),
      // double.infinity (not fixed 460) so the form spans the dialog on
      // phones instead of overflowing a narrow viewport; the dialog's
      // own constraints cap it on wide screens.
      content: SizedBox(
        width: double.infinity,
        child: SingleChildScrollView(
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextFormField(
                  controller: _emailCtrl,
                  keyboardType: TextInputType.emailAddress,
                  decoration: const InputDecoration(
                    labelText: "Admin's Email address",
                    hintText: 'admin@sesetech.com',
                    isDense: true,
                    prefixIcon: Icon(Icons.email_outlined),
                  ),
                  validator: (v) {
                    final t = (v ?? '').trim();
                    if (t.isEmpty) return 'Email is required';
                    if (!t.contains('@')) return 'Enter a valid email';
                    return null;
                  },
                ),
                const SizedBox(height: 16),
                _StaffAccessFormFields(
                  selectedTier: _selectedTier,
                  onTierChanged: _onTierChanged,
                  permissions: _permissions,
                  onPermissionToggled: (key, selected) => setState(() {
                    if (selected) {
                      _permissions.add(key);
                    } else {
                      _permissions.remove(key);
                    }
                  }),
                  scopeIsGlobal: _scopeIsGlobal,
                  onScopeIsGlobalChanged: (v) =>
                      setState(() => _scopeIsGlobal = v),
                  countryCtrl: _countryCtrl,
                  error: _error,
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton.icon(
          icon: _submitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.white))
              : const Icon(Icons.person_add_alt),
          label: Text(_submitting ? 'Provisioning…' : 'Provision Admin'),
          onPressed: _submitting ? null : _submit,
        ),
      ],
    );
  }
}

/// Shared tier, scoped permission, sub-section, and jurisdiction fields
/// reused by both [AddStaffDialog] and [EditStaffAccessSheet].
class _StaffAccessFormFields extends StatelessWidget {
  final AdminTier selectedTier;
  final ValueChanged<AdminTier> onTierChanged;
  final Set<String> permissions;
  final void Function(String key, bool selected) onPermissionToggled;
  final bool scopeIsGlobal;
  final ValueChanged<bool> onScopeIsGlobalChanged;
  final TextEditingController countryCtrl;
  final String? error;

  const _StaffAccessFormFields({
    required this.selectedTier,
    required this.onTierChanged,
    required this.permissions,
    required this.onPermissionToggled,
    required this.scopeIsGlobal,
    required this.onScopeIsGlobalChanged,
    required this.countryCtrl,
    this.error,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Admin Tier Assignment',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
        ),
        const SizedBox(height: 8),
        SegmentedButton<AdminTier>(
          segments: const [
            ButtonSegment<AdminTier>(
              value: AdminTier.superAdmin,
              label: Text('Super Admin'),
              icon: Icon(Icons.security),
            ),
            ButtonSegment<AdminTier>(
              value: AdminTier.scopedSubAdmin,
              label: Text('Scoped Sub-Admin'),
              icon: Icon(Icons.admin_panel_settings_outlined),
            ),
          ],
          selected: {selectedTier},
          onSelectionChanged: (Set<AdminTier> newSelection) {
            onTierChanged(newSelection.first);
          },
        ),
        const SizedBox(height: 16),
        if (selectedTier == AdminTier.superAdmin) ...[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.amber.shade50,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.amber.shade300),
            ),
            child: Row(
              children: [
                Icon(Icons.star, color: Colors.amber.shade800),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Super Admin tier automatically grants full system permissions across all modules.',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ] else ...[
          const Text(
            'Scoped Permissions Checklist',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
          ),
          const SizedBox(height: 4),
          const Text(
            'Select specific modules and administrative actions allowed for this Sub-Admin.',
            style: TextStyle(fontSize: 11, color: Colors.grey),
          ),
          const SizedBox(height: 8),
          ...hubModuleCatalog.entries
              .where((entry) => entry.key != permStaffManage)
              .map((entry) {
            final selected = permissions.contains(entry.key);
            return CheckboxListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: Text(
                entry.value,
                style: const TextStyle(fontSize: 13),
              ),
              value: selected,
              onChanged: (v) => onPermissionToggled(entry.key, v == true),
            );
          }),
        ],
        const SizedBox(height: 16),
        const Text(
          'Sub-Section Permissions',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
        ),
        const SizedBox(height: 4),
        const Text(
          'Optional fine-grained grants inside modules (e.g. Pricing '
          'without API keys). Leave all unchecked to allow every '
          'section under the granted modules (legacy behavior).',
          style: TextStyle(fontSize: 11, color: Colors.grey),
        ),
        const SizedBox(height: 8),
        ...hubSectionCatalog.entries.map((entry) {
          final selected = permissions.contains(entry.key);
          return CheckboxListTile(
            dense: true,
            contentPadding: const EdgeInsets.only(left: 12),
            controlAffinity: ListTileControlAffinity.leading,
            title: Text(
              entry.value,
              style: const TextStyle(fontSize: 13),
            ),
            value: selected,
            onChanged: (v) => onPermissionToggled(entry.key, v == true),
          );
        }),
        const SizedBox(height: 16),
        const Text(
          'Jurisdiction Scope',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
        ),
        const SizedBox(height: 4),
        const Text(
          'Global sees every country. A specific scope locks data '
          'views (Active Rides today) to that country code.',
          style: TextStyle(fontSize: 11, color: Colors.grey),
        ),
        const SizedBox(height: 8),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment<bool>(
              value: true,
              label: Text('Global'),
              icon: Icon(Icons.public),
            ),
            ButtonSegment<bool>(
              value: false,
              label: Text('Specific Country'),
              icon: Icon(Icons.flag_outlined),
            ),
          ],
          selected: {scopeIsGlobal},
          onSelectionChanged: (s) => onScopeIsGlobalChanged(s.first),
        ),
        if (!scopeIsGlobal) ...[
          const SizedBox(height: 8),
          TextFormField(
            controller: countryCtrl,
            textCapitalization: TextCapitalization.characters,
            decoration: const InputDecoration(
              labelText: 'Country Code (ISO, e.g. NG)',
              isDense: true,
              prefixIcon: Icon(Icons.flag_outlined),
            ),
            validator: (v) {
              if (scopeIsGlobal) return null;
              if ((v ?? '').trim().isEmpty) {
                return 'Enter a country code or switch to Global';
              }
              return null;
            },
          ),
        ],
        if (error != null) ...[
          const SizedBox(height: 12),
          Text(
            error!,
            style: TextStyle(color: Colors.red.shade800, fontSize: 12),
          ),
        ],
      ],
    );
  }
}

/// Super-Admin-only modal bottom sheet to edit a staff member's tier,
/// scoped permissions, jurisdiction scope, suspend/reactivate, or permanently
/// revoke access.
class EditStaffAccessSheet extends StatefulWidget {
  final String actorEmail;
  final bool isSuperAdmin;
  final HubStaffRecord record;
  final HubAccessService accessService;

  const EditStaffAccessSheet({
    super.key,
    required this.actorEmail,
    this.isSuperAdmin = true,
    required this.record,
    required this.accessService,
  });

  @override
  State<EditStaffAccessSheet> createState() => EditStaffAccessSheetState();
}

class EditStaffAccessSheetState extends State<EditStaffAccessSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _countryCtrl;
  late final AdminTier _initialTier;
  late AdminTier _selectedTier;
  late final Set<String> _permissions;
  late bool _scopeIsGlobal;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final currentRole = parseHubStaffRole(widget.record.roleRaw);
    _initialTier = currentRole == UserRole.superRole
        ? AdminTier.superAdmin
        : AdminTier.scopedSubAdmin;
    _selectedTier = _initialTier;
    _permissions = widget.record.assignedPermissions.toSet();
    if (_selectedTier == AdminTier.superAdmin) {
      _permissions.addAll(hubModuleCatalog.keys);
    }
    _scopeIsGlobal = widget.record.countryScope == countryScopeGlobal;
    _countryCtrl = TextEditingController(
      text: _scopeIsGlobal ? '' : widget.record.countryScope,
    );
  }

  @override
  void dispose() {
    _countryCtrl.dispose();
    super.dispose();
  }

  void _onTierChanged(AdminTier tier) {
    setState(() {
      _selectedTier = tier;
      if (tier == AdminTier.superAdmin) {
        _permissions.addAll(hubModuleCatalog.keys);
      } else {
        _permissions.remove(permStaffManage);
      }
    });
  }

  Future<void> _saveUpdatedAccess() async {
    if (!_formKey.currentState!.validate()) return;

    // Require explicit confirmation when promoting someone to Super Admin.
    if (_initialTier != AdminTier.superAdmin &&
        _selectedTier == AdminTier.superAdmin) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Promote to Super Admin?'),
          content: Text(
            'Promoting ${widget.record.email} to Super Admin grants full '
            'system access across all modules, dynamic configuration, and '
            'staff management.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Confirm Promotion'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      final role = _selectedTier == AdminTier.superAdmin
          ? UserRole.superRole
          : UserRole.admin;
      final finalPerms = _selectedTier == AdminTier.superAdmin
          ? {...hubModuleCatalog.keys, ..._permissions}.toList()
          : _permissions.where((p) => p != permStaffManage).toList();
      final scope = _scopeIsGlobal
          ? countryScopeGlobal
          : normalizeCountryScope(_countryCtrl.text);

      await widget.accessService.updateStaffAccess(
        actorEmail: widget.actorEmail,
        callerIsSuperAdmin: widget.isSuperAdmin,
        targetEmail: widget.record.email,
        role: role,
        assignedPermissions: finalPerms,
        countryScope: scope,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Updated access for ${widget.record.email}.'),
          backgroundColor: Colors.green.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      debugPrint('EditStaffAccessSheet save error: $e');
      setState(() {
        _error = 'Unable to update staff access: $e';
        _submitting = false;
      });
    }
  }

  Future<void> _toggleSuspension() async {
    final willSuspend = !widget.record.isSuspended && widget.record.active;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.accessService.setStaffSuspended(
        actorEmail: widget.actorEmail,
        callerIsSuperAdmin: widget.isSuperAdmin,
        targetEmail: widget.record.email,
        suspended: willSuspend,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            willSuspend
                ? '${widget.record.email} has been suspended.'
                : '${widget.record.email} has been reactivated.',
          ),
          backgroundColor:
              willSuspend ? Colors.orange.shade800 : Colors.green.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      debugPrint('EditStaffAccessSheet suspension error: $e');
      setState(() {
        _error = 'Unable to update suspension status: $e';
        _submitting = false;
      });
    }
  }

  Future<void> _confirmAndRevokePermanently() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Revoke Admin Access Permanently?'),
        content: Text(
          'This will immediately revoke ${widget.record.email}\'s access, '
          'clear all module permissions, and lock their active Sese Hub '
          'session while preserving their staff ID '
          '(${widget.record.sequentialId.isNotEmpty ? widget.record.sequentialId : "history"}) '
          'for audit records.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Confirm Revoke'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await widget.accessService.revokeStaffAccess(
        actorEmail: widget.actorEmail,
        callerIsSuperAdmin: widget.isSuperAdmin,
        targetEmail: widget.record.email,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Permanently revoked access for ${widget.record.email}.'),
          backgroundColor: Colors.red.shade800,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      debugPrint('EditStaffAccessSheet revoke error: $e');
      setState(() {
        _error = 'Unable to revoke staff access: $e';
        _submitting = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isSuspendedOrInactive =
        widget.record.isSuspended || !widget.record.active;
    final viewInsets = MediaQuery.of(context).viewInsets;

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + viewInsets.bottom),
      child: SingleChildScrollView(
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Edit Staff Access & Permissions',
                style: Theme.of(context)
                    .textTheme
                    .titleLarge
                    ?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.outlineVariant,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        UserAvatar(displayName: widget.record.email, radius: 18),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                widget.record.email,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                ),
                              ),
                              if (widget.record.assignedBy.isNotEmpty)
                                Text(
                                  'Provisioned by ${widget.record.assignedBy}',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: Colors.grey.shade600,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        if (widget.record.sequentialId.isNotEmpty)
                          Chip(
                            avatar: const Icon(Icons.tag, size: 14),
                            label: Text(
                              widget.record.sequentialId,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            visualDensity: VisualDensity.compact,
                          ),
                        _StaffStatusBadge(record: widget.record),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              _StaffAccessFormFields(
                selectedTier: _selectedTier,
                onTierChanged: _onTierChanged,
                permissions: _permissions,
                onPermissionToggled: (key, selected) => setState(() {
                  if (selected) {
                    _permissions.add(key);
                  } else {
                    _permissions.remove(key);
                  }
                }),
                scopeIsGlobal: _scopeIsGlobal,
                onScopeIsGlobalChanged: (v) =>
                    setState(() => _scopeIsGlobal = v),
                countryCtrl: _countryCtrl,
                error: _error,
              ),
              const SizedBox(height: 20),
              FilledButton.icon(
                icon: _submitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.save_outlined),
                label: Text(_submitting ? 'Saving…' : 'Save Updated Access'),
                onPressed: _submitting ? null : _saveUpdatedAccess,
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                icon: Icon(
                  isSuspendedOrInactive
                      ? Icons.play_circle_outline
                      : Icons.pause_circle_outline,
                  color: isSuspendedOrInactive
                      ? Colors.green.shade700
                      : Colors.orange.shade800,
                ),
                label: Text(
                  isSuspendedOrInactive
                      ? 'Reactivate Access'
                      : 'Suspend Access',
                  style: TextStyle(
                    color: isSuspendedOrInactive
                        ? Colors.green.shade800
                        : Colors.orange.shade900,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                onPressed: _submitting ? null : _toggleSuspension,
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.red.shade700,
                  side: BorderSide(color: Colors.red.shade300),
                ),
                icon: const Icon(Icons.block),
                label: const Text('Revoke Admin Access Permanently'),
                onPressed:
                    _submitting ? null : _confirmAndRevokePermanently,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
