import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../support/support_chat_screen.dart';
import '../../../widgets/verified_badge.dart';
import '../agent_onboarding/widgets/agent_floating_button.dart';
import '../agent_onboarding/presentation/agent_application_sheet.dart';
import '../agent_onboarding/presentation/agent_status_card_sheet.dart';

/// Shows the customer's personal details with strict post-approval field locks.
///
/// Before verification (`customerVerificationStatus != 'verified'`):
///   All editable fields can be changed freely.
///
/// After verification (`customerVerificationStatus == 'verified'`):
///   - First Name, Last Name, DOB, Residential Address, Org Name, ID details
///     are read-only (dimmed + 🔒 icon).
///   - A footer banner explains the lock and links to Support.
///   - Primary / Secondary Phone remain editable (triggers OTP flow, stubbed).
class ProfileDetailsScreen extends StatefulWidget {
  final AppUser user;

  /// If provided, the screen reads live Firestore data from this stream.
  /// Otherwise it initialises fields from [user] only.
  final Stream<DocumentSnapshot<Map<String, dynamic>>>? userStream;

  const ProfileDetailsScreen({
    super.key,
    required this.user,
    this.userStream,
  });

  @override
  State<ProfileDetailsScreen> createState() => _ProfileDetailsScreenState();
}

class _ProfileDetailsScreenState extends State<ProfileDetailsScreen> {
  // ── Controllers ──────────────────────────────────────────────────────────
  late final TextEditingController _firstName;
  late final TextEditingController _lastName;
  late final TextEditingController _email;
  late final TextEditingController _phone;
  late final TextEditingController _secondaryPhone;
  late final TextEditingController _dob;
  late final TextEditingController _address;
  late final TextEditingController _orgName;
  late final TextEditingController _sequentialId;

  // ── State ────────────────────────────────────────────────────────────────
  String _kycStatus = '';
  bool _saving = false;
  bool _isDirty = false;
  bool _hasInitialDataLoaded = false;

  bool get _isVerified => CustomerVerification.isVerified(_kycStatus);
  bool get _locksActive => _isVerified;

  @override
  void initState() {
    super.initState();
    final parts = widget.user.fullName.trim().split(RegExp(r'\s+'));
    _firstName = TextEditingController(
        text: parts.isEmpty ? '' : parts.first);
    _lastName = TextEditingController(
        text: parts.length < 2 ? '' : parts.sublist(1).join(' '));
    _email = TextEditingController(text: widget.user.email);
    _phone = TextEditingController(text: widget.user.phoneNumber);
    _secondaryPhone = TextEditingController();
    _dob = TextEditingController();
    _address = TextEditingController();
    _orgName = TextEditingController();
    _sequentialId = TextEditingController(
        text: widget.user.sequentialId.isNotEmpty
            ? widget.user.sequentialId
            : 'Pending ID');

    _firstName.addListener(_markDirty);
    _lastName.addListener(_markDirty);
    _phone.addListener(_markDirty);
    _secondaryPhone.addListener(_markDirty);
    _dob.addListener(_markDirty);
    _address.addListener(_markDirty);
    _orgName.addListener(_markDirty);
  }

  void _markDirty() {
    if (!_isDirty) {
      _isDirty = true;
    }
  }

  @override
  void dispose() {
    _firstName.dispose();
    _lastName.dispose();
    _email.dispose();
    _phone.dispose();
    _secondaryPhone.dispose();
    _dob.dispose();
    _address.dispose();
    _orgName.dispose();
    _sequentialId.dispose();
    super.dispose();
  }

