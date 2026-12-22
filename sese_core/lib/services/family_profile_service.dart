import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/models/family_link.dart';

/// Shared Firestore service for two-way Family Profile links (`family_links/{linkId}`)
/// and emergency contact synchronization.
/// Mirrors `FamilyProfileService` in `seseRide/seseRide/Services/FamilyProfileService.swift`.
class FamilyProfileService {
  final FirebaseFirestore? _customFirestore;

  FamilyProfileService({FirebaseFirestore? firestore})
      : _customFirestore = firestore;

  FirebaseFirestore? get _db {
    if (_customFirestore != null) return _customFirestore;
    try {
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  CollectionReference<Map<String, dynamic>>? get _links =>
      _db?.collection('family_links');

  /// Persists `phoneNormalized` on `users/{uid}` and automatically claims any
  /// pending `unregistered` (parent) or `invited` (child) `family_links` matching
  /// that normalized phone number.
  Future<void> syncUserPhoneAndClaimLinks({
    required String uid,
    required String fullName,
    required String rawPhone,
  }) async {
    final db = _db;
    final col = _links;
    if (db == null || col == null || uid.isEmpty) return;

    final norm = AgeVerificationRules.normalizePhone(rawPhone);
    if (norm.isEmpty) return;

    try {
      await db.collection('users').doc(uid).set({
        'phoneNormalized': norm,
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('FamilyProfileService.syncUserPhoneAndClaimLinks user set: $e');
    }

    // 1. Claim any `unregistered` links where this user is the listed parent
    try {
      final parentMatches = await col
          .where('parentPhoneNormalized', isEqualTo: norm)
          .where('status', isEqualTo: FamilyLink.statusUnregistered)
          .get();
      for (final doc in parentMatches.docs) {
        final d = doc.data();
        if (d['childUid'] == uid) continue;
        await doc.reference.set({
          'parentUid': uid,
          if (fullName.trim().isNotEmpty) 'parentName': fullName.trim(),
          'status': FamilyLink.statusPendingParentApproval,
        }, SetOptions(merge: true));
      }
    } catch (e) {
      debugPrint('FamilyProfileService claim parent links: $e');
    }

    // 2. Claim any `invited` links where this user is the invited child
    try {
      final childMatches = await col
          .where('childPhoneNormalized', isEqualTo: norm)
          .where('status', isEqualTo: FamilyLink.statusInvited)
          .get();
      for (final doc in childMatches.docs) {
        final d = doc.data();
        if (d['parentUid'] == uid) continue;
        await doc.reference.set({
          'childUid': uid,
          if (fullName.trim().isNotEmpty) 'childName': fullName.trim(),
          'status': FamilyLink.statusPendingChildApproval,
        }, SetOptions(merge: true));
      }
    } catch (e) {
      debugPrint('FamilyProfileService claim child links: $e');
    }
  }

  /// Real-time stream of all active (non-declined) `family_links` involving [uid]
  /// or [phoneNormalized].
  Stream<List<FamilyLink>> streamFamilyLinks({
    required String uid,
    required String phoneNormalized,
  }) {
    final col = _links;
    if (col == null || uid.isEmpty) {
      return Stream.value(const <FamilyLink>[]);
    }

    late StreamController<List<FamilyLink>> controller;
    final subs = <StreamSubscription>[];
    final buckets = <String, Map<String, FamilyLink>>{};

    void emitMerged() {
      if (controller.isClosed) return;
      final merged = <String, FamilyLink>{};
      for (final bucket in buckets.values) {
        merged.addAll(bucket);
      }
      final list = merged.values.where((l) => !l.isDeclined).toList()
        ..sort((a, b) {
          final ta = a.createdAt?.millisecondsSinceEpoch ?? 0;
          final tb = b.createdAt?.millisecondsSinceEpoch ?? 0;
          return tb.compareTo(ta);
        });
      controller.add(list);
    }

    void attach(String key, Query<Map<String, dynamic>> query) {
      buckets[key] = {};
      final sub = query.snapshots().listen(
        (snap) {
          final map = <String, FamilyLink>{};
          for (final doc in snap.docs) {
            map[doc.id] = FamilyLink.fromMap(doc.id, doc.data());
          }
          buckets[key] = map;
          emitMerged();
        },
        onError: (e) {
          debugPrint('FamilyProfileService stream ($key) error: $e');
        },
      );
      subs.add(sub);
    }

    controller = StreamController<List<FamilyLink>>.broadcast(
      onListen: () {
        attach('parentUid', col.where('parentUid', isEqualTo: uid));
        attach('childUid', col.where('childUid', isEqualTo: uid));
        if (phoneNormalized.isNotEmpty) {
          attach(
            'parentPhone',
            col.where('parentPhoneNormalized', isEqualTo: phoneNormalized),
          );
          attach(
            'childPhone',
            col.where('childPhoneNormalized', isEqualTo: phoneNormalized),
          );
        }
      },
      onCancel: () {
        for (final s in subs) {
          s.cancel();
        }
        subs.clear();
      },
    );

    return controller.stream;
  }

  /// Real-time count of pending requests requiring this user's action.
  Stream<int> streamPendingActionCount({
    required String uid,
    required String phoneNormalized,
  }) {
    return streamFamilyLinks(uid: uid, phoneNormalized: phoneNormalized).map(
      (links) =>
          links.where((l) => l.needsActionFrom(uid, phoneNormalized)).length,
    );
  }

  /// Creates or updates a child -> parent emergency contact link.
  Future<FamilyLink> createChildEmergencyLink({
    required String childUid,
    required String childName,
    required String childPhone,
    required EmergencyContactModel contact,
  }) async {
    final db = _db;
    final col = _links;
    if (db == null || col == null) {
      throw StateError('Firestore is not available.');
    }

    final childNorm = AgeVerificationRules.normalizePhone(childPhone);
    final parentNorm = contact.phoneNormalized.isNotEmpty
        ? contact.phoneNormalized
        : AgeVerificationRules.normalizePhone(contact.phoneNumber);

    if (parentNorm.isEmpty) {
      throw ArgumentError('Please enter a valid emergency contact phone number.');
    }
    if (childNorm.isNotEmpty && parentNorm == childNorm) {
      throw ArgumentError(
          'Emergency contact phone number cannot be the same as your own phone number.');
    }

    // Look up parent by phoneNormalized
    String? parentUid;
    String resolvedParentName = contact.fullName.trim();
    try {
      final parentSnap = await db
          .collection('users')
          .where('phoneNormalized', isEqualTo: parentNorm)
          .limit(1)
          .get();
      if (parentSnap.docs.isNotEmpty) {
        final doc = parentSnap.docs.first;
        if (doc.id != childUid) {
          parentUid = doc.id;
          final pName = (doc.data()['fullName'] ?? '').toString().trim();
          if (pName.isNotEmpty) resolvedParentName = pName;
        }
      }
    } catch (e) {
      debugPrint('FamilyProfileService parent lookup: $e');
    }

    final status = parentUid != null
        ? FamilyLink.statusPendingParentApproval
        : FamilyLink.statusUnregistered;

    // Deterministic ID prevents duplicates for the same child + parent phone pair
    final safePhone = parentNorm.replaceAll(RegExp(r'[^0-9]'), '');
    final linkId = 'child_${childUid}_p_$safePhone';

    final payload = <String, dynamic>{
      'parentUid': parentUid,
      'parentName': resolvedParentName,
      'parentPhoneNormalized': parentNorm,
      'childUid': childUid,
      'childName': childName.trim().isEmpty ? 'SeSe Rider' : childName.trim(),
      'childPhoneNormalized': childNorm,
      'relationship': contact.relationship.trim(),
      'initiatedBy': 'child',
      'status': status,
      'createdAt': FieldValue.serverTimestamp(),
      'confirmedAt': null,
    };

    await col.doc(linkId).set(payload, SetOptions(merge: true));

    // Also mirror emergencyContact & phoneNormalized on users/{childUid}
    try {
      await db.collection('users').doc(childUid).set({
        if (childNorm.isNotEmpty) 'phoneNormalized': childNorm,
        'emergencyContact': contact.toMap(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('FamilyProfileService child emergencyContact sync: $e');
    }

    return FamilyLink(
      id: linkId,
      parentUid: parentUid,
      parentName: resolvedParentName,
      parentPhoneNormalized: parentNorm,
      childUid: childUid,
      childName: childName.trim(),
      childPhoneNormalized: childNorm,
      relationship: contact.relationship.trim(),
      initiatedBy: 'child',
      status: status,
      createdAt: DateTime.now(),
    );
  }

  /// Adult Parent / Guardian sends a link request to a Child by phone number.
  Future<FamilyLink> sendParentInviteToChild({
    required String parentUid,
    required String parentName,
    required String parentPhone,
    required String childName,
    required String childPhone,
    required String relationship,
  }) async {
    final db = _db;
    final col = _links;
    if (db == null || col == null) {
      throw StateError('Firestore is not available.');
    }

    final parentNorm = AgeVerificationRules.normalizePhone(parentPhone);
    final childNorm = AgeVerificationRules.normalizePhone(childPhone);
    if (childNorm.isEmpty) {
      throw ArgumentError('Please enter a valid child phone number.');
    }
    if (parentNorm.isNotEmpty && childNorm == parentNorm) {
      throw ArgumentError(
          'Child phone number cannot be the same as your own phone number.');
    }

    String? childUid;
    String resolvedChildName = childName.trim();
    try {
      final childSnap = await db
          .collection('users')
          .where('phoneNormalized', isEqualTo: childNorm)
          .limit(1)
          .get();
      if (childSnap.docs.isNotEmpty) {
        final doc = childSnap.docs.first;
        if (doc.id != parentUid) {
          childUid = doc.id;
          final cName = (doc.data()['fullName'] ?? '').toString().trim();
          if (cName.isNotEmpty) resolvedChildName = cName;
        }
      }
    } catch (e) {
      debugPrint('FamilyProfileService child lookup: $e');
    }

    final status = childUid != null
        ? FamilyLink.statusPendingChildApproval
        : FamilyLink.statusInvited;

    final safePhone = childNorm.replaceAll(RegExp(r'[^0-9]'), '');
    final linkId = 'parent_${parentUid}_c_$safePhone';

    // Prevent duplicate spam if already pending or linked
    try {
      final existingSnap = await col.doc(linkId).get();
      if (existingSnap.exists) {
        final existingStatus =
            (existingSnap.data()?['status'] ?? '').toString().toLowerCase();
        if (existingStatus == FamilyLink.statusLinked) {
          throw ArgumentError(
              'This child is already linked in your Family Profile.');
        }
        if (existingStatus == FamilyLink.statusPendingChildApproval ||
            existingStatus == FamilyLink.statusPendingParentApproval) {
          throw ArgumentError(
              'A family link request for this phone number is already pending.');
        }
      }
    } on ArgumentError {
      rethrow;
    } catch (_) {}

    final payload = <String, dynamic>{
      'parentUid': parentUid,
      'parentName': parentName.trim().isEmpty ? 'Parent' : parentName.trim(),
      'parentPhoneNormalized': parentNorm,
      'childUid': childUid,
      'childName': resolvedChildName.isEmpty ? 'Child' : resolvedChildName,
      'childPhoneNormalized': childNorm,
      'relationship': relationship.trim(),
      'initiatedBy': 'parent',
      'status': status,
      'createdAt': FieldValue.serverTimestamp(),
      'confirmedAt': null,
    };

    await col.doc(linkId).set(payload, SetOptions(merge: true));

    return FamilyLink(
      id: linkId,
      parentUid: parentUid,
      parentName: parentName.trim(),
      parentPhoneNormalized: parentNorm,
      childUid: childUid,
      childName: resolvedChildName,
      childPhoneNormalized: childNorm,
      relationship: relationship.trim(),
      initiatedBy: 'parent',
      status: status,
      createdAt: DateTime.now(),
    );
  }

  /// Accepts & confirms a pending family link.
  Future<void> confirmLink({
    required String linkId,
    required String currentUid,
    required String currentName,
    required bool asParent,
  }) async {
    final col = _links;
    if (col == null) throw StateError('Firestore is not available.');
    await col.doc(linkId).set({
      'status': FamilyLink.statusLinked,
      'confirmedAt': FieldValue.serverTimestamp(),
      if (asParent) 'parentUid': currentUid,
      if (asParent && currentName.trim().isNotEmpty)
        'parentName': currentName.trim(),
      if (!asParent) 'childUid': currentUid,
      if (!asParent && currentName.trim().isNotEmpty)
        'childName': currentName.trim(),
    }, SetOptions(merge: true));
  }

  /// Declines a pending family link request.
  Future<void> declineLink(String linkId) async {
    final col = _links;
    if (col == null) throw StateError('Firestore is not available.');
    await col.doc(linkId).set({
      'status': FamilyLink.statusDeclined,
    }, SetOptions(merge: true));
  }

  /// Removes/unlinks an existing unlocked family link directly.
  Future<void> unlinkFamilyMember(String linkId) async {
    final col = _links;
    if (col == null) throw StateError('Firestore is not available.');
    await col.doc(linkId).delete();
  }

  /// Parent-only server-enforced callable to set or reset a 4-digit Guardian PIN
  /// and enable Guardian Lock on `family_links/{linkId}`.
  Future<Map<String, dynamic>> setOrResetGuardianPin({
    required String linkId,
    required String newPin,
  }) async {
    final callable = FirebaseFunctions.instance.httpsCallable(
      'setOrResetGuardianPin',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    final res = await callable.call<dynamic>({
      'linkId': linkId,
      'newPin': newPin.trim(),
    });
    return res.data is Map
        ? Map<String, dynamic>.from(res.data as Map)
        : const <String, dynamic>{};
  }

  /// Verifies the 4-digit Guardian PIN server-side and either unlocks
  /// (`action: 'unlock'`) or removes (`action: 'remove'`) the Guardian-locked link.
  Future<Map<String, dynamic>> verifyAndUnlockGuardianLink({
    required String linkId,
    required String pin,
    String action = 'remove',
  }) async {
    final callable = FirebaseFunctions.instance.httpsCallable(
      'verifyAndUnlockGuardianLink',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    final res = await callable.call<dynamic>({
      'linkId': linkId,
      'pin': pin.trim(),
      'action': action,
    });
    return res.data is Map
        ? Map<String, dynamic>.from(res.data as Map)
        : const <String, dynamic>{};
  }

  /// Parent Account Override (no 4-digit PIN needed when authenticated as the
  /// linked Parent/Guardian). Supports `action`: `'unlock' | 'lock' | 'remove' | 'edit'`.
  Future<Map<String, dynamic>> parentOverrideGuardianLink({
    required String linkId,
    required String action,
    String? relationship,
  }) async {
    final callable = FirebaseFunctions.instance.httpsCallable(
      'parentOverrideGuardianLink',
      options: HttpsCallableOptions(timeout: const Duration(seconds: 20)),
    );
    final res = await callable.call<dynamic>({
      'linkId': linkId,
      'action': action,
      if (relationship != null) 'relationship': relationship.trim(),
    });
    return res.data is Map
        ? Map<String, dynamic>.from(res.data as Map)
        : const <String, dynamic>{};
  }

  /// Streams the child's current active trip ID (or null if none) so parents
  /// can see an "Active Trip" status badge in Family Profile.
  Stream<String?> streamChildActiveTripId(String childUid) {
    final db = _db;
    if (db == null || childUid.isEmpty) return Stream.value(null);
    return db
        .collection('trips')
        .where('customerId', isEqualTo: childUid)
        .where('status', whereIn: const [
          'SEARCHING',
          'PENDING',
          'ACCEPTED',
          'DRIVER_ARRIVING',
          'ARRIVED',
          'IN_PROGRESS',
        ])
        .limit(1)
        .snapshots()
        .map((snap) => snap.docs.isNotEmpty ? snap.docs.first.id : null)
        .handleError((_) => null);
  }
}
