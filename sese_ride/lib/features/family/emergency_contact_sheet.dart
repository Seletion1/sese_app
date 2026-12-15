import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

/// Presents the Parent / Guardian & Emergency Contact modal bottom sheet.
///
/// Used both during minor Customer KYC (`13 <= age < 18`) and from
/// the Family Profile screen when a user adds a Parent / Guardian.
Future<EmergencyContactModel?> showMinorEmergencyContactSheet(
  BuildContext context, {
  required String userPhoneNormalized,
  EmergencyContactModel? initialContact,
  String submitButtonLabel = 'Save & Continue Verification',
}) {
  return showModalBottomSheet<EmergencyContactModel>(
    context: context,
    isScrollControlled: true,
    isDismissible: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _MinorEmergencyContactSheet(
      userPhoneNormalized: userPhoneNormalized,
      initialContact: initialContact,
      submitButtonLabel: submitButtonLabel,
    ),
  );
}

class _MinorEmergencyContactSheet extends StatefulWidget {
  final String userPhoneNormalized;
  final EmergencyContactModel? initialContact;
  final String submitButtonLabel;

  const _MinorEmergencyContactSheet({
    required this.userPhoneNormalized,
    this.initialContact,
    required this.submitButtonLabel,
  });

  @override
  State<_MinorEmergencyContactSheet> createState() =>
      _MinorEmergencyContactSheetState();
}

class _MinorEmergencyContactSheetState
    extends State<_MinorEmergencyContactSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameCtrl;
  late final TextEditingController _phoneCtrl;
  late String _relationship;
  late bool _confirmed;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _nameCtrl =
        TextEditingController(text: widget.initialContact?.fullName ?? '');
    _phoneCtrl =
        TextEditingController(text: widget.initialContact?.phoneNumber ?? '');
    final initRel = widget.initialContact?.relationship ?? 'Parent';
    _relationship =
        AgeVerificationRules.emergencyRelationships.contains(initRel)
            ? initRel
            : 'Parent';
    _confirmed = widget.initialContact?.guardianConfirmed ?? false;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    super.dispose();
  }

  void _save() {
    setState(() => _errorText = null);
    if (!_formKey.currentState!.validate()) return;

    final rawPhone = _phoneCtrl.text.trim();
    final normPhone = AgeVerificationRules.normalizePhone(rawPhone);
    if (normPhone.isEmpty) {
      setState(() => _errorText = 'Please enter a valid phone number.');
      return;
    }
    if (widget.userPhoneNormalized.isNotEmpty &&
        normPhone == widget.userPhoneNormalized) {
      setState(() => _errorText =
          'Emergency contact phone number cannot match your own registered phone number.');
      return;
    }
    if (!_confirmed) {
      setState(() => _errorText =
          'Please confirm that your parent or legal guardian is aware of this account.');
      return;
    }

    Navigator.of(context).pop(
      EmergencyContactModel(
        fullName: _nameCtrl.text.trim(),
        relationship: _relationship,
        phoneNumber: rawPhone,
        phoneNormalized: normPhone,
        guardianConfirmed: true,
        addedAt: DateTime.now(),
      ),
    );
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
        child: Form(
          key: _formKey,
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
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: AppColors.seseGold.withValues(alpha: 0.16),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.family_restroom,
                      color: AppColors.seseGold,
                      size: 24,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Parent / Guardian & Emergency Contact',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Required for riders under 18 before verification can be submitted.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),

              if (_errorText != null) ...[
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.red.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(10),
                    border:
                        Border.all(color: Colors.red.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.error_outline,
                          color: Colors.red, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _errorText!,
                          style: const TextStyle(
                              color: Colors.red, fontSize: 12.5),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],

              TextFormField(
                controller: _nameCtrl,
                textCapitalization: TextCapitalization.words,
                decoration: InputDecoration(
                  labelText: 'Emergency Contact Full Name',
                  prefixIcon: const Icon(Icons.person_outline),
                  filled: true,
                  fillColor: cs.surfaceContainerHighest,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
                validator: (v) {
                  if (v == null || v.trim().length < 2) {
                    return 'Enter full name (at least 2 characters)';
                  }
                  return null;
                },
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
                items: AgeVerificationRules.emergencyRelationships
                    .map((r) => DropdownMenuItem(value: r, child: Text(r)))
                    .toList(),
                onChanged: (v) {
                  if (v != null) setState(() => _relationship = v);
                },
              ),
              const SizedBox(height: 12),

              TextFormField(
                controller: _phoneCtrl,
                keyboardType: TextInputType.phone,
                decoration: InputDecoration(
                  labelText: 'Emergency Contact Phone Number',
                  hintText: 'e.g. +234 801 234 5678',
                  prefixIcon: const Icon(Icons.phone_outlined),
                  filled: true,
                  fillColor: cs.surfaceContainerHighest,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
                validator: (v) {
                  final norm = AgeVerificationRules.normalizePhone(v ?? '');
                  if (norm.isEmpty) {
                    return 'Enter a valid phone number';
                  }
                  if (widget.userPhoneNormalized.isNotEmpty &&
                      norm == widget.userPhoneNormalized) {
                    return 'Cannot match your own phone number';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),

              CheckboxListTile(
                value: _confirmed,
                onChanged: (v) => setState(() => _confirmed = v ?? false),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                activeColor: AppColors.seseGold,
                checkColor: Colors.black,
                title: Text(
                  'I confirm my parent or legal guardian is aware of this account and can be contacted in an emergency.',
                  style: theme.textTheme.bodySmall,
                ),
              ),
              const SizedBox(height: 16),

              FilledButton(
                onPressed: _save,
                style: FilledButton.styleFrom(
                  backgroundColor: AppColors.seseGold,
                  foregroundColor: Colors.black,
                  padding: const EdgeInsets.symmetric(vertical: 15),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: Text(
                  widget.submitButtonLabel,
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 15),
                ),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => Navigator.of(context).pop(null),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