  void _applyFirestoreData(Map<String, dynamic> data) {
    _kycStatus =
        (data[CustomerVerification.fieldStatus] ?? '').toString();

    final seq = (data['sequentialId'] ?? '').toString().trim();
    if (seq.isNotEmpty) {
      _sequentialId.text = seq;
    }

    if (!_hasInitialDataLoaded || !_isDirty) {
      final kyc = data[CustomerVerification.fieldKycData];
      final kycMap = kyc is Map ? Map<String, dynamic>.from(kyc) : <String, dynamic>{};

      if (kycMap.isNotEmpty) {
        if (!_locksActive || _firstName.text.isEmpty) {
          _firstName.text = (kycMap['firstName'] ?? _firstName.text).toString();
        }
        if (!_locksActive || _lastName.text.isEmpty) {
          _lastName.text = (kycMap['lastName'] ?? _lastName.text).toString();
        }
        _dob.text = (kycMap['dateOfBirth'] ?? _dob.text).toString();
        _address.text = (kycMap['residentialAddress'] ?? _address.text).toString();
        _orgName.text = (kycMap['orgName'] ?? _orgName.text).toString();
      }
      final incomingPhone = (data['phoneNumber'] ?? data['phone'] ?? data['primaryPhone'] ?? '').toString();
      if (incomingPhone.isNotEmpty || _phone.text.isEmpty) {
        _phone.text = incomingPhone.isNotEmpty ? incomingPhone : _phone.text;
      }
      final incomingSecPhone = (data['secondaryPhone'] ?? data['secondaryPhoneNumber'] ?? '').toString();
      if (incomingSecPhone.isNotEmpty || _secondaryPhone.text.isEmpty) {
        _secondaryPhone.text = incomingSecPhone;
      }
      _hasInitialDataLoaded = true;
    }
  }

