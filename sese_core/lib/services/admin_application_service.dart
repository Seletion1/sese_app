import 'dart:io';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/models/admin_application.dart';
import 'package:sese_core/services/image_compression_service.dart';

/// Service managing Agent ("Become an Admin / Work With Us") submissions,
/// storage uploads, device fingerprinting, and hub approval workflows.
class AdminApplicationService {
  final FirebaseFirestore? _customFirestore;
  final FirebaseStorage? _customStorage;

  AdminApplicationService({
    FirebaseFirestore? firestore,
    FirebaseStorage? storage,
  })  : _customFirestore = firestore,
        _customStorage = storage;

  FirebaseFirestore? get _db {
    if (_customFirestore != null) return _customFirestore;
    try {
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  FirebaseStorage? get _bucket {
    if (_customStorage != null) return _customStorage;
    try {
      return FirebaseStorage.instance;
    } catch (_) {
      return null;
    }
  }

  static const int defaultMinReferralsForAdmin = 10;

  CollectionReference<Map<String, dynamic>>? get _collection =>
      _db?.collection('admin_applications');

  /// Fetches the Hub-configured minimum referral threshold from
  /// `system_config/referral_settings.minReferralsForAdmin` (default 10)
  /// and counts the user's unique referrals across customer & driver subcollections
  /// and `referredBy` records.
  Future<({int currentReferrals, int minRequired, bool isEligible})>
      checkReferralEligibility(String uid) async {
    final db = _db;
    int minRequired = defaultMinReferralsForAdmin;
    if (db == null || uid.isEmpty) {
      return (
        currentReferrals: 0,
        minRequired: minRequired,
        isEligible: minRequired <= 0,
      );
    }

    try {
      final cfgSnap = await db
          .collection('system_config')
          .doc('referral_settings')
          .get();
      final cfg = cfgSnap.data();
      if (cfg != null) {
        final raw = cfg['minReferralsForAdmin'];
        if (raw is num && raw >= 0) {
          minRequired = raw.toInt();
        }
      }
    } catch (e) {
      debugPrint('AdminApplicationService.checkReferralEligibility config: $e');
    }

    final seenReferees = <String>{};
    Future<void> collectIds(Future<QuerySnapshot<Map<String, dynamic>>> q) async {
      try {
        final snap = await q;
        for (final doc in snap.docs) {
          if (doc.id.isNotEmpty && doc.id != uid) {
            seenReferees.add(doc.id);
          }
        }
      } catch (_) {}
    }

    await Future.wait([
      collectIds(db.collection('users').doc(uid).collection('referrals').get()),
      collectIds(db.collection('drivers').doc(uid).collection('referrals').get()),
      collectIds(
        db.collection('users').where('referredBy', isEqualTo: uid).get(),
      ),
      collectIds(
        db.collection('drivers').where('referredBy', isEqualTo: uid).get(),
      ),
    ]);

    final count = seenReferees.length;
    return (
      currentReferrals: count,
      minRequired: minRequired,
      isEligible: count >= minRequired,
    );
  }

  /// Streams the application status for a given user [uid].
  Stream<AdminApplication?> applicationStream(String uid) {
    if (uid.isEmpty) return Stream.value(null);
    final col = _collection;
    if (col == null) return Stream.value(null);
    return col.doc(uid).snapshots().map((snap) {
      if (!snap.exists || snap.data() == null) return null;
      return AdminApplication.fromMap(snap.id, snap.data()!);
    });
  }

  /// Streams all applications for sese_hub administrative review.
  Stream<List<AdminApplication>> allApplicationsStream() {
    final col = _collection;
    if (col == null) return Stream.value(const []);
    return col
        .orderBy('submittedAt', descending: true)
        .snapshots()
        .map((snap) {
      return snap.docs
          .map((doc) => AdminApplication.fromMap(doc.id, doc.data()))
          .toList();
    });
  }

  /// Uploads a document (File or Uint8List) to Firebase Storage under
  /// `admin_applications/$uid/$fileName` and returns its public download URL.
  Future<String> uploadDocument({
    required String uid,
    required String fileName,
    required dynamic fileData, // File or Uint8List
  }) async {
    final storage = _bucket;
    if (storage == null) {
      throw StateError('Firebase Storage is not available.');
    }
    final ref = storage.ref().child('admin_applications/$uid/$fileName');
    final metadata = SettableMetadata(contentType: 'image/jpeg');

    Uint8List rawBytes;
    if (fileData is Uint8List) {
      rawBytes = fileData;
    } else if (fileData is File) {
      rawBytes = await fileData.readAsBytes();
    } else {
      throw ArgumentError('Unsupported file format for document upload.');
    }

    final compressed = await ImageCompressionService.compressBytes(rawBytes);
    final task = ref.putData(compressed, metadata);
    final snap = await task;
    return await snap.ref.getDownloadURL();
  }

  /// Submits a candidate's Agent onboarding application.
  Future<AdminApplication> submitApplication({
    required String uid,
    required String firstName,
    String middleName = '',
    required String lastName,
    required String email,
    required String phoneNumber,
    required String dob,
    required String idType,
    required dynamic idFile,
    required dynamic proofOfAddressFile,
    required dynamic selfieFile,
    Map<String, dynamic> deviceMetadata = const {},
  }) async {
    final eligibility = await checkReferralEligibility(uid);
    if (!eligibility.isEligible) {
      final remaining = eligibility.minRequired - eligibility.currentReferrals;
      throw StateError(
        'You need at least ${eligibility.minRequired} referrals to apply as an Admin. '
        'You currently have ${eligibility.currentReferrals} ($remaining more needed).',
      );
    }

    final fullName = [firstName, middleName, lastName]
        .where((s) => s.trim().isNotEmpty)
        .join(' ')
        .trim();

    // 1. Upload required verification photos/documents
    final idUrl = await uploadDocument(
      uid: uid,
      fileName: 'id_document.jpg',
      fileData: idFile,
    );

    final proofOfAddressUrl = await uploadDocument(
      uid: uid,
      fileName: 'proof_of_address.jpg',
      fileData: proofOfAddressFile,
    );

    final selfieUrl = await uploadDocument(
      uid: uid,
      fileName: 'live_selfie.jpg',
      fileData: selfieFile,
    );

    final now = DateTime.now();
    final app = AdminApplication(
      uid: uid,
      fullName: fullName,
      firstName: firstName,
      middleName: middleName,
      lastName: lastName,
      email: email.trim().toLowerCase(),
      phoneNumber: phoneNumber,
      dob: dob,
      idType: idType,
      idUrl: idUrl,
      proofOfAddressUrl: proofOfAddressUrl,
      selfieUrl: selfieUrl,
      deviceMetadata: deviceMetadata,
      status: 'pending',
      submittedAt: now,
      updatedAt: now,
    );

    final col = _collection;
    if (col == null) throw StateError('Firestore is not available.');
    await col.doc(uid).set(app.toMap(), SetOptions(merge: true));
    return app;
  }

  /// Approves an application, sets status, and provisions/activates `hub_staff`.
  Future<void> approveApplication({
    required String uid,
    required String email,
    required String reviewerEmail,
  }) async {
    final cleanEmail = email.trim().toLowerCase();
    final now = DateTime.now();

    final col = _collection;
    final db = _db;
    if (col == null || db == null) throw StateError('Firestore is not available.');

    // 1. Update application status
    await col.doc(uid).update({
      'status': 'approved',
      'reviewedBy': reviewerEmail,
      'reviewedAt': now.toIso8601String(),
      'updatedAt': now.toIso8601String(),
    });

    // 2. Ensure candidate email is present and active in `hub_staff`
    final staffRef = db.collection('hub_staff').doc(cleanEmail);
    final staffSnap = await staffRef.get();

    final defaultPermissions = [
      'user_onboarding',
      'document_review',
      'support_chat',
      'fleet_verify',
    ];

    if (staffSnap.exists) {
      await staffRef.update({
        'active': true,
        'role': 'Agent',
        'updatedAt': FieldValue.serverTimestamp(),
      });
    } else {
      await staffRef.set({
        'email': cleanEmail,
        'role': 'Agent',
        'assignedPermissions': defaultPermissions,
        'countryScope': 'global',
        'assignedBy': reviewerEmail,
        'active': true,
        'createdAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      });
    }

    // 3. Update user profile role tag
    try {
      await db.collection('users').doc(uid).set({
        'isAgent': true,
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('AdminApplicationService.approveApplication user flag update: $e');
    }
  }

  /// Rejects an application with a specified reason.
  Future<void> rejectApplication({
    required String uid,
    required String reviewerEmail,
    required String reason,
  }) async {
    final now = DateTime.now();
    final col = _collection;
    if (col == null) throw StateError('Firestore is not available.');
    await col.doc(uid).update({
      'status': 'rejected',
      'rejectionReason': reason,
      'reviewedBy': reviewerEmail,
      'reviewedAt': now.toIso8601String(),
      'updatedAt': now.toIso8601String(),
    });
  }

  /// Explicitly whitelists/provisions a candidate email in `hub_staff`.
  Future<void> provisionHubStaff({
    required String candidateEmail,
    required String provisionerEmail,
    List<String>? permissions,
  }) async {
    final db = _db;
    if (db == null) throw StateError('Firestore is not available.');
    final clean = candidateEmail.trim().toLowerCase();
    final staffRef = db.collection('hub_staff').doc(clean);
    final defaultPerms = permissions ?? [
      'user_onboarding',
      'document_review',
      'support_chat',
      'fleet_verify',
    ];

    await staffRef.set({
      'email': clean,
      'role': 'Agent',
      'assignedPermissions': defaultPerms,
      'countryScope': 'global',
      'assignedBy': provisionerEmail,
      'active': true,
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }
}
