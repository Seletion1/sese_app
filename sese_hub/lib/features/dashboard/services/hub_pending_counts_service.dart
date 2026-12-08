import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:sese_core/sese_core.dart';
import '../../verification/services/fleet_repository.dart';

/// Centralized real-time pending queue & review count service for SeSe Hub.
///
/// Streams live counts for pending items across all verification desks,
/// requests, and approval pipelines. Handles error states gracefully by
/// returning 0 or cached counts.
class HubPendingCountsService {
  final FirebaseFirestore? _db;
  final FleetRepository? _fleetRepository;

  static HubPendingCountsService? _instance;

  factory HubPendingCountsService({FirebaseFirestore? firestore}) {
    if (firestore != null) {
      return HubPendingCountsService._(
        firestore: firestore,
        fleetRepository: FleetRepository(firestore),
      );
    }
    try {
      _instance ??= HubPendingCountsService._(
        firestore: FirebaseFirestore.instance,
        fleetRepository: FleetRepository(FirebaseFirestore.instance),
      );
      return _instance!;
    } catch (_) {
      // Fallback for widget tests where Firebase is uninitialized.
      return HubPendingCountsService._(
        firestore: null,
        fleetRepository: null,
      );
    }
  }

  HubPendingCountsService._({
    FirebaseFirestore? firestore,
    FleetRepository? fleetRepository,
  })  : // ignore: prefer_initializing_formals
        _db = firestore,
        // ignore: prefer_initializing_formals
        _fleetRepository = fleetRepository;

  /// Stream of pending vehicle registration counts.
  Stream<int> get pendingVehiclesCountStream {
    final repo = _fleetRepository;
    if (repo == null) return Stream.value(0);
    try {
      return repo
          .pendingVehiclesStream()
          .map((list) => list.length)
          .handleError((e) {
        debugPrint('HubPendingCountsService: pendingVehiclesStream error: $e');
        return 0;
      });
    } catch (_) {
      return Stream.value(0);
    }
  }

  /// Stream of pending driver KYC approval counts (deduplicated).
  Stream<int> get pendingDriverKycCountStream {
    final db = _db;
    if (db == null) return Stream.value(0);
    try {
      final s1 = db
          .collection('drivers')
          .where('profileStatus', isEqualTo: 'pending_verification')
          .snapshots();
      final s2 = db
          .collection('drivers')
          .where('isPendingReview', isEqualTo: true)
          .snapshots();
      final s3 = db
          .collection('drivers')
          .where(DriverVerification.fieldStatus, whereIn: [
            DriverVerification.pending,
            DriverVerification.pendingReview,
            'submitted',
            DriverVerification.pendingOnboarding,
            'PENDING',
          ])
          .snapshots();
      final s4 = db
          .collection('drivers')
          .where(DriverVerification.fieldIsPendingPhotoReview, isEqualTo: true)
          .snapshots();
      final s5 = db
          .collection('drivers')
          .where('isPendingProfileUpdate', isEqualTo: true)
          .snapshots();
      final s6 = db
          .collection('drivers')
          .where('hasPendingProfileEdit', isEqualTo: true)
          .snapshots();

      late StreamController<int> controller;
      Map<String, Map<String, dynamic>> map1 = {};
      Map<String, Map<String, dynamic>> map2 = {};
      Map<String, Map<String, dynamic>> map3 = {};
      Map<String, Map<String, dynamic>> map4 = {};
      Map<String, Map<String, dynamic>> map5 = {};
      Map<String, Map<String, dynamic>> map6 = {};

      StreamSubscription? sub1;
      StreamSubscription? sub2;
      StreamSubscription? sub3;
      StreamSubscription? sub4;
      StreamSubscription? sub5;
      StreamSubscription? sub6;

      void emit() {
        final combined = <String, Map<String, dynamic>>{};
        for (final entry in [
          ...map1.entries,
          ...map2.entries,
          ...map3.entries,
          ...map4.entries,
          ...map5.entries,
          ...map6.entries,
        ]) {
          if (!DriverVerification.isPendingDriverKycDoc(entry.value)) {
            continue;
          }
          combined[entry.key] = entry.value;
        }
        if (!controller.isClosed) {
          controller.add(combined.length);
        }
      }

      controller = StreamController<int>.broadcast(
        onListen: () {
          sub1 = s1.listen(
            (snap) {
              map1 = {for (final d in snap.docs) d.id: d.data()};
              emit();
            },
            onError: (_) {},
          );
          sub2 = s2.listen(
            (snap) {
              map2 = {for (final d in snap.docs) d.id: d.data()};
              emit();
            },
            onError: (_) {},
          );
          sub3 = s3.listen(
            (snap) {
              map3 = {for (final d in snap.docs) d.id: d.data()};
              emit();
            },
            onError: (_) {},
          );
          sub4 = s4.listen(
            (snap) {
              map4 = {for (final d in snap.docs) d.id: d.data()};
              emit();
            },
            onError: (_) {},
          );
          sub5 = s5.listen(
            (snap) {
              map5 = {for (final d in snap.docs) d.id: d.data()};
              emit();
            },
            onError: (_) {},
          );
          sub6 = s6.listen(
            (snap) {
              map6 = {for (final d in snap.docs) d.id: d.data()};
              emit();
            },
            onError: (_) {},
          );
        },
        onCancel: () {
          sub1?.cancel();
          sub2?.cancel();
          sub3?.cancel();
          sub4?.cancel();
          sub5?.cancel();
          sub6?.cancel();
        },
      );

      return controller.stream;
    } catch (_) {
      return Stream.value(0);
    }
  }

