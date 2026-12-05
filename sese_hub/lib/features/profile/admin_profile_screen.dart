import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:sese_core/sese_core.dart';

/// Complete Admin / Staff Profile screen for `sese_hub`.
///
/// Merges live data from `hub_staff/{email}` (staff role, sequential Staff ID,
/// access scopes) and `users/{uid}` (canonical personal details, referral code,
/// photoUrl) so admins who use both `sese_hub` and `sese_ride` have one unified
/// profile aligned with the canonical schema.
class AdminProfileScreen extends StatefulWidget {
  final AppUser user;
  final String consoleTitle;
  final VoidCallback? onOpenSettings;

  const AdminProfileScreen({
    super.key,
    required this.user,
    required this.consoleTitle,
    this.onOpenSettings,
  });

  @override
  State<AdminProfileScreen> createState() => _AdminProfileScreenState();
}

class _AdminProfileScreenState extends State<AdminProfileScreen> {
  late final TextEditingController _firstName;
  late final TextEditingController _middleName;
  late final TextEditingController _lastName;
  late final TextEditingController _dob;
  late final TextEditingController _address;
  late final TextEditingController _phone;
  late final TextEditingController _secondaryPhone;

  DateTime? _selectedDob;
  String _initialSavedPhoneNormalized = '';
  String _photoUrl = '';
  String _staffSeqId = '';
  String _staffRole = '';
  String _referralCode = '';

  bool _hasLoadedUser = false;
  bool _isDirty = false;
  bool _suppressDirty = false;
  bool _saving = false;
  bool _uploadingPhoto = false;

  String get _email =>
      (FirebaseAuth.instance.currentUser?.email ?? widget.user.email).trim();

  @override
  void initState() {
    super.initState();
    final parts = widget.user.fullName
        .trim()
        .split(RegExp(r'\s+'))
        .where((p) => p.isNotEmpty)
        .toList();
    _firstName = TextEditingController(text: parts.isEmpty ? '' : parts.first);
    _middleName = TextEditingController(
      text: parts.length >= 3 ? parts.sublist(1, parts.length - 1).join(' ') : '',
    );
    _lastName = TextEditingController(text: parts.length >= 2 ? parts.last : '');
    _dob = TextEditingController();
    _address = TextEditingController();
    _phone = TextEditingController(text: widget.user.phoneNumber);
    _secondaryPhone = TextEditingController();
    _photoUrl = widget.user.photoUrl;
    _staffSeqId = widget.user.sequentialId;
    _initialSavedPhoneNormalized = _normalizePhone(widget.user.phoneNumber);

    for (final c in [
      _firstName,
      _middleName,
      _lastName,
      _dob,
      _address,
      _phone,
      _secondaryPhone,
    ]) {
      c.addListener(_markDirty);
    }
  }

  void _markDirty() {
    if (_suppressDirty) return;
    if (!_isDirty) _isDirty = true;
  }

  @override
  void dispose() {
    _firstName.dispose();
    _middleName.dispose();
    _lastName.dispose();
    _dob.dispose();
    _address.dispose();
    _phone.dispose();
    _secondaryPhone.dispose();
    super.dispose();
  }

  static String _normalizePhone(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    return SesePhoneSanitizer.normalize(trimmed, defaultIsoCode: 'NG');
  }

  static DateTime? _parseDobSafe(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final iso = DateTime.tryParse(trimmed);
    if (iso != null && iso.year >= 1900 && iso.year <= 2100) {
      return DateTime(iso.year, iso.month, iso.day);
    }
    final dmy =
        RegExp(r'^(\d{1,2})[/\-](\d{1,2})[/\-](\d{4})$').firstMatch(trimmed);
    if (dmy != null) {
      final d = int.tryParse(dmy.group(1)!);
      final m = int.tryParse(dmy.group(2)!);
      final y = int.tryParse(dmy.group(3)!);
      if (d != null && m != null && y != null && m >= 1 && m <= 12 && d >= 1 && d <= 31) {
        return DateTime(y, m, d);
      }
    }
    final digits = trimmed.replaceAll(RegExp(r'\D'), '');
    if (digits.length == 8) {
      final d = int.tryParse(digits.substring(0, 2)) ?? 0;
      final m = int.tryParse(digits.substring(2, 4)) ?? 0;
      final y = int.tryParse(digits.substring(4, 8)) ?? 0;
      if (y >= 1900 && y <= 2100 && m >= 1 && m <= 12 && d >= 1 && d <= 31) {
        return DateTime(y, m, d);
      }
    }
    return null;
  }

