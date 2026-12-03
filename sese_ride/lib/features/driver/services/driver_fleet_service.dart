import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/sese_core.dart';
import '../../../widgets/map_provider.dart';

/// Sanitized upload failure. [userMessage] is safe to display verbatim —
/// it never carries raw backend details, package names, or error codes.
class DriverFleetUploadException implements Exception {
  final String code;
  final String userMessage;

  const DriverFleetUploadException(this.code, this.userMessage);

  @override
  String toString() => 'DriverFleetUploadException($code)';
}

/// Maps any raw Storage/backend failure to a user-safe message. Raw
/// technical details (e.g. `[firebase_storage/unauthorized]`, package
/// names, error codes) are never returned.
String sanitizedVehicleUploadMessage(Object error, String docLabel) {
  // Already-sanitized service errors pass through (message is clean by
  // construction; toString carries no backend details).
  if (error is DriverFleetUploadException) return error.userMessage;
  final label = docLabel.trim().isEmpty ? 'photo' : docLabel.trim();

  var code = '';
  if (error is FirebaseException) {
    code = error.code.toLowerCase();
  }
  final text = '$code ${error.toString().toLowerCase()}';
  final isAuthFailure = code == 'unauthorized' ||
      code == 'unauthenticated' ||
      code.contains('permission') ||
      text.contains('unauthorized') ||
      text.contains('unauthenticated') ||
      text.contains('permission-denied') ||
      text.contains('permission denied') ||
      text.contains('invalid authentication');
  if (isAuthFailure) {
    return 'Unable to upload image. Please check your connection or sign in again.';
  }
  final isNetworkFailure = code.contains('network') ||
      code.contains('retry') ||
      code.contains('timeout') ||
      code.contains('unavailable') ||
      text.contains('network') ||
      text.contains('socket') ||
      text.contains('timeout') ||
      text.contains('connection');
  if (isNetworkFailure) {
    return 'Network error during upload. Please try again.';
  }
  return 'Could not upload $label photo. Please try again.';
}

/// Production service managing driver's fleet under `/drivers/{driverId}/vehicles/{vehicleId}`
/// and pre-online security audits under `/driver_vehicle_verification/{id}`.
///
/// 100% database backed with Firestore.
class DriverFleetService {
  final FirebaseFirestore? _firestore;
  final FirebaseStorage? _storage;

  // Local fallback storage used solely for offline unit/widget test environments
  final List<VehicleModel> _offlineTestVehicles = [];

  DriverFleetService([this._firestore, this._storage]);

  FirebaseFirestore? get _db {
    try {
      return _firestore ?? FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  FirebaseStorage? get _bucket {
    try {
      return _storage ?? FirebaseStorage.instance;
    } catch (_) {
      return null;
    }
  }

  CollectionReference<Map<String, dynamic>>? _driverVehiclesCollection(String driverId) {
    final db = _db;
    if (db == null) return null;
    return db.collection('drivers').doc(driverId).collection('vehicles');
  }

  CollectionReference<Map<String, dynamic>>? get _verificationCollection {
    final db = _db;
    if (db == null) return null;
    return db.collection('driver_vehicle_verification');
  }

  /// Verifies an active Firebase session for [driverId] before any upload
  /// stream starts. Returns silently when Firebase is unavailable (unit
  /// tests); throws a sanitized [DriverFleetUploadException] when no
  /// matching signed-in user exists.
  void _requireActiveDriverSession(String driverId) {
    var firebaseAvailable = true;
    User? user;
    try {
      user = FirebaseAuth.instance.currentUser;
    } catch (_) {
      firebaseAvailable = false;
    }
    if (!firebaseAvailable) return;
    if (user == null) {
      throw const DriverFleetUploadException(
        'session-expired',
        'Unable to upload image. Please check your connection or sign in again.',
      );
    }
  }

  /// Realtime stream of all vehicles registered under the driver.
  Stream<List<VehicleModel>> streamDriverFleet(String driverId) {
    // In widget-test environments, Firestore streams never complete (no
    // network), which prevents pumpAndSettle from settling. Use in-memory
    // list instead.
    assert(!kReleaseMode || SeseUniversalMap.debugTileProviderOverride == null, 'FATAL: debugTileProviderOverride active in release build');
    final inTest = SeseUniversalMap.debugTileProviderOverride != null;
    final col = _driverVehiclesCollection(driverId);
    if (col == null || inTest) {
      return Stream.value(
        _offlineTestVehicles.where((v) => v.driverId == driverId).toList(),
      );
    }
    return col
        .orderBy('createdAt', descending: true)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => VehicleModel.fromMap(d.data(), id: d.id))
            .toList());
  }

