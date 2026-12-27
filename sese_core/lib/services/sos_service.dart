import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sese_core/models/family_link.dart';
import 'package:sese_core/models/sos_alert.dart';
import 'package:sese_core/services/device_telemetry_service.dart';
import 'package:sese_core/services/family_profile_service.dart';
import 'package:sese_core/services/sos_audio_recorder_service.dart';

/// Shared real-time SOS Emergency service across Flutter (Android/Web) & SeseHub.
/// Mirrors `SosService.swift` in `seseRide`.
class SosService {
  static final SosService instance = SosService();
  static const int maxSavedContacts = 5;
  static const int _maxTrailPoints = 1950;

  final FirebaseFirestore? _customFirestore;
  Timer? _gpsStreamTimer;
  String? _streamingAlertId;
  int _knownTrailCount = 0;
  int _consecutivePermissionErrors = 0;

  /// True while an active SOS emergency GPS stream is running for the current user.
  bool get isSosStreamingActive => _streamingAlertId != null;

  SosService({FirebaseFirestore? firestore}) : _customFirestore = firestore;

  FirebaseFirestore? get _db {
    if (_customFirestore != null) return _customFirestore;
    try {
      return FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  CollectionReference<Map<String, dynamic>>? get _alerts =>
      _db?.collection('sos_alerts');

  /// Streams the user's safety profile (`isMinor`, `showSosOnIdleHome`,
  /// `sosEmergencyContacts`, and minor KYC `emergencyContact`).
  Stream<UserSafetyProfile> streamUserSafetyProfile(String uid) {
    final db = _db;
    if (db == null || uid.isEmpty) {
      return Stream.value(const UserSafetyProfile());
    }
    return db.collection('users').doc(uid).snapshots().map((snap) {
      final d = snap.data();
      if (d == null) return const UserSafetyProfile();

      final kyc = d['kycData'] is Map
          ? Map<String, dynamic>.from(d['kycData'] as Map)
          : const <String, dynamic>{};
      final dob =
          AgeVerificationRules.parseDob(d['dateOfBirth'] ?? kyc['dateOfBirth']);
      final isMinor =
          d['isMinor'] == true || (dob != null && AgeVerificationRules.isMinor(dob));

      final showIdle = isMinor ? true : (d['showSosOnIdleHome'] != false);

      final savedRaw = d['sosEmergencyContacts'];
      final saved = <SosEmergencyContact>[];
      if (savedRaw is List) {
        for (final item in savedRaw) {
          final parsed = SosEmergencyContact.fromMap(item);
          if (parsed != null) saved.add(parsed);
        }
      }

      final kycGuardian = SosEmergencyContact.fromMap(
        d['emergencyContact'] ?? kyc['emergencyContact'],
        locked: isMinor,
      );

      return UserSafetyProfile(
        isMinor: isMinor,
        showSosOnIdleHome: showIdle,
        savedContacts: saved,
        kycGuardianContact: kycGuardian,
      );
    }).handleError((_) => const UserSafetyProfile());
  }

  /// Updates adult-only idle home SOS visibility toggle (`showSosOnIdleHome`).
  /// Minors are strictly prevented from disabling idle SOS visibility.
  Future<void> setShowSosOnIdleHome({
    required String uid,
    required bool isMinor,
    required bool value,
  }) async {
    final db = _db;
    if (db == null || uid.isEmpty) return;
    if (isMinor) return; // Minors cannot hide SOS
    await db.collection('users').doc(uid).set({
      'showSosOnIdleHome': value,
    }, SetOptions(merge: true));
  }

  /// Saves up to [maxSavedContacts] emergency contacts to `users/{uid}.sosEmergencyContacts`.
  /// Prefer [upsertEmergencyContact] and [deleteEmergencyContact] which enforce
  /// server-side phone matching, pending request creation, and FCM notifications.
  Future<void> saveEmergencyContacts({
    required String uid,
    required List<SosEmergencyContact> contacts,
  }) async {
    final db = _db;
    if (db == null || uid.isEmpty) {
      throw StateError('Firestore is not available.');
    }
    final capped = contacts.take(maxSavedContacts).map((c) => c.toMap()).toList();
    await db.collection('users').doc(uid).set({
      'sosEmergencyContacts': capped,
    }, SetOptions(merge: true));
  }

  /// Adds, updates, or resends an emergency contact via the server-side
  /// `upsertEmergencyContact` Cloud Function (0% client trust).
  ///
  /// Returns a map containing `{contact, status, notificationSent}`.
  Future<Map<String, dynamic>> upsertEmergencyContact({
    String? id,
    required String fullName,
    required String relationship,
    required String phoneNumber,
    bool notifyOnSos = true,
    bool resend = false,
  }) async {
    final callable =
        FirebaseFunctions.instance.httpsCallable('upsertEmergencyContact', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
    final resp = await callable.call<dynamic>({
      if (id != null && id.isNotEmpty) 'id': id,
      'fullName': fullName.trim(),
      'relationship': relationship.trim(),
      'phoneNumber': phoneNumber.trim(),
      'notifyOnSos': notifyOnSos,
      'resend': resend,
    });
    if (resp.data is Map) {
      return Map<String, dynamic>.from(resp.data as Map);
    }
    return const <String, dynamic>{};
  }

  /// Removes an emergency contact via the server-side `deleteEmergencyContact`
  /// Cloud Function and cleans up any pending request.
  Future<void> deleteEmergencyContact({required String contactId}) async {
    final callable =
        FirebaseFunctions.instance.httpsCallable('deleteEmergencyContact', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
    await callable.call<dynamic>({'contactId': contactId});
  }

  /// Accepts or declines an incoming emergency contact request via the
  /// server-side `respondEmergencyContactRequest` Cloud Function.
  Future<String> respondEmergencyContactRequest({
    required String requestId,
    required bool accept,
  }) async {
    final callable = FirebaseFunctions.instance
        .httpsCallable('respondEmergencyContactRequest', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
    final resp = await callable.call<dynamic>({
      'requestId': requestId,
      'action': accept ? 'accept' : 'decline',
    });
    if (resp.data is Map) {
      return ((resp.data as Map)['status'] ?? '').toString();
    }
    return accept
        ? SosEmergencyContact.statusConfirmed
        : SosEmergencyContact.statusDeclined;
  }

  /// Streams pending incoming emergency contact requests addressed to [uid].
  Stream<List<EmergencyContactRequest>> streamIncomingEmergencyContactRequests(
      String uid) {
    final db = _db;
    if (db == null || uid.isEmpty) {
      return Stream.value(const []);
    }
    return db
        .collection('emergency_contact_requests')
        .where('recipientUid', isEqualTo: uid)
        .where('status', isEqualTo: SosEmergencyContact.statusPending)
        .snapshots()
        .map((snap) {
      final list = snap.docs
          .map((d) => EmergencyContactRequest.fromDoc(d))
          .toList()
        ..sort((a, b) {
          final ta = a.createdAt?.millisecondsSinceEpoch ?? 0;
          final tb = b.createdAt?.millisecondsSinceEpoch ?? 0;
          return tb.compareTo(ta);
        });
      return list;
    }).handleError((_) => const <EmergencyContactRequest>[]);
  }

  /// Fetches a single `emergency_contact_requests/{requestId}` document.
  Future<EmergencyContactRequest?> fetchEmergencyContactRequest(
      String requestId) async {
    final db = _db;
    if (db == null || requestId.isEmpty) return null;
    try {
      final snap = await db
          .collection('emergency_contact_requests')
          .doc(requestId)
          .get();
      if (!snap.exists) return null;
      return EmergencyContactRequest.fromDoc(snap);
    } catch (_) {
      return null;
    }
  }

  /// Merges all SOS recipients: saved `sosEmergencyContacts`, minor KYC
  /// `emergencyContact`, and all confirmed `linked` family members in `family_links`.
  Future<List<SosEmergencyContact>> resolveAllSosRecipients({
    required String uid,
    required String userPhoneNormalized,
  }) async {
    final db = _db;
    if (db == null || uid.isEmpty) return const [];

    final byPhone = <String, SosEmergencyContact>{};

    void addContact(SosEmergencyContact? c) {
      if (c == null || !c.notifyOnSos || c.isDeclined) return;
      final key = c.phoneNormalized.isNotEmpty ? c.phoneNormalized : c.id;
      if (key.isEmpty || (userPhoneNormalized.isNotEmpty && key == userPhoneNormalized)) {
        return;
      }
      byPhone.putIfAbsent(key, () => c);
    }

    try {
      final userSnap = await db.collection('users').doc(uid).get();
      final d = userSnap.data() ?? const <String, dynamic>{};
      final kyc = d['kycData'] is Map
          ? Map<String, dynamic>.from(d['kycData'] as Map)
          : const <String, dynamic>{};

      addContact(SosEmergencyContact.fromMap(
        d['emergencyContact'] ?? kyc['emergencyContact'],
        locked: d['isMinor'] == true,
      ));

      final savedRaw = d['sosEmergencyContacts'];
      if (savedRaw is List) {
        for (final item in savedRaw) {
          addContact(SosEmergencyContact.fromMap(item));
        }
      }
    } catch (e) {
      debugPrint('SosService.resolveAllSosRecipients user read: $e');
    }

    // Include confirmed `linked` family members
    try {
      final famSnap = await FamilyProfileService(firestore: db)
          .streamFamilyLinks(uid: uid, phoneNormalized: userPhoneNormalized)
          .first
          .timeout(const Duration(seconds: 3), onTimeout: () => const []);
      for (final link in famSnap.where((l) => l.isLinked)) {
        final isParent = link.isParentSide(uid, userPhoneNormalized);
        final otherUid = isParent ? link.childUid : link.parentUid;
        final otherName = isParent ? link.childName : link.parentName;
        final otherPhone =
            isParent ? link.childPhoneNormalized : link.parentPhoneNormalized;
        if (otherPhone.isNotEmpty) {
          addContact(SosEmergencyContact(
            id: link.id,
            fullName: otherName.isEmpty ? otherPhone : otherName,
            relationship: link.relationship,
            phoneNumber: otherPhone,
            phoneNormalized: otherPhone,
            notifyOnSos: true,
            uid: otherUid,
          ));
        }
      }
    } catch (_) {}

    // Resolve UIDs by phoneNormalized for any contact missing a UID
    final resolved = <SosEmergencyContact>[];
    for (final c in byPhone.values) {
      if ((c.uid ?? '').isNotEmpty || c.phoneNormalized.isEmpty) {
        resolved.add(c);
        continue;
      }
      String? foundUid;
      try {
        final match = await db
            .collection('users')
            .where('phoneNormalized', isEqualTo: c.phoneNormalized)
            .limit(1)
            .get();
        if (match.docs.isNotEmpty && match.docs.first.id != uid) {
          foundUid = match.docs.first.id;
        }
      } catch (_) {}
      resolved.add(c.copyWith(uid: foundUid));
    }

    return resolved;
  }

  Future<SosLocationPoint?> _captureCurrentGps() async {
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 4),
        ),
      );
      return SosLocationPoint(
        lat: pos.latitude,
        lng: pos.longitude,
        speed: pos.speed.isFinite && pos.speed >= 0 ? pos.speed : 0.0,
        heading: pos.heading.isFinite && pos.heading >= 0 ? pos.heading : 0.0,
        timestampIso: DateTime.now().toUtc().toIso8601String(),
        updatedAt: DateTime.now(),
      );
    } catch (_) {
      try {
        final last = await Geolocator.getLastKnownPosition();
        if (last != null) {
          return SosLocationPoint(
            lat: last.latitude,
            lng: last.longitude,
            speed: last.speed.isFinite && last.speed >= 0 ? last.speed : 0.0,
            heading: last.heading.isFinite && last.heading >= 0 ? last.heading : 0.0,
            timestampIso: DateTime.now().toUtc().toIso8601String(),
            updatedAt: DateTime.now(),
          );
        }
      } catch (_) {}
      return null;
    }
  }

  /// Creates an active `sos_alerts/{alertId}` document and begins 5-second live
  /// GPS streaming until [resolveSos] is called.
  Future<SosAlert> triggerSos({
    required String uid,
    required String name,
    required String phone,
    required String role,
    required bool isMinor,
    String? activeTripId,
    String? activeTripDriverUid,
    String? activeTripDriverName,
    String? activeTripVehiclePlate,
  }) async {
    final col = _alerts;
    if (col == null || uid.isEmpty) {
      throw StateError('Firestore is not available.');
    }

    final phoneNorm = AgeVerificationRules.normalizePhone(phone);
    final results = await Future.wait([
      _captureCurrentGps(),
      resolveAllSosRecipients(uid: uid, userPhoneNormalized: phoneNorm),
      if (_customFirestore == null)
        DeviceTelemetryService.instance.capture()
      else
        Future<SosDeviceTelemetry?>.value(null),
    ]);

    final initialLoc = results[0] as SosLocationPoint?;
    final recipients = results[1] as List<SosEmergencyContact>;
    final initialTelemetry = results[2] as SosDeviceTelemetry?;

    final docRef = col.doc();
    final alertId = docRef.id;

    final notifiedMaps = recipients.map((c) => c.toNotifiedMap()).toList();
    final notifiedUids = recipients
        .map((c) => c.uid ?? '')
        .where((u) => u.isNotEmpty)
        .toSet()
        .toList();
    final notifiedPhones = recipients
        .map((c) => c.phoneNormalized)
        .where((p) => p.isNotEmpty)
        .toSet()
        .toList();

    final payload = <String, dynamic>{
      'alertId': alertId,
      'triggeredByUid': uid,
      'triggeredByName': name.trim().isEmpty ? 'SeSe User' : name.trim(),
      'triggeredByPhone': phoneNorm.isNotEmpty ? phoneNorm : phone.trim(),
      'triggeredByRole': role,
      'isMinor': isMinor,
      'status': SosAlert.statusActive,
      'activeTripId': activeTripId,
      'activeTripDriverUid': ?activeTripDriverUid,
      'activeTripDriverName': ?activeTripDriverName,
      'activeTripVehiclePlate': ?activeTripVehiclePlate,
      if (initialLoc != null) 'currentLocation': initialLoc.toCurrentLocationMap(),
      'locationTrail': initialLoc != null ? [initialLoc.toTrailMap()] : <Map<String, dynamic>>[],
      if (initialTelemetry != null)
        'deviceTelemetry': initialTelemetry.toFirestoreMap(),
      'audioClips': <Map<String, dynamic>>[],
      'notifiedContacts': notifiedMaps,
      'notifiedContactUids': notifiedUids,
      'notifiedContactPhones': notifiedPhones,
      'createdAt': FieldValue.serverTimestamp(),
      'resolvedAt': null,
      'resolvedByUid': null,
    };

    await docRef.set(payload);
    _startGpsStreaming(
      alertId,
      initialTrailCount: initialLoc != null ? 1 : 0,
    );
    if (_customFirestore == null) {
      unawaited(SosAudioRecorderService.instance.startForAlert(alertId));
    }

    return SosAlert(
      alertId: alertId,
      triggeredByUid: uid,
      triggeredByName: name.trim(),
      triggeredByPhone: phoneNorm.isNotEmpty ? phoneNorm : phone.trim(),
      triggeredByRole: role,
      isMinor: isMinor,
      status: SosAlert.statusActive,
      activeTripId: activeTripId,
      activeTripDriverUid: activeTripDriverUid,
      activeTripDriverName: activeTripDriverName,
      activeTripVehiclePlate: activeTripVehiclePlate,
      currentLocation: initialLoc,
      locationTrail: initialLoc != null ? [initialLoc] : const [],
      notifiedContacts: notifiedMaps,
      notifiedContactUids: notifiedUids,
      notifiedContactPhones: notifiedPhones,
      deviceTelemetry: initialTelemetry,
      createdAt: DateTime.now(),
    );
  }

  void _startGpsStreaming(String alertId, {int initialTrailCount = 0}) {
    stopGpsStreaming();
    _streamingAlertId = alertId;
    _knownTrailCount = initialTrailCount;
    _consecutivePermissionErrors = 0;
    _gpsStreamTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      final col = _alerts;
      if (col == null || _streamingAlertId != alertId) return;
      if (_customFirestore == null) {
        try {
          if (FirebaseAuth.instance.currentUser == null) {
            stopGpsStreaming();
            return;
          }
        } catch (_) {}
      }
      final point = await _captureCurrentGps();
      final telemetry = _customFirestore == null
          ? await DeviceTelemetryService.instance.capture()
          : null;
      if (point == null && telemetry == null) return;
      try {
        final updateData = <String, dynamic>{
          if (point != null) 'currentLocation': point.toCurrentLocationMap(),
          if (telemetry != null) 'deviceTelemetry': telemetry.toFirestoreMap(),
        };
        if (point != null && _knownTrailCount < _maxTrailPoints) {
          updateData['locationTrail'] = FieldValue.arrayUnion([point.toTrailMap()]);
          _knownTrailCount++;
        }
        await col.doc(alertId).update(updateData);
        _consecutivePermissionErrors = 0;
      } catch (e) {
        debugPrint('SosService GPS stream tick error: $e');
        if (e is FirebaseException) {
          if (e.code == 'not-found') {
            stopGpsStreaming();
          } else if (e.code == 'permission-denied') {
            _consecutivePermissionErrors++;
            if (_consecutivePermissionErrors >= 3) {
              stopGpsStreaming();
            }
          }
        }
      }
    });
  }

  void stopGpsStreaming() {
    _gpsStreamTimer?.cancel();
    _gpsStreamTimer = null;
    final prevAlertId = _streamingAlertId;
    _streamingAlertId = null;
    _knownTrailCount = 0;
    _consecutivePermissionErrors = 0;
    if (_customFirestore == null && prevAlertId != null) {
      unawaited(
        SosAudioRecorderService.instance
            .stopAndFinalize(onlyIfAlertId: prevAlertId),
      );
    }
  }

  /// Marks an active SOS alert as resolved and stops GPS streaming & audio recording.
  Future<void> resolveSos({
    required String alertId,
    required String resolvedByUid,
  }) async {
    if (_streamingAlertId == alertId) {
      stopGpsStreaming();
    } else if (_customFirestore == null) {
      unawaited(
        SosAudioRecorderService.instance
            .stopAndFinalize(onlyIfAlertId: alertId),
      );
    }
    final col = _alerts;
    if (col == null || alertId.isEmpty) return;
    await col.doc(alertId).update({
      'status': SosAlert.statusResolved,
      'resolvedAt': FieldValue.serverTimestamp(),
      'resolvedByUid': resolvedByUid,
    });
  }

  /// Streams the current user's own active SOS alert (if any).
  Stream<SosAlert?> streamMyActiveSos(String uid) {
    final col = _alerts;
    if (col == null || uid.isEmpty) return Stream.value(null);
    return col
        .where('triggeredByUid', isEqualTo: uid)
        .where('status', isEqualTo: SosAlert.statusActive)
        .limit(1)
        .snapshots()
        .map((snap) {
      if (snap.docs.isEmpty) {
        if (_streamingAlertId != null) stopGpsStreaming();
        return null;
      }
      final doc = snap.docs.first;
      final alert = SosAlert.fromMap(doc.id, doc.data());
      _knownTrailCount = alert.locationTrail.length;
      if (_streamingAlertId != alert.alertId) {
        _startGpsStreaming(
          alert.alertId,
          initialTrailCount: alert.locationTrail.length,
        );
      }
      return alert;
    }).handleError((_) => null);
  }

  /// Streams active SOS alerts where this user is listed as an emergency contact.
  Stream<List<SosAlert>> streamIncomingActiveSos({
    required String uid,
    required String phoneNormalized,
  }) {
    final col = _alerts;
    if (col == null || uid.isEmpty) return Stream.value(const <SosAlert>[]);

    late StreamController<List<SosAlert>> controller;
    final subs = <StreamSubscription>[];
    final buckets = <String, Map<String, SosAlert>>{};

    void emit() {
      if (controller.isClosed) return;
      final merged = <String, SosAlert>{};
      for (final b in buckets.values) {
        merged.addAll(b);
      }
      final list = merged.values
          .where((a) => a.isActive && a.triggeredByUid != uid)
          .toList()
        ..sort((a, b) => (b.createdAt?.millisecondsSinceEpoch ?? 0)
            .compareTo(a.createdAt?.millisecondsSinceEpoch ?? 0));
      controller.add(list);
    }

    void attach(String key, Query<Map<String, dynamic>> q) {
      buckets[key] = {};
      subs.add(q.snapshots().listen(
        (snap) {
          final map = <String, SosAlert>{};
          for (final doc in snap.docs) {
            map[doc.id] = SosAlert.fromMap(doc.id, doc.data());
          }
          buckets[key] = map;
          emit();
        },
        onError: (e) => debugPrint('SosService incoming ($key) error: $e'),
      ));
    }

    controller = StreamController<List<SosAlert>>.broadcast(
      onListen: () {
        attach(
          'uid',
          col
              .where('status', isEqualTo: SosAlert.statusActive)
              .where('notifiedContactUids', arrayContains: uid),
        );
        if (phoneNormalized.isNotEmpty) {
          attach(
            'phone',
            col
                .where('status', isEqualTo: SosAlert.statusActive)
                .where('notifiedContactPhones', arrayContains: phoneNormalized),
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

  /// Streams all active SOS alerts platform-wide for SeseHub Admin monitoring.
  Stream<List<SosAlert>> streamAllActiveSosAlerts() {
    final col = _alerts;
    if (col == null) return Stream.value(const <SosAlert>[]);
    return col
        .where('status', isEqualTo: SosAlert.statusActive)
        .snapshots()
        .map((snap) {
      final list = snap.docs
          .map((d) => SosAlert.fromMap(d.id, d.data()))
          .toList()
        ..sort((a, b) => (b.createdAt?.millisecondsSinceEpoch ?? 0)
            .compareTo(a.createdAt?.millisecondsSinceEpoch ?? 0));
      return list;
    }).handleError((_) => const <SosAlert>[]);
  }

  /// Streams a single SOS alert document in real time for the Live SOS Map.
  Stream<SosAlert?> streamSosAlertById(String alertId) {
    final col = _alerts;
    if (col == null || alertId.isEmpty) return Stream.value(null);
    return col.doc(alertId).snapshots().map((snap) {
      if (!snap.exists || snap.data() == null) return null;
      return SosAlert.fromMap(snap.id, snap.data()!);
    }).handleError((_) => null);
  }
}
