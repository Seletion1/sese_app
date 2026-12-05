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
  late final TextEditingController _middleName;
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
  bool _suppressDirty = false;
  bool _hasInitialDataLoaded = false;
  DateTime? _selectedDob;
  String _initialSavedPhoneNormalized = '';

  bool get _isVerified => CustomerVerification.isVerified(_kycStatus);
  bool get _locksActive => _isVerified;

  static DateTime? _parseDobSafe(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    // 1. ISO-8601 (e.g. 1998-12-31 or 1998-12-31T00:00:00.000Z)
    final iso = DateTime.tryParse(trimmed);
    if (iso != null && iso.year >= 1900 && iso.year <= 2100) {
      return DateTime(iso.year, iso.month, iso.day);
    }
    // 2. Slash or dash DD/MM/YYYY or DD-MM-YYYY
    final dmyMatch = RegExp(r'^(\d{1,2})[/\-](\d{1,2})[/\-](\d{4})$').firstMatch(trimmed);
    if (dmyMatch != null) {
      final d = int.tryParse(dmyMatch.group(1)!);
      final m = int.tryParse(dmyMatch.group(2)!);
      final y = int.tryParse(dmyMatch.group(3)!);
      if (d != null && m != null && y != null && m >= 1 && m <= 12 && d >= 1 && d <= 31) {
        return DateTime(y, m, d);
      }
    }
    // 3. Legacy raw 8-digit string (DDMMYYYY like 31121998, or YYYYMMDD like 19981231)
    final digits = trimmed.replaceAll(RegExp(r'\D'), '');
    if (digits.length == 8) {
      final first4 = int.tryParse(digits.substring(0, 4)) ?? 0;
      if (first4 >= 1900 && first4 <= 2100) {
        final m = int.tryParse(digits.substring(4, 6)) ?? 0;
        final d = int.tryParse(digits.substring(6, 8)) ?? 0;
        if (m >= 1 && m <= 12 && d >= 1 && d <= 31) {
          return DateTime(first4, m, d);
        }
      } else {
        final d = int.tryParse(digits.substring(0, 2)) ?? 0;
        final m = int.tryParse(digits.substring(2, 4)) ?? 0;
        final y = int.tryParse(digits.substring(4, 8)) ?? 0;
        if (y >= 1900 && y <= 2100 && m >= 1 && m <= 12 && d >= 1 && d <= 31) {
          return DateTime(y, m, d);
        }
      }
    }
    return null;
  }

  static String _formatDobDisplay(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year.toString().padLeft(4, '0')}';

  static String _formatDobIso(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  static String _normalizePhone(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    return SesePhoneSanitizer.normalize(trimmed, defaultIsoCode: 'NG');
  }

  Future<void> _pickDateOfBirth() async {
    final now = DateTime.now();
    final firstDate = DateTime(1920, 1, 1);
    final lastDate = DateTime(now.year - 18, now.month, now.day);
    final existing = _selectedDob ?? _parseDobSafe(_dob.text);
    DateTime initialDate = existing ?? DateTime(1995, 1, 1);
    if (initialDate.isBefore(firstDate)) initialDate = firstDate;
    if (initialDate.isAfter(lastDate)) initialDate = lastDate;

    final picked = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: firstDate,
      lastDate: lastDate,
      helpText: 'Select Date of Birth',
      builder: (ctx, child) {
        final baseTheme = Theme.of(ctx);
        final isDark = baseTheme.brightness == Brightness.dark;
        return Theme(
          data: baseTheme.copyWith(
            colorScheme: baseTheme.colorScheme.copyWith(
              primary: AppColors.seseGold,
              onPrimary: Colors.black,
              surface: isDark ? const Color(0xFF1E1E24) : Colors.white,
            ),
          ),
          child: child!,
        );
      },
    );

    if (picked != null && mounted) {
      setState(() {
        _selectedDob = DateTime(picked.year, picked.month, picked.day);
        _dob.text = _formatDobDisplay(_selectedDob!);
        _isDirty = true;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    final parts = widget.user.fullName.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    _firstName = TextEditingController(
        text: parts.isEmpty ? '' : parts.first);
    _middleName = TextEditingController(
        text: parts.length >= 3 ? parts.sublist(1, parts.length - 1).join(' ') : '');
    _lastName = TextEditingController(
        text: parts.length >= 2 ? parts.last : '');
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
    _initialSavedPhoneNormalized = _normalizePhone(widget.user.phoneNumber);

    _firstName.addListener(_markDirty);
    _middleName.addListener(_markDirty);
    _lastName.addListener(_markDirty);
    _phone.addListener(_markDirty);
    _secondaryPhone.addListener(_markDirty);
    _dob.addListener(_markDirty);
    _address.addListener(_markDirty);
    _orgName.addListener(_markDirty);
  }

  void _markDirty() {
    if (_suppressDirty) return;
    if (!_isDirty) {
      _isDirty = true;
    }
  }

  @override
  void dispose() {
    _firstName.dispose();
    _middleName.dispose();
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
      _suppressDirty = true;
      try {
        final kyc = data[CustomerVerification.fieldKycData];
        final kycMap =
            kyc is Map ? Map<String, dynamic>.from(kyc) : <String, dynamic>{};

        if (!_locksActive || _firstName.text.isEmpty) {
          final incomingFirst =
              (data['firstName'] ?? kycMap['firstName'] ?? _firstName.text)
                  .toString();
          if (incomingFirst.isNotEmpty) _firstName.text = incomingFirst;
        }
        if (!_locksActive || _middleName.text.isEmpty) {
          final incomingMiddle =
              (data['middleName'] ?? kycMap['middleName'] ?? _middleName.text)
                  .toString();
          _middleName.text = incomingMiddle;
        }
        if (!_locksActive || _lastName.text.isEmpty) {
          final incomingLast =
              (data['lastName'] ?? kycMap['lastName'] ?? _lastName.text)
                  .toString();
          if (incomingLast.isNotEmpty) _lastName.text = incomingLast;
        }

        final rawDob = (kycMap['dateOfBirth'] ??
                data['dateOfBirth'] ??
                data['dob'] ??
                _dob.text)
            .toString()
            .trim();
        final parsedDob = _parseDobSafe(rawDob);
        if (parsedDob != null) {
          _selectedDob = parsedDob;
          _dob.text = _formatDobDisplay(parsedDob);
        } else if (rawDob.isNotEmpty) {
          _dob.text = rawDob;
        }

        final rawAddress = (kycMap['residentialAddress'] ??
                data['residentialAddress'] ??
                data['address'] ??
                _address.text)
            .toString();
        if (rawAddress.isNotEmpty || _address.text.isEmpty) {
          _address.text = rawAddress;
        }

        final rawOrg = (kycMap['orgName'] ??
                data['orgName'] ??
                data['companyName'] ??
                _orgName.text)
            .toString();
        if (rawOrg.isNotEmpty || _orgName.text.isEmpty) {
          _orgName.text = rawOrg;
        }

        final incomingPhone = (data['phoneNumber'] ??
                data['phone'] ??
                data['primaryPhone'] ??
                '')
            .toString()
            .trim();
        if (incomingPhone.isNotEmpty) {
          _phone.text = incomingPhone;
          _initialSavedPhoneNormalized = _normalizePhone(incomingPhone);
        }
        final incomingSecPhone = (data['secondaryPhoneNumber'] ??
                data['secondaryPhone'] ??
                '')
            .toString();
        if (incomingSecPhone.isNotEmpty || _secondaryPhone.text.isEmpty) {
          _secondaryPhone.text = incomingSecPhone;
        }
        _hasInitialDataLoaded = true;
      } finally {
        _suppressDirty = false;
      }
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

    // Standardize DOB into YYYY-MM-DD so legacy strings (e.g. 31121998) or
    // display strings (31/12/1998) never trigger backend/date parsing errors.
    final parsedDob = _selectedDob ?? _parseDobSafe(_dob.text);
    final standardizedDob =
        parsedDob != null ? _formatDobIso(parsedDob) : _dob.text.trim();

    final normalizedPhone = _normalizePhone(rawPhone);
    final phoneChanged = normalizedPhone.isNotEmpty &&
        normalizedPhone != _initialSavedPhoneNormalized;

    setState(() => _saving = true);
    try {
      final firstName = _firstName.text.trim();
      final middleName = _middleName.text.trim();
      final lastName = _lastName.text.trim();
      final fullName = [firstName, middleName, lastName]
          .where((s) => s.isNotEmpty)
          .join(' ');
      final address = _address.text.trim();
      final orgName = _orgName.text.trim();

      // Build the callable payload. Verified users omit locked legal identity
      // fields (firstName, middleName, lastName, fullName) and unchanged Primary Phone so
      // saving additional profile details (DOB, address, org, secondaryPhoneNumber)
      // never trips identity locks or OTP/phone re-verification.
      final kycUpdates = <String, dynamic>{
        if (!_locksActive) ...{
          'firstName': firstName,
          'middleName': middleName,
          'lastName': lastName,
          if (fullName.isNotEmpty) 'fullName': fullName,
        },
        if (standardizedDob.isNotEmpty) 'dateOfBirth': standardizedDob,
        'residentialAddress': address,
        'orgName': orgName,
      };

      final payload = <String, dynamic>{
        if (phoneChanged) 'phoneNumber': normalizedPhone,
        'secondaryPhoneNumber': secPhone,
        if (!_locksActive) ...{
          'firstName': firstName,
          'middleName': middleName,
          'lastName': lastName,
          if (fullName.isNotEmpty) 'fullName': fullName,
        },
        'residentialAddress': address,
        if (standardizedDob.isNotEmpty) 'dateOfBirth': standardizedDob,
        'orgName': orgName,
        'kycData': kycUpdates,
      };

      await FirebaseFunctions.instance
          .httpsCallable(
            'updateProfile',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
          )
          .call<Map<String, dynamic>>(payload);

      // Persist secondaryPhoneNumber & safe metadata via merge without touching
      // server-managed unique-identifier fields (phoneNumber, phoneNumberE164,
      // phone, email) that Firestore Security Rules reserve for Admin SDK.
      await FirebaseFirestore.instance
          .collection('users')
          .doc(widget.user.uid)
          .set({
        'secondaryPhoneNumber': secPhone,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      if (phoneChanged) {
        _initialSavedPhoneNormalized = normalizedPhone;
      }
      if (parsedDob != null) {
        _selectedDob = parsedDob;
        _suppressDirty = true;
        _dob.text = _formatDobDisplay(parsedDob);
        _suppressDirty = false;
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
      debugPrint(
          'ProfileDetailsScreen._saveChanges callable error [${e.code}]: ${e.message}');
      if (!mounted) return;
      final msg = e.code == 'already-exists'
          ? IdentifierAvailabilityResult.genericConflictMessage
          : (e.message?.isNotEmpty == true
              ? e.message!
              : 'Could not save profile (${e.code}). Please try again.');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: Colors.red,
        ),
      );
    } on FirebaseException catch (e) {
      debugPrint(
          'ProfileDetailsScreen._saveChanges Firestore error [${e.code}]: ${e.message}');
      if (!mounted) return;
      final msg = e.code == 'permission-denied'
          ? 'Some fields are locked for verified accounts. Contact support for changes.'
          : (e.message?.isNotEmpty == true
              ? e.message!
              : 'Could not save profile (${e.code}). Please try again.');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(msg),
          backgroundColor: Colors.red,
        ),
      );
    } catch (e) {
      debugPrint('ProfileDetailsScreen._saveChanges unexpected error: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Failed to save profile details. Please check your connection and try again.'),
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
          label: 'Middle Name (optional)',
          controller: _middleName,
          locked: _locksActive,
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Last Name',
          controller: _lastName,
          locked: _locksActive,
        ),
        const SizedBox(height: 12),
        // Date of Birth — always opens a Calendar Date Picker (never text keyboard)
        TextFormField(
          key: const Key('profile_dob_field'),
          controller: _dob,
          readOnly: true,
          onTap: _pickDateOfBirth,
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurface,
            fontWeight: FontWeight.w500,
          ),
          decoration: InputDecoration(
            labelText: 'Date of Birth',
            hintText: 'Tap to select date of birth',
            labelStyle: TextStyle(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
            suffixIcon: Icon(
              Icons.calendar_today_rounded,
              size: 18,
              color: Theme.of(context).colorScheme.primary,
            ),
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
              borderSide: BorderSide(
                color: Theme.of(context).colorScheme.primary,
                width: 1.5,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Residential Address',
          controller: _address,
          locked: false,
          maxLines: 2,
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Organisation / Company Name',
          controller: _orgName,
          locked: false,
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