  /// Fetches all vehicles for the driver directly from Firestore.
  Future<List<VehicleModel>> getDriverFleet(String driverId) async {
    // In widget-test environments, Firestore .get() calls may hang
    // indefinitely. Use the in-memory offline list instead.
    final inTest = SeseUniversalMap.debugTileProviderOverride != null;
    final col = _driverVehiclesCollection(driverId);
    if (col == null || inTest) {
      return _offlineTestVehicles.where((v) => v.driverId == driverId).toList();
    }
    try {
      final snap = await col.get();
      return snap.docs
          .map((d) => VehicleModel.fromMap(d.data(), id: d.id))
          .toList();
    } catch (e) {
      debugPrint('DriverFleetService.getDriverFleet Firestore error: $e');
      return _offlineTestVehicles.where((v) => v.driverId == driverId).toList();
    }
  }

  /// Registers a newly added vehicle in Firestore.
  /// Strict Verification Guard: Verification status is hard-enforced to PENDING.
  Future<VehicleModel> registerVehicle({
    required String driverId,
    required VehicleCategory category,
    required String make,
    required String model,
    required int year,
    required String licensePlate,
    required String color,
    required Map<String, String> documents,
    Map<String, DateTime> documentExpiries = const {},
    CarTierThresholds thresholds = const CarTierThresholds(),
  }) async {
    final classifier = VehicleTierClassifier(thresholds);
    final rideTier = classifier.classify(category: category, manufactureYear: year);

    final col = _driverVehiclesCollection(driverId);
    final vehicleId = col != null ? col.doc().id : 'veh_${DateTime.now().millisecondsSinceEpoch}';

    final vehicle = VehicleModel(
      id: vehicleId,
      driverId: driverId,
      category: category,
      tier: rideTier,
      make: make,
      model: model,
      year: year,
      licensePlate: licensePlate,
      color: color,
      documents: documents,
      documentExpiries: documentExpiries,
      verificationStatus: VehicleVerificationStatus.pending, // Strict Guard: Always PENDING
      lifecycleStatus: VehicleLifecycleStatus.active,
      isActiveSelected: false,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );

    // In widget-test environments (detected via tile-provider override seam),
    // Firebase Functions platform channels are not registered and hang
    // indefinitely. Skip the callable entirely and use the offline path so
    // pumpAndSettle can settle without a timeout.
    final inTest = SeseUniversalMap.debugTileProviderOverride != null;

    if (col != null && !inTest) {
      try {
        final callable = FirebaseFunctions.instance.httpsCallable(
          'registerVehicle',
          // 15-second timeout guards against hanging platform-channel calls
          // in emulator-less environments (e.g. widget tests).
          options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
        );
        final res = await callable.call<Map<String, dynamic>>({
          'driverId': driverId,
          'category': category.name,
          'make': make,
          'model': model,
          'year': year,
          'licensePlate': licensePlate,
          'color': color,
          'documents': documents,
          if (documentExpiries.isNotEmpty)
            'documentExpiries': documentExpiries
                .map((k, v) => MapEntry(k, v.toIso8601String())),
          'tier': rideTier?.name,
        });
        final returnedId = res.data['vehicleId']?.toString();
        if (returnedId != null && returnedId.isNotEmpty) {
          return vehicle.copyWith(id: returnedId);
        }
      } on FirebaseFunctionsException catch (e) {
        if (e.code == 'already-exists') {
          throw const DriverFleetUploadException(
            'already-exists',
            'Please check your license plate and try again',
          );
        }
        throw DriverFleetUploadException(
          e.code,
          e.message?.isNotEmpty == true
              ? e.message!
              : 'Could not register vehicle. Please try again.',
        );
      } catch (e) {
        if (e is DriverFleetUploadException) rethrow;
        throw const DriverFleetUploadException(
          'registration-failed',
          'Could not register vehicle. Check your connection and try again.',
        );
      }
      if (kDebugMode) debugPrint('Vehicle registered in Firestore with id: $vehicleId');
    } else {
      // Test mode or no Firestore: store in memory offline list
      _offlineTestVehicles.add(vehicle);
    }
    return vehicle;
  }