  Future<void> _saveChanges() async {
    if (_saving) return;
    final rawPhone = _phone.text.trim();
    final secPhone = _secondaryPhone.text.trim();

    final phoneRegex = RegExp(r'^\+?[0-9\s\-]{7,16}$');
    if (rawPhone.isNotEmpty && !phoneRegex.hasMatch(rawPhone)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter a valid Primary Phone number (e.g. +234...)'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    if (secPhone.isNotEmpty && !phoneRegex.hasMatch(secPhone)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter a valid Secondary Phone number (e.g. +234...)'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final fullName = '${_firstName.text.trim()} ${_lastName.text.trim()}'.trim();

      final payload = <String, dynamic>{
        if (rawPhone.isNotEmpty) 'phoneNumber': rawPhone,
        if (!_locksActive) ...{
          if (fullName.isNotEmpty) 'fullName': fullName,
          'address': _address.text.trim(),
          'dateOfBirth': _dob.text.trim(),
          'orgName': _orgName.text.trim(),
          'kycData': {
            'firstName': _firstName.text.trim(),
            'lastName': _lastName.text.trim(),
            'fullName': fullName,
            'dateOfBirth': _dob.text.trim(),
            'residentialAddress': _address.text.trim(),
            'orgName': _orgName.text.trim(),
          },
        },
      };

      if (payload.isNotEmpty) {
        await FirebaseFunctions.instance
            .httpsCallable(
              'updateProfile',
              options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
            )
            .call<Map<String, dynamic>>(payload);
      }

      final docUpdates = <String, dynamic>{
        'secondaryPhone': secPhone,
        'updatedAt': FieldValue.serverTimestamp(),
      };
      if (rawPhone.isNotEmpty) {
        docUpdates['phoneNumber'] = rawPhone;
        docUpdates['phoneNumberE164'] = rawPhone;
        docUpdates['phone'] = rawPhone;
        docUpdates['primaryPhone'] = rawPhone;
      }
      if (widget.user.email.isNotEmpty) {
        docUpdates['email'] = widget.user.email;
      }

      await FirebaseFirestore.instance
          .collection('users')
          .doc(widget.user.uid)
          .set(docUpdates, SetOptions(merge: true));

      if (widget.user.role == UserRole.driver || widget.user.role == UserRole.both) {
        await FirebaseFirestore.instance
            .collection('drivers')
            .doc(widget.user.uid)
            .set(docUpdates, SetOptions(merge: true));
      }

      _isDirty = false;

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Profile details saved successfully.'),
          backgroundColor: Colors.green,
        ),
      );
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      final msg = e.code == 'already-exists'
          ? IdentifierAvailabilityResult.genericConflictMessage
          : (e.message?.isNotEmpty == true
              ? e.message!
              : 'Failed to save. Please try again.');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: Colors.red,
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Failed to save. Please try again.'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _onLockedFieldTap() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.lock_outline),
        title: const Text('Field Locked'),
        content: const Text(
          'This field is locked because your profile has been verified. '
          'To request a change, please contact Customer Support.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => SupportChatScreen(
                  user: widget.user,
                  userRole: 'customer',
                ),
              ));
            },
            child: const Text('Contact Support'),
          ),
        ],
      ),
    );
  }

  void _openAgentWorkflow() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StreamBuilder<AdminApplication?>(
        stream: AdminApplicationService().applicationStream(widget.user.uid),
        builder: (context, snap) {
          final app = snap.data;
          if (app == null) {
            return AgentApplicationSheet(
              user: widget.user,
              initialDob: _dob.text,
              initialAddress: _address.text,
            );
          }
          return AgentStatusCardSheet(
            application: app,
            onResubmit: () {
              showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                backgroundColor: Colors.transparent,
                builder: (_) => AgentApplicationSheet(
                  user: widget.user,
                  initialDob: _dob.text,
                  initialAddress: _address.text,
                ),
              );
            },
          );
        },
      ),
    );
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    if (widget.userStream == null) {
      return Scaffold(
        appBar: _appBar(),
        body: Stack(
          children: [
            _buildBody(),
            if (_isVerified)
              Positioned(
                bottom: 20,
                right: 16,
                child: StreamBuilder<AdminApplication?>(
                  stream: AdminApplicationService()
                      .applicationStream(widget.user.uid),
                  builder: (context, snap) {
                    final app = snap.data;
                    return AgentFloatingButton(
                      isPending: app?.isPending == true,
                      onTap: _openAgentWorkflow,
                    );
                  },
                ),
              ),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: _appBar(),
      body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: widget.userStream,
        builder: (context, snap) {
          if (snap.hasData) {
            final d = snap.data!.data();
            if (d != null) _applyFirestoreData(d);
          }
          return Stack(
            children: [
              _buildBody(),
              if (_isVerified)
                Positioned(
                  bottom: 20,
                  right: 16,
                  child: StreamBuilder<AdminApplication?>(
                    stream: AdminApplicationService()
                        .applicationStream(widget.user.uid),
                    builder: (context, snap) {
                      final app = snap.data;
                      return AgentFloatingButton(
                        isPending: app?.isPending == true,
                        onTap: _openAgentWorkflow,
                      );
                    },
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  AppBar _appBar() => AppBar(
        title: Row(
          children: [
            const Text('Profile Details'),
            const SizedBox(width: 8),
            VerifiedBadge(
              variant: VerifiedBadgeVariant.icon,
              show: _isVerified,
            ),
          ],
        ),
        actions: [
          if (_saving)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Center(
                  child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))),
            )
          else
            IconButton(
              icon: const Icon(Icons.save_outlined),
              tooltip: 'Save',
              onPressed: _saveChanges,
            ),
        ],
      );

  Widget _buildBody() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // ── Locked-field notice ──────────────────────────────────────────
        if (_locksActive)
          Container(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 16),
            decoration: BoxDecoration(
              color: Theme.of(context)
                  .colorScheme
                  .secondaryContainer
                  .withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              children: [
                Icon(Icons.lock_outline,
                    size: 18,
                    color: Theme.of(context).colorScheme.onSecondaryContainer),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Your profile details are verified and locked for security. '
                    'To update locked information, please contact Customer Support.',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context)
                          .colorScheme
                          .onSecondaryContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),

        // ── Account Identifiers ──────────────────────────────────────────
        _sectionHeader('Account Identifiers'),
        TextFormField(
          controller: _sequentialId,
          decoration: const InputDecoration(
            labelText: 'Customer ID',
            prefixIcon: Icon(Icons.tag),
            suffixIcon: Icon(Icons.lock_outline, size: 18),
            border: OutlineInputBorder(),
          ),
          readOnly: true,
          enabled: false,
        ),
        const SizedBox(height: 16),

        // ── Personal Info ────────────────────────────────────────────────
        _sectionHeader('Personal Information'),
        _lockedField(
          label: 'First Name',
          controller: _firstName,
          locked: _locksActive,
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Last Name',
          controller: _lastName,
          locked: _locksActive,
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Date of Birth',
          controller: _dob,
          locked: _locksActive,
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Residential Address',
          controller: _address,
          locked: _locksActive,
          maxLines: 2,
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Organisation / Company Name',
          controller: _orgName,
          locked: _locksActive,
        ),

        // ── Contact ──────────────────────────────────────────────────────
        _sectionHeader('Contact Details'),
        TextFormField(
          controller: _phone,
          keyboardType: TextInputType.phone,
          decoration: InputDecoration(
            labelText: 'Primary Phone',
            helperText: 'Changing phone requires OTP verification',
            filled: true,
            fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            errorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedErrorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        const SizedBox(height: 12),
        TextFormField(
          controller: _secondaryPhone,
          keyboardType: TextInputType.phone,
          decoration: InputDecoration(
            labelText: 'Secondary Phone (optional)',
            filled: true,
            fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            errorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedErrorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        const SizedBox(height: 12),
        // Email — always read-only (Firebase Auth source-of-truth)
        TextFormField(
          controller: _email,
          enabled: false,
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.85),
            fontWeight: FontWeight.w500,
          ),
          decoration: InputDecoration(
            labelText: 'Email Address',
            labelStyle: TextStyle(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
            suffixIcon: const Icon(Icons.lock_outline, size: 16),
            filled: true,
            fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            disabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            errorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
            focusedErrorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
          ),
        ),

        const SizedBox(height: 24),
        SizedBox(
          width: double.infinity,
          height: 48,
          child: FilledButton.icon(
            icon: _saving
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.save_outlined),
            label: Text(_saving ? 'Saving...' : 'Save Profile Details'),
            onPressed: _saving ? null : _saveChanges,
          ),
        ),

        // ── Footer ───────────────────────────────────────────────────────
        if (_locksActive) ...[
          const SizedBox(height: 24),
          OutlinedButton.icon(
            icon: const Icon(Icons.headset_mic_outlined),
            label: const Text('Contact Support to Request Profile Update'),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) =>
                  SupportChatScreen(user: widget.user, userRole: 'customer'),
            )),
          ),
        ],
        const SizedBox(height: 16),
      ],
    );
  }

  Widget _sectionHeader(String title) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Text(
        title,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.bold,
              color: Theme.of(context).colorScheme.primary,
            ),
      ),
    );
  }

  /// A form field that becomes read-only with a lock icon when [locked].
  /// Tapping a locked field triggers the "contact support" modal.
  Widget _lockedField({
    required String label,
    required TextEditingController controller,
    required bool locked,
    int maxLines = 1,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return GestureDetector(
      onTap: locked ? _onLockedFieldTap : null,
      child: AbsorbPointer(
        absorbing: locked,
        child: TextField(
          controller: controller,
          enabled: !locked,
          maxLines: maxLines,
          style: TextStyle(
            color: locked ? cs.onSurface.withValues(alpha: 0.85) : cs.onSurface,
            fontWeight: FontWeight.w500,
          ),
          decoration: InputDecoration(
            labelText: label,
            labelStyle: TextStyle(
              color: cs.primary,
              fontWeight: FontWeight.w600,
            ),
            filled: true,
            fillColor: cs.surfaceContainerHighest,
            suffixIcon: locked
                ? Icon(Icons.lock_outline, size: 16, color: cs.onSurfaceVariant)
                : null,
          ),
        ),
      ),
    );
  }
}