  static String _formatDobDisplay(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year.toString().padLeft(4, '0')}';

  static String _formatDobIso(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  void _applyMergedData(
    Map<String, dynamic>? userData,
    Map<String, dynamic>? staffData,
  ) {
    final u = userData ?? const <String, dynamic>{};
    final s = staffData ?? const <String, dynamic>{};

    final seq = (s['sequentialId'] ?? u['sequentialId'] ?? '').toString().trim();
    if (seq.isNotEmpty) _staffSeqId = seq;

    final role = (s['role'] ?? u['role'] ?? '').toString().trim();
    if (role.isNotEmpty) _staffRole = role;

    // Every SeSe member (Customer SC..., Driver SD..., Hub Staff SH...) uses
    // their Member ID (sequentialId) as their Referral Code.
    final ref = (u['referralCode'] ??
            u['referralId'] ??
            s['referralCode'] ??
            _staffSeqId)
        .toString()
        .trim();
    if (ref.isNotEmpty) _referralCode = ref;

    final incomingPhoto = (u['photoUrl'] ??
            u['photoURL'] ??
            s['photoUrl'] ??
            s['photoURL'] ??
            '')
        .toString()
        .trim();
    if (incomingPhoto.isNotEmpty && !_uploadingPhoto) {
      _photoUrl = incomingPhoto;
    }

    if (!_hasLoadedUser || !_isDirty) {
      _suppressDirty = true;
      try {
        final kyc = u['kycData'] is Map
            ? Map<String, dynamic>.from(u['kycData'] as Map)
            : const <String, dynamic>{};

        final fn = (u['firstName'] ?? kyc['firstName'] ?? '').toString().trim();
        final mn =
            (u['middleName'] ?? kyc['middleName'] ?? '').toString().trim();
        final ln = (u['lastName'] ?? kyc['lastName'] ?? '').toString().trim();
        if (fn.isNotEmpty) _firstName.text = fn;
        if (mn.isNotEmpty || !_hasLoadedUser) _middleName.text = mn;
        if (ln.isNotEmpty) _lastName.text = ln;

        final rawDob = (u['dateOfBirth'] ?? kyc['dateOfBirth'] ?? u['dob'] ?? '')
            .toString()
            .trim();
        final parsedDob = _parseDobSafe(rawDob);
        if (parsedDob != null) {
          _selectedDob = parsedDob;
          _dob.text = _formatDobDisplay(parsedDob);
        } else if (rawDob.isNotEmpty) {
          _dob.text = rawDob;
        }

        final addr = (u['residentialAddress'] ??
                kyc['residentialAddress'] ??
                u['address'] ??
                '')
            .toString()
            .trim();
        if (addr.isNotEmpty || !_hasLoadedUser) _address.text = addr;

        final ph = (u['phoneNumber'] ?? u['phone'] ?? s['phoneNumber'] ?? '')
            .toString()
            .trim();
        if (ph.isNotEmpty) {
          _phone.text = ph;
          _initialSavedPhoneNormalized = _normalizePhone(ph);
        }

        final secPh =
            (u['secondaryPhoneNumber'] ?? u['secondaryPhone'] ?? '')
                .toString()
                .trim();
        if (secPh.isNotEmpty || !_hasLoadedUser) _secondaryPhone.text = secPh;

        _hasLoadedUser = true;
      } finally {
        _suppressDirty = false;
      }
    }
  }

  Future<void> _pickDateOfBirth() async {
    final now = DateTime.now();
    final firstDate = DateTime(1920, 1, 1);
    final lastDate = DateTime(now.year - 18, now.month, now.day);
    DateTime initialDate =
        _selectedDob ?? _parseDobSafe(_dob.text) ?? DateTime(1995, 1, 1);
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

  Future<void> _pickAndUploadPhoto() async {
    if (_uploadingPhoto) return;
    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'Update Profile Photo',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt_outlined),
              title: const Text('Take a photo'),
              onTap: () => Navigator.of(ctx).pop(ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Choose from gallery'),
              onTap: () => Navigator.of(ctx).pop(ImageSource.gallery),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;

    final picker = ImagePicker();
    final picked = await picker.pickImage(
      source: source,
      maxWidth: 1024,
      imageQuality: 85,
    );
    if (picked == null || !mounted) return;

    setState(() => _uploadingPhoto = true);
    try {
      final uid = widget.user.uid;
      final ref = FirebaseStorage.instance
          .ref()
          .child('profile_photos/$uid/avatar.jpg');

      if (kIsWeb) {
        final bytes = await picked.readAsBytes();
        await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
      } else {
        await ref.putFile(
          File(picked.path),
          SettableMetadata(contentType: 'image/jpeg'),
        );
      }

      final url = await ref.getDownloadURL();
      final db = FirebaseFirestore.instance;

      await db.collection('users').doc(uid).set({
        'photoUrl': url,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      await PublicProfileAvatarService.instance.syncOwnPublicProfile(
        uid: uid,
        photoUrl: url,
        fullName: _computedFullName,
      );

      // Sync to hub_staff/{email} when owner permissions permit.
      if (_email.isNotEmpty) {
        try {
          await db.collection('hub_staff').doc(_email.toLowerCase()).set({
            'photoUrl': url,
            'updatedAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true));
        } catch (_) {}
      }

      try {
        await FirebaseAuth.instance.currentUser?.updatePhotoURL(url);
      } catch (_) {}

      if (!mounted) return;
      setState(() => _photoUrl = url);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Profile photo updated.'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      debugPrint('AdminProfileScreen._pickAndUploadPhoto error: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not upload photo. Please try again.'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _uploadingPhoto = false);
    }
  }

  String get _computedFullName => [
        _firstName.text.trim(),
        _middleName.text.trim(),
        _lastName.text.trim(),
      ].where((s) => s.isNotEmpty).join(' ');

  Future<void> _saveProfile() async {
    if (_saving) return;
    final firstName = _firstName.text.trim();
    final middleName = _middleName.text.trim();
    final lastName = _lastName.text.trim();
    final fullName = _computedFullName;
    final rawPhone = _phone.text.trim();
    final secPhone = _secondaryPhone.text.trim();
    final address = _address.text.trim();

    if (firstName.isEmpty || lastName.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('First Name and Last Name are required.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final phoneRegex = RegExp(r'^\+?[0-9\s\-]{7,16}$');
    if (rawPhone.isNotEmpty && !phoneRegex.hasMatch(rawPhone)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a valid Primary Phone number.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }
    if (secPhone.isNotEmpty && !phoneRegex.hasMatch(secPhone)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a valid Secondary Phone number.'),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    final parsedDob = _selectedDob ?? _parseDobSafe(_dob.text);
    final isoDob = parsedDob != null ? _formatDobIso(parsedDob) : '';
    final normalizedPhone = _normalizePhone(rawPhone);
    final phoneChanged = normalizedPhone.isNotEmpty &&
        normalizedPhone != _initialSavedPhoneNormalized;

    setState(() => _saving = true);
    try {
      final payload = <String, dynamic>{
        'firstName': firstName,
        'middleName': middleName,
        'lastName': lastName,
        'fullName': fullName,
        'residentialAddress': address,
        'secondaryPhoneNumber': secPhone,
        if (isoDob.isNotEmpty) 'dateOfBirth': isoDob,
        if (phoneChanged) 'phoneNumber': normalizedPhone,
      };

      await FirebaseFunctions.instance
          .httpsCallable(
            'updateProfile',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
          )
          .call<Map<String, dynamic>>(payload);

      await PublicProfileAvatarService.instance.syncOwnPublicProfile(
        uid: widget.user.uid,
        fullName: fullName,
        photoUrl: _photoUrl,
      );

      if (phoneChanged) {
        _initialSavedPhoneNormalized = normalizedPhone;
      }
      _isDirty = false;

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Admin profile saved successfully.'),
          backgroundColor: Colors.green,
        ),
      );
    } on FirebaseFunctionsException catch (e) {
      debugPrint('AdminProfileScreen._saveProfile callable error: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            e.message?.isNotEmpty == true
                ? e.message!
                : 'Could not save profile (${e.code}).',
          ),
          backgroundColor: Colors.red,
        ),
      );
    } catch (e) {
      debugPrint('AdminProfileScreen._saveProfile error: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Failed to save profile. Please check your connection.'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _copyValue(String label, String value) async {
    if (value.isEmpty || value == '—') return;
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('$label copied: $value'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final db = FirebaseFirestore.instance;
    final userStream =
        db.collection('users').doc(widget.user.uid).snapshots();
    final staffStream = _email.isNotEmpty
        ? db.collection('hub_staff').doc(_email.toLowerCase()).snapshots()
        : const Stream<DocumentSnapshot<Map<String, dynamic>>>.empty();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Admin Profile'),
        actions: [
          if (widget.onOpenSettings != null)
            IconButton(
              key: const Key('admin_profile_settings_btn'),
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'App Settings',
              onPressed: widget.onOpenSettings,
            ),
          if (_saving)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Center(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            )
          else
            IconButton(
              key: const Key('admin_profile_save_icon'),
              icon: const Icon(Icons.save_outlined),
              tooltip: 'Save Profile',
              onPressed: _saveProfile,
            ),
        ],
      ),
      body: StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
        stream: userStream,
        builder: (context, userSnap) {
          return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
            stream: staffStream,
            builder: (context, staffSnap) {
              _applyMergedData(userSnap.data?.data(), staffSnap.data?.data());
              return _buildBody(context);
            },
          );
        },
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final displayName = _computedFullName.isNotEmpty
        ? _computedFullName
        : widget.user.fullName;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // ── Profile Avatar Header ─────────────────────────────────────────
        Center(
          child: Column(
            children: [
              GestureDetector(
                key: const Key('admin_profile_photo_tap'),
                onTap: _pickAndUploadPhoto,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    UserAvatar(
                      displayName: displayName,
                      photoUrl: _photoUrl,
                      radius: 46,
                    ),
                    Positioned(
                      right: -2,
                      bottom: -2,
                      child: Container(
                        padding: const EdgeInsets.all(7),
                        decoration: BoxDecoration(
                          color: AppColors.seseGold,
                          shape: BoxShape.circle,
                          border: Border.all(color: scheme.surface, width: 2.5),
                        ),
                        child: _uploadingPhoto
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.black,
                                ),
                              )
                            : const Icon(
                                Icons.camera_alt_rounded,
                                size: 16,
                                color: Colors.black,
                              ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Text(
                displayName,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                _staffRole.isNotEmpty
                    ? '$_staffRole • ${widget.consoleTitle}'
                    : widget.consoleTitle,
                style: TextStyle(
                  fontSize: 12.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),

        // ── Staff & Account Identifiers ───────────────────────────────────
        _sectionHeader(context, 'Staff & Account Identifiers'),
        Card(
          child: Column(
            children: [
              _copyableRow(
                icon: Icons.badge_outlined,
                label: 'Staff / Member ID',
                value: _staffSeqId.isNotEmpty ? _staffSeqId : 'Not assigned',
                canCopy: _staffSeqId.isNotEmpty,
              ),
              const Divider(height: 1),
              _copyableRow(
                icon: Icons.fingerprint,
                label: 'User UID',
                value: widget.user.uid,
                canCopy: true,
              ),
              const Divider(height: 1),
              _copyableRow(
                icon: Icons.card_giftcard_outlined,
                label: 'Referral Code (Member ID)',
                value: (_referralCode.isNotEmpty ? _referralCode : _staffSeqId)
                        .isNotEmpty
                    ? (_referralCode.isNotEmpty ? _referralCode : _staffSeqId)
                    : 'Not assigned',
                canCopy: _referralCode.isNotEmpty || _staffSeqId.isNotEmpty,
              ),
              const Divider(height: 1),
              _copyableRow(
                icon: Icons.admin_panel_settings_outlined,
                label: 'Role & Access Level',
                value: _staffRole.isNotEmpty
                    ? '$_staffRole (${widget.consoleTitle})'
                    : widget.consoleTitle,
                canCopy: false,
              ),
              const Divider(height: 1),
              _copyableRow(
                icon: Icons.email_outlined,
                label: 'Email Address',
                value: _email.isNotEmpty ? _email : '—',
                canCopy: _email.isNotEmpty,
                locked: true,
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),

        // ── Personal Information (Canonical Schema) ───────────────────────
        _sectionHeader(context, 'Personal Information'),
        _textField(label: 'First Name', controller: _firstName),
        const SizedBox(height: 12),
        _textField(label: 'Middle Name (optional)', controller: _middleName),
        const SizedBox(height: 12),
        _textField(label: 'Last Name', controller: _lastName),
        const SizedBox(height: 12),
        TextFormField(
          key: const Key('admin_profile_dob_field'),
          controller: _dob,
          readOnly: true,
          onTap: _pickDateOfBirth,
          decoration: InputDecoration(
            labelText: 'Date of Birth',
            hintText: 'Tap to select date of birth',
            suffixIcon: Icon(
              Icons.calendar_today_rounded,
              size: 18,
              color: scheme.primary,
            ),
            filled: true,
            fillColor: scheme.surfaceContainerHighest,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        const SizedBox(height: 12),
        _textField(
          label: 'Residential Address',
          controller: _address,
          maxLines: 2,
        ),
        const SizedBox(height: 20),

        // ── Contact Details ───────────────────────────────────────────────
        _sectionHeader(context, 'Contact Details'),
        _textField(
          label: 'Primary Phone',
          controller: _phone,
          keyboardType: TextInputType.phone,
        ),
        const SizedBox(height: 12),
        _textField(
          label: 'Secondary Phone (optional)',
          controller: _secondaryPhone,
          keyboardType: TextInputType.phone,
        ),
        const SizedBox(height: 24),

        SizedBox(
          width: double.infinity,
          height: 48,
          child: FilledButton.icon(
            key: const Key('admin_profile_save_button'),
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
            label: Text(_saving ? 'Saving...' : 'Save Admin Profile'),
            onPressed: _saving ? null : _saveProfile,
          ),
        ),
        const SizedBox(height: 20),
      ],
    );
  }

  Widget _sectionHeader(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Text(
        title,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.bold,
              color: Theme.of(context).colorScheme.primary,
            ),
      ),
    );
  }

  Widget _copyableRow({
    required IconData icon,
    required String label,
    required String value,
    required bool canCopy,
    bool locked = false,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return ListTile(
      dense: true,
      leading: Icon(icon, color: AppColors.seseGold, size: 20),
      title: Text(
        label,
        style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
      ),
      subtitle: Text(
        value,
        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (locked)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Icon(Icons.lock_outline,
                  size: 16, color: scheme.onSurfaceVariant),
            ),
          if (canCopy)
            IconButton(
              icon: const Icon(Icons.copy_rounded, size: 18),
              tooltip: 'Copy $label',
              onPressed: () => _copyValue(label, value),
            ),
        ],
      ),
    );
  }

  Widget _textField({
    required String label,
    required TextEditingController controller,
    TextInputType? keyboardType,
    int maxLines = 1,
  }) {
    final scheme = Theme.of(context).colorScheme;
    return TextFormField(
      controller: controller,
      keyboardType: keyboardType,
      maxLines: maxLines,
      decoration: InputDecoration(
        labelText: label,
        filled: true,
        fillColor: scheme.surfaceContainerHighest,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }
}