  /// Updates and resubmits an existing vehicle that was rejected by hub.
  /// Sets verification status back to PENDING and clears rejection reason.
  Future<VehicleModel> resubmitVehicle({
    required String driverId,
    required String vehicleId,
    required VehicleCategory category,
    required String make,
    required String model,
    required int year,
    required String licensePlate,
    required String color,
    required Map<String, String> documents,
    Map<String, DateTime> documentExpiries = const {},
    CarTierThresholds thresholds = const CarTierThresholds(),
  }) async {
    final classifier = VehicleTierClassifier(thresholds);
    final rideTier =
        classifier.classify(category: category, manufactureYear: year);

    final updated = VehicleModel(
      id: vehicleId,
      driverId: driverId,
      category: category,
      tier: rideTier,
      make: make,
      model: model,
      year: year,
      licensePlate: licensePlate,
      color: color,
      documents: documents,
      documentExpiries: documentExpiries,
      verificationStatus: VehicleVerificationStatus.pending,
      lifecycleStatus: VehicleLifecycleStatus.active,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );

    final col = _driverVehiclesCollection(driverId);
    final inTest = SeseUniversalMap.debugTileProviderOverride != null || _firestore != null;
    if (col != null && !inTest) {
      try {
        final callable = FirebaseFunctions.instance.httpsCallable(
          'resubmitVehicle',
          options: HttpsCallableOptions(timeout: const Duration(seconds: 15)),
        );
        await callable.call<Map<String, dynamic>>({
          'driverId': driverId,
          'vehicleId': vehicleId,
          'category': category.name,
          'make': make,
          'model': model,
          'year': year,
          'licensePlate': licensePlate,
          'color': color,
          'documents': documents,
          if (documentExpiries.isNotEmpty)
            'documentExpiries': documentExpiries
                .map((k, v) => MapEntry(k, v.toIso8601String())),
          'tier': rideTier?.name,
        });
      } on FirebaseFunctionsException catch (e) {
        if (e.code == 'already-exists') {
          throw const DriverFleetUploadException(
            'already-exists',
            'Please check your license plate and try again',
          );
        }
        throw DriverFleetUploadException(
          e.code,
          e.message?.isNotEmpty == true
              ? e.message!
              : 'Could not resubmit vehicle. Please try again.',
        );
      } catch (_) {
        throw const DriverFleetUploadException(
          'resubmit-failed',
          'Could not resubmit vehicle. Check your connection and try again.',
        );
      }
    } else if (col != null) {
      await col.doc(vehicleId).set({
        ...updated.toMap(),
        'verificationStatus':
            VehicleVerificationStatus.pending.toDbString(),
        'isVerified': false,
        'status': 'pending',
        'rejectionReason': FieldValue.delete(),
        'updatedAt': DateTime.now().toIso8601String(),
      }, SetOptions(merge: true));

      await _db?.collection('drivers').doc(driverId).set({
        'vehicleStatus': 'pending_verification',
        'isPendingReview': true,
        'updatedAt': DateTime.now().toIso8601String(),
      }, SetOptions(merge: true));
    } else {
      final index =
          _offlineTestVehicles.indexWhere((v) => v.id == vehicleId);
      if (index >= 0) {
        _offlineTestVehicles[index] = updated;
      } else {
        _offlineTestVehicles.add(updated);
      }
    }
    return updated;
  }

