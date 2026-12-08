import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_storage/firebase_storage.dart';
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
  late final TextEditingController _nin;
  late final TextEditingController _sequentialId;

  // ── State ────────────────────────────────────────────────────────────────
  static const int _photoCooldownDays = 180;

  String _kycStatus = '';
  String _photoUrl = '';
  String _pendingPhotoUrl = '';
  bool _isPendingPhotoReview = false;
  String _photoVerificationStatus = '';
  String _photoRejectionReason = '';
  DateTime? _lastPhotoApprovedAt;
  bool _isPendingProfileUpdate = false;
  Set<String> _pendingFieldKeys = const {};
  Map<String, bool> _lockedFields = const {};
  String _profileUpdateRejectionReason = '';
  String _rejectionReason = '';
  String _complianceNote = '';
  bool _uploadingPhoto = false;
  bool _saving = false;
  bool _isDirty = false;
  bool _suppressDirty = false;
  bool _hasInitialDataLoaded = false;
  DateTime? _selectedDob;
  String _initialSavedPhoneNormalized = '';
  String _initialSavedFirstName = '';
  String _initialSavedMiddleName = '';
  String _initialSavedLastName = '';
  String _initialSavedNin = '';

  bool get _isVerified => CustomerVerification.isVerified(_kycStatus);
  bool get _isRejected => _kycStatus.trim().toLowerCase() == 'rejected';
  bool get _locksActive => _isVerified;
  bool get _isPhotoCooldownActive {
    final approvedAt = _lastPhotoApprovedAt;
    if (approvedAt == null) return false;
    return DateTime.now().difference(approvedAt).inDays < _photoCooldownDays;
  }

  int get _photoCooldownDaysRemaining {
    final approvedAt = _lastPhotoApprovedAt;
    if (approvedAt == null) return 0;
    final nextDate = approvedAt.add(const Duration(days: _photoCooldownDays));
    final rem = nextDate.difference(DateTime.now()).inDays;
    return rem > 0 ? rem : 0;
  }

  DateTime? get _nextPhotoUpdateAvailableDate =>
      _lastPhotoApprovedAt?.add(const Duration(days: _photoCooldownDays));

  static DateTime? _parseTimestampSafe(dynamic v) {
    if (v is Timestamp) return v.toDate();
    if (v is DateTime) return v;
    if (v is String) return DateTime.tryParse(v);
    return null;
  }
  bool _isFieldApprovedLocked(String key) =>
      _locksActive && _lockedFields[key] == true;

  bool get _isFirstLocked =>
      (_locksActive && _initialSavedFirstName.isNotEmpty) ||
      _isFieldApprovedLocked('firstName');
  bool get _isMiddleLocked =>
      (_locksActive && _initialSavedMiddleName.isNotEmpty) ||
      _isFieldApprovedLocked('middleName');
  bool get _isLastLocked =>
      (_locksActive && _initialSavedLastName.isNotEmpty) ||
      _isFieldApprovedLocked('lastName');
  bool get _isNinLocked =>
      (_locksActive && _initialSavedNin.isNotEmpty) ||
      _isFieldApprovedLocked('nationalIdentificationNumber');
  bool get _isPhoneLocked =>
      (_locksActive && _initialSavedPhoneNormalized.isNotEmpty) ||
      _isFieldApprovedLocked('phoneNumber');

  bool _isFieldPending(List<String> keys) =>
      keys.any((k) => _pendingFieldKeys.contains(k));

  static String _pendingStr(Map<String, dynamic> pending, List<String> keys) {
    for (final k in keys) {
      final v = (pending[k] ?? '').toString().trim();
      if (v.isNotEmpty && v.toLowerCase() != 'null') return v;
    }
    return '';
  }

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
    _nin = TextEditingController();
    _photoUrl = widget.user.photoUrl.trim();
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
    _nin.addListener(_markDirty);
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
    _nin.dispose();
    _sequentialId.dispose();
    super.dispose();
  }

  void _applyFirestoreData(Map<String, dynamic> data) {
    _kycStatus =
        (data[CustomerVerification.fieldStatus] ??
                data['verificationStatus'] ??
                '')
            .toString();
    _rejectionReason =
        (data['kycRejectionReason'] ?? data['rejectionReason'] ?? '')
            .toString()
            .trim();
    _complianceNote = (data['complianceNote'] ?? '').toString().trim();

    final seq = (data['sequentialId'] ?? '').toString().trim();
    if (seq.isNotEmpty) {
      _sequentialId.text = seq;
    }

    final kyc = data[CustomerVerification.fieldKycData];
    final kycMap =
        kyc is Map ? Map<String, dynamic>.from(kyc) : <String, dynamic>{};

    final resolvedPhoto = (data['photoUrl'] ??
            data['photoURL'] ??
            data['selfieUrl'] ??
            kycMap['selfieUrl'] ??
            data['profileImageUrl'] ??
            data['avatarUrl'] ??
            widget.user.photoUrl ??
            '')
        .toString()
        .trim();
    if (resolvedPhoto.isNotEmpty || _photoUrl.isEmpty) {
      _photoUrl = resolvedPhoto;
    }

    _pendingPhotoUrl = (data['pendingPhotoUrl'] ?? '').toString().trim();
    _photoVerificationStatus =
        (data['photoVerificationStatus'] ?? '').toString().trim().toLowerCase();
    _isPendingPhotoReview = data['isPendingPhotoReview'] == true ||
        _photoVerificationStatus == 'pending_review' ||
        _pendingPhotoUrl.isNotEmpty;
    _photoRejectionReason =
        (data['photoRejectionReason'] ?? '').toString().trim();
    final rawPending = data['pendingProfileUpdates'] ?? data['pendingProfileChanges'];
    final pendingMap = rawPending is Map
        ? Map<String, dynamic>.from(rawPending)
        : <String, dynamic>{};
    _pendingFieldKeys = pendingMap.keys.map((e) => e.toString()).toSet();
    final rawLocked = data['lockedFields'];
    _lockedFields = rawLocked is Map
        ? rawLocked.map((k, v) => MapEntry(k.toString(), v == true))
        : const {};
    _isPendingProfileUpdate = data['isPendingProfileUpdate'] == true ||
        data['hasPendingProfileEdit'] == true ||
        pendingMap.isNotEmpty;
    _profileUpdateRejectionReason =
        (data['profileUpdateRejectionReason'] ?? '').toString().trim();
    _lastPhotoApprovedAt = _parseTimestampSafe(data['lastPhotoApprovedAt']) ??
        (_photoUrl.isNotEmpty && _isVerified
            ? _parseTimestampSafe(
                data['verificationReviewedAt'] ??
                    data['profileApprovedAt'] ??
                    data['reviewedAt'],
              )
            : null);

    if (!_hasInitialDataLoaded || !_isDirty) {
      _suppressDirty = true;
      try {
        final savedFirst =
            (data['firstName'] ?? kycMap['firstName'] ?? '').toString().trim();
        _initialSavedFirstName = savedFirst;
        final pendingFirst = _pendingStr(pendingMap, const ['firstName']);
        if (savedFirst.isNotEmpty) {
          _firstName.text = savedFirst;
        } else if (pendingFirst.isNotEmpty) {
          _firstName.text = pendingFirst;
        } else if (!_isFirstLocked && _firstName.text.isEmpty) {
          _firstName.text = '';
        }

        final savedMiddle = (data['middleName'] ?? kycMap['middleName'] ?? '')
            .toString()
            .trim();
        _initialSavedMiddleName = savedMiddle;
        final pendingMiddle = _pendingStr(pendingMap, const ['middleName']);
        if (savedMiddle.isNotEmpty) {
          _middleName.text = savedMiddle;
        } else if (pendingMiddle.isNotEmpty) {
          _middleName.text = pendingMiddle;
        }

        final savedLast =
            (data['lastName'] ?? kycMap['lastName'] ?? '').toString().trim();
        _initialSavedLastName = savedLast;
        final pendingLast = _pendingStr(pendingMap, const ['lastName']);
        if (savedLast.isNotEmpty) {
          _lastName.text = savedLast;
        } else if (pendingLast.isNotEmpty) {
          _lastName.text = pendingLast;
        }

        final kycIdType = (kycMap['idType'] ?? '').toString().toLowerCase();
        final kycNinFallback = kycIdType.contains('nin')
            ? (kycMap['idNumber'] ?? '').toString()
            : '';
        final savedNin = (data['nationalIdentificationNumber'] ??
                data['ninNumber'] ??
                kycMap['nationalIdentificationNumber'] ??
                kycNinFallback)
            .toString()
            .trim();
        _initialSavedNin = savedNin;
        final pendingNin = _pendingStr(
            pendingMap, const ['nationalIdentificationNumber', 'ninNumber']);
        if (savedNin.isNotEmpty) {
          _nin.text = savedNin;
        } else if (pendingNin.isNotEmpty) {
          _nin.text = pendingNin;
        } else if (_nin.text.isEmpty) {
          _nin.text = '';
        }

        final liveDob = (kycMap['dateOfBirth'] ??
                data['dateOfBirth'] ??
                data['dob'] ??
                '')
            .toString()
            .trim();
        final pendingDob = _pendingStr(pendingMap, const ['dateOfBirth', 'dob']);
        final rawDob = pendingDob.isNotEmpty
            ? pendingDob
            : (liveDob.isNotEmpty ? liveDob : _dob.text.trim());
        final parsedDob = _parseDobSafe(rawDob);
        if (parsedDob != null) {
          _selectedDob = parsedDob;
          _dob.text = _formatDobDisplay(parsedDob);
        } else if (rawDob.isNotEmpty) {
          _dob.text = rawDob;
        }

        final liveAddress = (kycMap['residentialAddress'] ??
                data['residentialAddress'] ??
                data['address'] ??
                '')
            .toString()
            .trim();
        final pendingAddress = _pendingStr(
            pendingMap, const ['residentialAddress', 'homeAddress', 'address']);
        if (pendingAddress.isNotEmpty) {
          _address.text = pendingAddress;
        } else if (liveAddress.isNotEmpty || _address.text.isEmpty) {
          _address.text = liveAddress;
        }

        final liveOrg = (kycMap['orgName'] ??
                data['orgName'] ??
                data['companyName'] ??
                '')
            .toString()
            .trim();
        final pendingOrg =
            _pendingStr(pendingMap, const ['orgName', 'companyName']);
        if (pendingOrg.isNotEmpty) {
          _orgName.text = pendingOrg;
        } else if (liveOrg.isNotEmpty || _orgName.text.isEmpty) {
          _orgName.text = liveOrg;
        }

        final incomingPhone = (data['phoneNumber'] ??
                data['phone'] ??
                data['primaryPhone'] ??
                '')
            .toString()
            .trim();
        final pendingPhone = _pendingStr(
            pendingMap, const ['phoneNumber', 'phone', 'primaryPhone']);
        if (incomingPhone.isNotEmpty) {
          _initialSavedPhoneNormalized = _normalizePhone(incomingPhone);
        }
        if (pendingPhone.isNotEmpty) {
          _phone.text = pendingPhone;
        } else if (incomingPhone.isNotEmpty) {
          _phone.text = incomingPhone;
        }

        final incomingSecPhone = (data['secondaryPhoneNumber'] ??
                data['secondaryPhone'] ??
                '')
            .toString()
            .trim();
        final pendingSecPhone = _pendingStr(
            pendingMap, const ['secondaryPhoneNumber', 'secondaryPhone']);
        if (pendingSecPhone.isNotEmpty) {
          _secondaryPhone.text = pendingSecPhone;
        } else if (incomingSecPhone.isNotEmpty || _secondaryPhone.text.isEmpty) {
          _secondaryPhone.text = incomingSecPhone;
        }
        _hasInitialDataLoaded = true;
      } finally {
        _suppressDirty = false;
      }
    }
  }

  Future<void> _uploadCustomerPhoto() async {
    if (_uploadingPhoto) return;

    if (_isPendingPhotoReview) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Your profile photo update is currently pending Hub approval.',
          ),
          backgroundColor: Colors.amber,
        ),
      );
      return;
    }

    if (_isPhotoCooldownActive) {
      final remainingDays = _photoCooldownDaysRemaining;
      final nextDate = _nextPhotoUpdateAvailableDate;
      final dateStr = nextDate != null
          ? '${nextDate.year}-${nextDate.month.toString().padLeft(2, '0')}-${nextDate.day.toString().padLeft(2, '0')}'
          : '';
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Row(
            children: [
              Icon(Icons.lock_clock, color: Colors.amber),
              SizedBox(width: 8),
              Text('6-Month Photo Limit'),
            ],
          ),
          content: Text(
            'Profile photos can only be changed once every 6 months after Hub approval.\n\n'
            'Next photo update available${dateStr.isNotEmpty ? ' on $dateStr' : ''} '
            '(in $remainingDays day${remainingDays == 1 ? '' : 's'}).',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.camera_alt_outlined,
                color: Theme.of(context).colorScheme.primary),
            const SizedBox(width: 8),
            Text(_photoUrl.isEmpty
                ? 'Add Profile Photo'
                : 'Change Profile Photo'),
          ],
        ),
        content: const Text(
          'Your new profile photo must be approved by SeseHub before it goes live.\n\n'
          'Once approved, you will not be able to change your profile picture again for 6 months (180 days).\n\n'
          'Do you want to proceed?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    final source = await showModalBottomSheet<ImageSource>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt_outlined),
              title: const Text('Take Selfie Photo'),
              onTap: () => Navigator.pop(ctx, ImageSource.camera),
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Choose from Gallery'),
              onTap: () => Navigator.pop(ctx, ImageSource.gallery),
            ),
          ],
        ),
      ),
    );
    if (source == null || !mounted) return;

    final perm = await MediaPermissionService.ensureFor(source);
    if (perm != MediaPermissionOutcome.granted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Camera/photo permission is required to upload your photo.'),
        ),
      );
      return;
    }

    final XFile? file = await ImageCompressionService.pickAndCompressImage(
      source: source,
      preferredCameraDevice: CameraDevice.front,
      targetScreen: 'profile_details',
      targetField: 'photoUrl',
      userId: widget.user.uid,
    );
    if (file == null || !mounted) return;

    setState(() => _uploadingPhoto = true);
    try {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final ref = FirebaseStorage.instance
          .ref('profile_photos/${widget.user.uid}/avatar_$stamp.jpg');
      final rawBytes = await file.readAsBytes();
      final bytes = await ImageCompressionService.compressBytes(rawBytes);
      await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
      final url = await ref.getDownloadURL();

      await FirebaseFunctions.instance
          .httpsCallable(
            'updateProfile',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
          )
          .call<Map<String, dynamic>>({
        'photoUrl': url,
      });

      if (!mounted) return;
      setState(() {
        _pendingPhotoUrl = url;
        _isPendingPhotoReview = true;
        _photoVerificationStatus = 'pending_review';
        _photoRejectionReason = '';
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Profile photo submitted for SeseHub approval! It will go live once reviewed.',
          ),
          backgroundColor: Colors.green,
        ),
      );
    } on FirebaseFunctionsException catch (e) {
      debugPrint('ProfileDetailsScreen._uploadCustomerPhoto callable error: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            e.message?.isNotEmpty == true
                ? e.message!
                : 'Could not submit profile photo (${e.code}).',
          ),
          backgroundColor: Colors.red,
        ),
      );
    } catch (e) {
      debugPrint('ProfileDetailsScreen._uploadCustomerPhoto error: $e');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not upload profile photo. Please try again.'),
          backgroundColor: Colors.red,
        ),
      );
    } finally {
      if (mounted) setState(() => _uploadingPhoto = false);
    }
  }

  Future<void> _saveChanges({bool resubmit = false}) async {
    if (_saving) return;
    final rawPhone = _phone.text.trim();
    final secPhone = _secondaryPhone.text.trim();
    final rawNin = _nin.text.trim();
    final ninDigits = rawNin.replaceAll(RegExp(r'\D'), '');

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
    if (!_isNinLocked && rawNin.isNotEmpty && ninDigits.length != 11) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('National Identification Number (NIN) must be 11 digits.'),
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

      final sendFirst = !_isFirstLocked && firstName.isNotEmpty;
      final sendMiddle = !_isMiddleLocked && (middleName.isNotEmpty || !_locksActive);
      final sendLast = !_isLastLocked && lastName.isNotEmpty;
      final sendNin = !_isNinLocked && ninDigits.isNotEmpty;

      // Build the callable payload. Verified users only send unlocked/missing fields
      // so saving additional profile details never trips identity locks.
      final kycUpdates = <String, dynamic>{
        if (sendFirst) 'firstName': firstName,
        if (sendMiddle) 'middleName': middleName,
        if (sendLast) 'lastName': lastName,
        if ((sendFirst || sendMiddle || sendLast) && fullName.isNotEmpty)
          'fullName': fullName,
        if (standardizedDob.isNotEmpty) 'dateOfBirth': standardizedDob,
        if (address.isNotEmpty || !_locksActive) 'residentialAddress': address,
        if (orgName.isNotEmpty || !_locksActive) 'orgName': orgName,
        if (sendNin) 'nationalIdentificationNumber': ninDigits,
      };

      final payload = <String, dynamic>{
        if (phoneChanged) 'phoneNumber': normalizedPhone,
        'secondaryPhoneNumber': secPhone,
        if (sendFirst) 'firstName': firstName,
        if (sendMiddle) 'middleName': middleName,
        if (sendLast) 'lastName': lastName,
        if ((sendFirst || sendMiddle || sendLast) && fullName.isNotEmpty)
          'fullName': fullName,
        'residentialAddress': address,
        if (standardizedDob.isNotEmpty) 'dateOfBirth': standardizedDob,
        'orgName': orgName,
        if (sendNin) 'nationalIdentificationNumber': ninDigits,
        if (resubmit) 'resubmit': true,
        'kycData': kycUpdates,
      };

      final callableRes = await FirebaseFunctions.instance
          .httpsCallable(
            'updateProfile',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
          )
          .call<Map<String, dynamic>>(payload);
      final wasStaged = callableRes.data['staged'] == true;

      if (!wasStaged) {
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

        try {
          await PublicProfileAvatarService.instance.syncOwnPublicProfile(
            uid: widget.user.uid,
            fullName: fullName.isNotEmpty ? fullName : null,
            photoUrl: _photoUrl.isNotEmpty ? _photoUrl : null,
          );
        } catch (_) {}

        if (phoneChanged) {
          _initialSavedPhoneNormalized = normalizedPhone;
        }
        if (sendFirst) _initialSavedFirstName = firstName;
        if (sendMiddle) _initialSavedMiddleName = middleName;
        if (sendLast) _initialSavedLastName = lastName;
        if (sendNin) _initialSavedNin = ninDigits;
        if (parsedDob != null) {
          _selectedDob = parsedDob;
          _suppressDirty = true;
          _dob.text = _formatDobDisplay(parsedDob);
          _suppressDirty = false;
        }
      } else {
        setState(() {
          _isPendingProfileUpdate = true;
          _profileUpdateRejectionReason = '';
          _pendingFieldKeys = {
            ..._pendingFieldKeys,
            if (phoneChanged) 'phoneNumber',
            if (secPhone.isNotEmpty) 'secondaryPhoneNumber',
            if (address.isNotEmpty) 'residentialAddress',
            if (orgName.isNotEmpty) 'orgName',
            if (standardizedDob.isNotEmpty) 'dateOfBirth',
            if (sendFirst) 'firstName',
            if (sendMiddle && middleName.isNotEmpty) 'middleName',
            if (sendLast) 'lastName',
            if (sendNin) 'nationalIdentificationNumber',
          };
        });
      }
      _isDirty = false;

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            wasStaged
                ? 'Changes submitted for SeseHub approval. Your existing approved profile stays live until reviewed.'
                : (resubmit
                    ? 'Profile updated and resubmitted for verification review!'
                    : 'Profile details saved successfully.'),
          ),
          backgroundColor: wasStaged ? Colors.amber.shade800 : Colors.green,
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
    final cs = Theme.of(context).colorScheme;
    final displayName = [
      _firstName.text.trim(),
      _middleName.text.trim(),
      _lastName.text.trim(),
    ].where((p) => p.isNotEmpty).join(' ');
    final initialsSource = displayName.isNotEmpty
        ? displayName
        : (widget.user.email.isNotEmpty ? widget.user.email : 'U');
    final initialChar = initialsSource.substring(0, 1).toUpperCase();

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // ── Profile Photo Header ─────────────────────────────────────────
        Container(
          padding: const EdgeInsets.all(16),
          margin: const EdgeInsets.only(bottom: 16),
          decoration: BoxDecoration(
            color: cs.surfaceContainerLow,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.6)),
          ),
          child: Row(
            children: [
              Stack(
                children: [
                  CircleAvatar(
                    radius: 34,
                    backgroundColor: cs.primaryContainer,
                    backgroundImage:
                        _photoUrl.isNotEmpty ? NetworkImage(_photoUrl) : null,
                    child: _photoUrl.isEmpty
                        ? Text(
                            initialChar,
                            style: TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.bold,
                              color: cs.onPrimaryContainer,
                            ),
                          )
                        : null,
                  ),
                  if (_uploadingPhoto)
                    Positioned.fill(
                      child: Container(
                        decoration: const BoxDecoration(
                          color: Colors.black45,
                          shape: BoxShape.circle,
                        ),
                        child: const Center(
                          child: SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            displayName.isNotEmpty
                                ? displayName
                                : widget.user.fullName,
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.bold),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (_isVerified) ...[
                          const SizedBox(width: 6),
                          const VerifiedBadge(variant: VerifiedBadgeVariant.icon),
                        ],
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (_isPendingPhotoReview)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.amber.shade50,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.amber.shade300),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.hourglass_top_rounded,
                                size: 15, color: Colors.amber.shade900),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                'Photo Pending Hub Approval',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.amber.shade900,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else if (_isPhotoCooldownActive)
                      InkWell(
                        onTap: _uploadCustomerPhoto,
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.lock_clock,
                                  size: 15, color: cs.onSurfaceVariant),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  'Photo locked ($_photoCooldownDaysRemaining d left of 6-mo limit)',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else
                      OutlinedButton.icon(
                        onPressed:
                            _uploadingPhoto ? null : _uploadCustomerPhoto,
                        icon: const Icon(Icons.camera_alt_outlined, size: 16),
                        label: Text(
                          _photoUrl.isEmpty
                              ? 'Add Profile Photo'
                              : 'Change Profile Photo',
                        ),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                    if (_photoVerificationStatus == 'rejected' &&
                        _photoRejectionReason.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        'Photo rejected: $_photoRejectionReason',
                        style: TextStyle(
                          fontSize: 11,
                          color: cs.error,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),

        // ── Staged Profile Edit Banner ───────────────────────────────────
        if (_isPendingProfileUpdate || _profileUpdateRejectionReason.isNotEmpty)
          Container(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 16),
            decoration: BoxDecoration(
              color: _isPendingProfileUpdate
                  ? Colors.amber.withValues(alpha: 0.16)
                  : cs.errorContainer.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: _isPendingProfileUpdate
                    ? Colors.amber.shade700.withValues(alpha: 0.45)
                    : cs.error.withValues(alpha: 0.5),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  _isPendingProfileUpdate
                      ? Icons.hourglass_top_rounded
                      : Icons.info_outline,
                  size: 18,
                  color: _isPendingProfileUpdate
                      ? Colors.amber.shade900
                      : cs.error,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _isPendingProfileUpdate
                        ? 'Your recent profile edit is pending SeseHub approval. Your previously approved details remain live until reviewed.'
                        : 'Recent profile edit was not approved: $_profileUpdateRejectionReason',
                    style: TextStyle(
                      fontSize: 12,
                      color: _isPendingProfileUpdate
                          ? cs.onSurface
                          : cs.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
          ),

        // ── Rejection / Compliance Banner ────────────────────────────────
        if (_isRejected || _complianceNote.isNotEmpty || _rejectionReason.isNotEmpty)
          Container(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 16),
            decoration: BoxDecoration(
              color: _isRejected
                  ? cs.errorContainer.withValues(alpha: 0.7)
                  : Colors.amber.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: _isRejected
                    ? cs.error.withValues(alpha: 0.5)
                    : Colors.amber.shade700.withValues(alpha: 0.45),
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  _isRejected
                      ? Icons.error_outline
                      : Icons.warning_amber_rounded,
                  size: 20,
                  color: _isRejected ? cs.error : Colors.amber.shade800,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _isRejected
                            ? 'Verification Needs Corrections'
                            : 'Compliance Note',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                          color: _isRejected
                              ? cs.onErrorContainer
                              : cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _rejectionReason.isNotEmpty
                            ? _rejectionReason
                            : _complianceNote,
                        style: TextStyle(
                          fontSize: 12,
                          color: _isRejected
                              ? cs.onErrorContainer
                              : cs.onSurfaceVariant,
                        ),
                      ),
                      if (_isRejected) ...[
                        const SizedBox(height: 4),
                        Text(
                          'Update the flagged or missing details below, then tap "Save & Resubmit for Review".',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: cs.onErrorContainer,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),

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
                    'Your verified details are locked for security. '
                    'Any empty missing fields remain editable below, or contact Support to request changes.',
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
        const SizedBox(height: 12),
        _lockedField(
          label: 'National Identification Number (NIN)',
          controller: _nin,
          locked: _isNinLocked,
          pendingReview: _isFieldPending(const ['nationalIdentificationNumber', 'ninNumber']),
        ),
        const SizedBox(height: 16),

        // ── Personal Info ────────────────────────────────────────────────
        _sectionHeader('Personal Information'),
        _lockedField(
          label: 'First Name',
          controller: _firstName,
          locked: _isFirstLocked,
          pendingReview: _isFieldPending(const ['firstName']),
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Middle Name (optional)',
          controller: _middleName,
          locked: _isMiddleLocked,
          pendingReview: _isFieldPending(const ['middleName']),
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Last Name',
          controller: _lastName,
          locked: _isLastLocked,
          pendingReview: _isFieldPending(const ['lastName']),
        ),
        const SizedBox(height: 12),
        // Date of Birth — always opens a Calendar Date Picker (never text keyboard)
        TextFormField(
          key: const Key('profile_dob_field'),
          controller: _dob,
          readOnly: true,
          onTap: _isFieldApprovedLocked('dateOfBirth')
              ? _onLockedFieldTap
              : _pickDateOfBirth,
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurface,
            fontWeight: FontWeight.w500,
          ),
          decoration: InputDecoration(
            labelText: 'Date of Birth',
            hintText: 'Tap to select date of birth',
            helperText: _isFieldPending(const ['dateOfBirth', 'dob'])
                ? 'Pending SeSeHub approval'
                : null,
            helperStyle: TextStyle(color: Colors.amber.shade800, fontWeight: FontWeight.w600),
            labelStyle: TextStyle(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
            suffixIcon: Icon(
              _isFieldApprovedLocked('dateOfBirth')
                  ? Icons.lock_outline
                  : Icons.calendar_today_rounded,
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
          locked: _isFieldApprovedLocked('residentialAddress'),
          pendingReview: _isFieldPending(
              const ['residentialAddress', 'homeAddress', 'address']),
          maxLines: 2,
        ),
        const SizedBox(height: 12),
        _lockedField(
          label: 'Organisation / Company Name',
          controller: _orgName,
          locked: _isFieldApprovedLocked('orgName'),
          pendingReview: _isFieldPending(const ['orgName', 'companyName']),
        ),

        // ── Contact ──────────────────────────────────────────────────────
        _sectionHeader('Contact Details'),
        GestureDetector(
          onTap: _isPhoneLocked ? _onLockedFieldTap : null,
          child: AbsorbPointer(
            absorbing: _isPhoneLocked,
            child: TextFormField(
              controller: _phone,
              enabled: !_isPhoneLocked,
              keyboardType: TextInputType.phone,
              decoration: InputDecoration(
                labelText: 'Primary Phone',
                helperText: _isFieldPending(
                        const ['phoneNumber', 'phone', 'primaryPhone'])
                    ? 'Pending review — awaiting SeSeHub approval'
                    : 'Changing phone requires OTP verification',
                helperStyle: _isFieldPending(
                        const ['phoneNumber', 'phone', 'primaryPhone'])
                    ? TextStyle(
                        color: Colors.amber.shade800,
                        fontWeight: FontWeight.w600,
                      )
                    : null,
                suffixIcon: _isPhoneLocked
                    ? const Icon(Icons.lock_outline, size: 16)
                    : (_isFieldPending(
                            const ['phoneNumber', 'phone', 'primaryPhone'])
                        ? Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Chip(
                              label: const Text('Pending review',
                                  style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w700)),
                              backgroundColor: Colors.amber.shade100,
                              visualDensity: VisualDensity.compact,
                            ),
                          )
                        : null),
                filled: true,
                fillColor:
                    Theme.of(context).colorScheme.surfaceContainerHighest,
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
          ),
        ),
        const SizedBox(height: 12),
        TextFormField(
          controller: _secondaryPhone,
          enabled: !_isFieldApprovedLocked('secondaryPhoneNumber'),
          keyboardType: TextInputType.phone,
          decoration: InputDecoration(
            labelText: 'Secondary Phone (optional)',
            helperText: _isFieldPending(
                    const ['secondaryPhoneNumber', 'secondaryPhone'])
                ? 'Pending review — awaiting SeSeHub approval'
                : null,
            helperStyle: TextStyle(
              color: Colors.amber.shade800,
              fontWeight: FontWeight.w600,
            ),
            suffixIcon: _isFieldPending(
                    const ['secondaryPhoneNumber', 'secondaryPhone'])
                ? Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Chip(
                      label: const Text('Pending review',
                          style: TextStyle(
                              fontSize: 10.5, fontWeight: FontWeight.w700)),
                      backgroundColor: Colors.amber.shade100,
                      visualDensity: VisualDensity.compact,
                    ),
                  )
                : null,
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
                : Icon(_isRejected ? Icons.send_outlined : Icons.save_outlined),
            label: Text(
              _saving
                  ? 'Saving...'
                  : (_isRejected
                      ? 'Save & Resubmit for Review'
                      : 'Save Profile Details'),
            ),
            onPressed:
                _saving ? null : () => _saveChanges(resubmit: _isRejected),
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
    bool pendingReview = false,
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
            helperText: pendingReview
                ? 'Pending review — awaiting SeSeHub approval'
                : null,
            helperStyle: TextStyle(
              color: Colors.amber.shade800,
              fontWeight: FontWeight.w600,
            ),
            filled: true,
            fillColor: cs.surfaceContainerHighest,
            suffixIcon: locked
                ? Icon(Icons.lock_outline, size: 16, color: cs.onSurfaceVariant)
                : (pendingReview
                    ? Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Chip(
                          label: const Text('Pending review',
                              style: TextStyle(
                                  fontSize: 10.5, fontWeight: FontWeight.w700)),
                          backgroundColor: Colors.amber.shade100,
                          visualDensity: VisualDensity.compact,
                        ),
                      )
                    : null),
          ),
        ),
      ),
    );
  }
}