  /// Stream of pending customer KYC & profile-photo approval counts (deduplicated).
  Stream<int> get pendingCustomerKycCountStream {
    final db = _db;
    if (db == null) return Stream.value(0);
    try {
      final kycStream = db
          .collection('users')
          .where(CustomerVerification.fieldStatus, whereIn: [
            CustomerVerification.pendingReview,
            CustomerVerification.pending,
          ])
          .snapshots();
      final photoStream = db
          .collection('users')
          .where('isPendingPhotoReview', isEqualTo: true)
          .snapshots();
      final editStream1 = db
          .collection('users')
          .where('isPendingProfileUpdate', isEqualTo: true)
          .snapshots();
      final editStream2 = db
          .collection('users')
          .where('hasPendingProfileEdit', isEqualTo: true)
          .snapshots();

      late StreamController<int> controller;
      Set<String> kycIds = {};
      Set<String> photoIds = {};
      Set<String> editIds1 = {};
      Set<String> editIds2 = {};
      StreamSubscription? sub1;
      StreamSubscription? sub2;
      StreamSubscription? sub3;
      StreamSubscription? sub4;

      void emit() {
        if (!controller.isClosed) {
          controller.add({...kycIds, ...photoIds, ...editIds1, ...editIds2}.length);
        }
      }

      controller = StreamController<int>.broadcast(
        onListen: () {
          sub1 = kycStream.listen(
            (snap) {
              kycIds = snap.docs.map((d) => d.id).toSet();
              emit();
            },
            onError: (_) {},
          );
          sub2 = photoStream.listen(
            (snap) {
              photoIds = snap.docs.map((d) => d.id).toSet();
              emit();
            },
            onError: (_) {},
          );
          sub3 = editStream1.listen(
            (snap) {
              editIds1 = snap.docs.map((d) => d.id).toSet();
              emit();
            },
            onError: (_) {},
          );
          sub4 = editStream2.listen(
            (snap) {
              editIds2 = snap.docs.map((d) => d.id).toSet();
              emit();
            },
            onError: (_) {},
          );
        },
        onCancel: () {
          sub1?.cancel();
          sub2?.cancel();
          sub3?.cancel();
          sub4?.cancel();
        },
      );

      return controller.stream;
    } catch (_) {
      return Stream.value(0);
    }
  }

  /// Stream of pending user onboarding counts.
  Stream<int> get pendingUserOnboardingCountStream {
    final db = _db;
    if (db == null) return Stream.value(0);
    try {
      return db
          .collection('users')
          .where('customerVerificationStatus', whereIn: ['pending', 'pending_verification'])
          .snapshots()
          .map((snap) => snap.docs.length)
          .handleError((_) => 0);
    } catch (_) {
      return Stream.value(0);
    }
  }