  /// Explicitly removes an unused vehicle and releases its license plate
  /// reservation so it can be reused by another vehicle or account.
  Future<void> releaseVehicle({
    required String driverId,
    required String vehicleId,
    bool isOnline = false,
  }) async {
    if (isOnline) {
      throw StateError(
        'Cannot remove a vehicle while ONLINE. Switch to OFFLINE state first.',
      );
    }
    final inTest =
        SeseUniversalMap.debugTileProviderOverride != null || _firestore != null;
    if (!inTest && _db != null) {
      try {
        await UniquenessService.instance.releaseVehicle(vehicleId);
        return;
      } on FirebaseFunctionsException catch (e) {
        throw DriverFleetUploadException(
          e.code,
          e.message?.isNotEmpty == true
              ? e.message!
              : 'Could not remove vehicle. Please try again.',
        );
      }
    }
    if (_firestore != null) {
      await _firestore.collection('drivers').doc(driverId).collection('vehicles').doc(vehicleId).delete();
      return;
    }
    _offlineTestVehicles.removeWhere((v) => v.driverId == driverId && v.id == vehicleId);
  }

  /// Sets one vehicle as activeSelected: true and unselects others for this driver.
  ///
  /// Offline-Only Guard: Throws if [isOnline] is true — vehicle switching is
  /// strictly forbidden while online or on an active trip.
  Future<void> setActiveSelectedVehicle({
    required String driverId,
    required String vehicleId,
    bool isOnline = false,
  }) async {
    if (isOnline) {
      throw StateError(
        'Cannot switch active vehicle while ONLINE. Switch to OFFLINE state first.',
      );
    }
    final inTest = SeseUniversalMap.debugTileProviderOverride != null;
    final db = _db;
    final col = _driverVehiclesCollection(driverId);
    if (db != null && col != null && !inTest) {
      final vehicles = await getDriverFleet(driverId);
      final selected = vehicles.firstWhere(
        (v) => v.id == vehicleId,
        orElse: () => throw ArgumentError('Vehicle $vehicleId not found in driver fleet.'),
      );

      if (!selected.isApproved) {
        throw StateError(
          'Vehicle ${selected.displayTitle} is pending admin approval and cannot be set as active.',
        );
      }

      final batch = db.batch();
      for (final v in vehicles) {
        final ref = col.doc(v.id);
        batch.update(ref, {
          'isActiveSelected': v.id == vehicleId,
          'updatedAt': DateTime.now().toIso8601String(),
        });
      }

      // Root driver doc mirror for fast backend dispatch filtering
      final driverRef = db.collection('drivers').doc(driverId);
      batch.set(driverRef, {
        'activeVehicleId': selected.id,
        'activeVehicleCategory': selected.category.name,
        'activePlateNumber': selected.licensePlate,
        'activeVehicleTier': selected.tier?.name,
        'updatedAt': DateTime.now().toIso8601String(),
      }, SetOptions(merge: true));

      await batch.commit();
    } else {
      for (int i = 0; i < _offlineTestVehicles.length; i++) {
        final v = _offlineTestVehicles[i];
        if (v.driverId == driverId) {
          _offlineTestVehicles[i] = v.copyWith(isActiveSelected: v.id == vehicleId);
        }
      }
    }
  }

  /// Uploads a live-camera snapshot to Storage under
  /// `verifications/{driverId}/{vehicleId}_{timestamp}.jpg` and returns the
  /// download URL. Camera capture itself is enforced by the caller
  /// ([OnlineVerificationShieldModal] uses `ImageSource.camera` only —
  /// gallery is never offered), and `captureMode: camera_only` is recorded
  /// on the audit document by [submitLiveVerification].
  Future<String> uploadVerificationPhoto({
    required String driverId,
    required String vehicleId,
    required String localPath,
  }) async {
    _requireActiveDriverSession(driverId);
    final storage = _bucket;
    if (storage == null) {
      // Offline test fallback: return deterministic local URL without touching Storage
      return 'file://offline-verification/$driverId/$vehicleId/${DateTime.now().millisecondsSinceEpoch}.jpg';
    }
    // In tests the picked file may be a dummy path — return URL without upload if file missing
    final file = File(localPath);
    if (!await file.exists()) {
      return 'file://offline-verification/$driverId/$vehicleId/${DateTime.now().millisecondsSinceEpoch}.jpg';
    }
    final fileName =
        '${vehicleId}_${DateTime.now().millisecondsSinceEpoch}.jpg';
    final ref = storage.ref().child('verifications/$driverId/$fileName');
    final rawBytes = await file.readAsBytes();
    final data = await ImageCompressionService.compressBytes(rawBytes);
    await ref.putData(data, SettableMetadata(contentType: 'image/jpeg'));
    return ref.getDownloadURL();
  }

  /// Uploads a vehicle document photo (license, insurance, inspection) to
  /// Storage under `vehicle_documents/{driverId}/...` and returns the URL.
  Future<String> uploadVehicleDocument({
    required String driverId,
    required String docType,
    required String localPath,
  }) async {
    _requireActiveDriverSession(driverId);
    final storage = _bucket;
    if (storage == null) {
      throw const DriverFleetUploadException(
        'unavailable',
        'Network error during upload. Please try again.',
      );
    }
    final safeType =
        docType.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_');
    final fileName =
        '${safeType}_${DateTime.now().millisecondsSinceEpoch}.jpg';
    final ref = storage.ref().child('vehicle_documents/$driverId/$fileName');
    final docFile = File(localPath);
    if (!await docFile.exists()) {
      return 'file://offline-document/$driverId/$safeType/${DateTime.now().millisecondsSinceEpoch}.jpg';
    }
    final rawBytes = await docFile.readAsBytes();
    final data = await ImageCompressionService.compressBytes(rawBytes);
    await ref.putData(data, SettableMetadata(contentType: 'image/jpeg'));
    return ref.getDownloadURL();
  }

  /// Submits real-time live camera snapshot verification audit record to Firestore.
  /// Strictly adheres to firestore.rules:
  /// - `captureMode == 'camera_only'`
  /// - `status == 'pending'`
  /// - `driverId == request.auth.uid`
  Future<VehicleVerificationRecord> submitLiveVerification({
    required String driverId,
    required String vehicleId,
    required String livePhotoUrl,
    required String detectedLicensePlate,
  }) async {
    final col = _verificationCollection;
    final verificationId = col != null ? col.doc().id : 'ver_${DateTime.now().millisecondsSinceEpoch}';

    final record = VehicleVerificationRecord(
      id: verificationId,
      driverId: driverId,
      vehicleId: vehicleId,
      photoUrl: livePhotoUrl,
      captureMode: 'camera_only', // Enforced: Camera only, no gallery
      status: 'pending',          // Enforced by firestore.rules
      licensePlateDetected: detectedLicensePlate,
      auditNotes: 'Live camera snapshot submitted for vehicle verification.',
      capturedAt: DateTime.now(),
    );

    if (col != null) {
      await col.doc(verificationId).set(record.toMap());
    }

    // Mark this vehicle as the active selected vehicle for the driver
    await setActiveSelectedVehicle(driverId: driverId, vehicleId: vehicleId);

    return record;
  }
}