  /// Stream of pending agent application counts ("Work With Us").
  Stream<int> get pendingAgentApplicationsCountStream {
    final db = _db;
    if (db == null) return Stream.value(0);
    try {
      return db
          .collection('agent_applications')
          .where('status', isEqualTo: 'pending')
          .snapshots()
          .map((snap) => snap.docs.length)
          .handleError((_) => 0);
    } catch (_) {
      return Stream.value(0);
    }
  }

  /// Stream of pending support chat counts awaiting an agent.
  Stream<int> get pendingSupportChatsCountStream {
    final db = _db;
    if (db == null) return Stream.value(0);
    try {
      return db
          .collection('support_chats')
          .where('status', isEqualTo: 'pending_agent')
          .snapshots()
          .map((snap) => snap.docs.length)
          .handleError((_) => 0);
    } catch (_) {
      return Stream.value(0);
    }
  }

  /// Stream of pending low-rating review counts (1 or 2 star, reviewStatus == 'pending').
  Stream<int> get pendingLowRatingsCountStream {
    final db = _db;
    if (db == null) return Stream.value(0);
    try {
      return db
          .collection('low_rating_reviews')
          .where('reviewStatus', isEqualTo: 'pending')
          .snapshots()
          .map((snap) => snap.docs.length)
          .handleError((_) => 0);
    } catch (_) {
      return Stream.value(0);
    }
  }


  /// Combined total pending count for the Fleet & Security module
  /// (Pending Vehicles + Driver KYC + Customer KYC).
  Stream<int> get fleetTotalPendingCountStream {
    late StreamController<int> controller;
    int c1 = 0;
    int c2 = 0;
    int c3 = 0;

    StreamSubscription? sub1;
    StreamSubscription? sub2;
    StreamSubscription? sub3;

    void emit() {
      if (!controller.isClosed) {
        controller.add(c1 + c2 + c3);
      }
    }

    controller = StreamController<int>.broadcast(
      onListen: () {
        sub1 = pendingVehiclesCountStream.listen((n) {
          c1 = n;
          emit();
        });
        sub2 = pendingDriverKycCountStream.listen((n) {
          c2 = n;
          emit();
        });
        sub3 = pendingCustomerKycCountStream.listen((n) {
          c3 = n;
          emit();
        });
      },
      onCancel: () {
        sub1?.cancel();
        sub2?.cancel();
        sub3?.cancel();
      },
    );

    return controller.stream;
  }

  /// Combined total pending count for the User Onboarding module
  /// (Pending User Onboarding + Agent Applications).
  Stream<int> get onboardingTotalPendingCountStream {
    late StreamController<int> controller;
    int c1 = 0;
    int c2 = 0;

    StreamSubscription? sub1;
    StreamSubscription? sub2;

    void emit() {
      if (!controller.isClosed) {
        controller.add(c1 + c2);
      }
    }

    controller = StreamController<int>.broadcast(
      onListen: () {
        sub1 = pendingUserOnboardingCountStream.listen((n) {
          c1 = n;
          emit();
        });
        sub2 = pendingAgentApplicationsCountStream.listen((n) {
          c2 = n;
          emit();
        });
      },
      onCancel: () {
        sub1?.cancel();
        sub2?.cancel();
      },
    );

    return controller.stream;
  }

  /// Helper utility combining multiple integer count streams into a single sum stream.
  static Stream<int> combineStreams(Iterable<Stream<int>> streams) {
    final list = streams.toList();
    if (list.isEmpty) return Stream.value(0);
    if (list.length == 1) return list.first;

    late StreamController<int> controller;
    final counts = List<int>.filled(list.length, 0);
    final subs = <StreamSubscription>[];

    void emit() {
      if (!controller.isClosed) {
        controller.add(counts.fold(0, (acc, c) => acc + c));
      }
    }

    controller = StreamController<int>.broadcast(
      onListen: () {
        for (int i = 0; i < list.length; i++) {
          final index = i;
          subs.add(list[index].listen((val) {
            counts[index] = val;
            emit();
          }, onError: (_) {}));
        }
      },
      onCancel: () {
        for (final sub in subs) {
          sub.cancel();
        }
        subs.clear();
      },
    );

    return controller.stream;
  }
}
