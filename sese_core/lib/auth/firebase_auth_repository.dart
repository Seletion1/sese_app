import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:google_sign_in/google_sign_in.dart';

import 'auth_repository.dart';
import '../models/driver_verification.dart';
import '../models/user_model.dart';
import '../models/user_role.dart';
import '../services/awareness_tooltip_service.dart';
import '../services/call/call_service_manager.dart';
import '../services/local_cache_service.dart';
import '../services/push_notification_service.dart';
import '../services/uniqueness_service.dart';

/// Production [AuthRepository] backed by Firebase Auth + Cloud Firestore.
///
/// Role resolution order for an authenticated [fb.User]:
/// 1. Check `users/{uid}` — customer / driver accounts self-registered in sese_ride.
/// 2. Check `drivers/{uid}` — legacy driver documents.
/// 3. Check Firebase ID-token custom claims (`admin`, `role` claims set by Cloud Functions).
/// 4. Check `admin_users/{email}` — hub staff provisioned via sese_hub.
/// 5. Default -> [UserRole.customer].
class FirebaseAuthRepository implements AuthRepository {
  /// Default Web OAuth Client ID associated with the `sese-ride` Firebase project.
  /// Required by Google Play Services on Android to return an OpenID Connect `idToken`.
  static const String defaultServerClientId =
      '618721373016-qdc6er01skjqubo6edrqpn9d6gcjr778.apps.googleusercontent.com';

  final fb.FirebaseAuth? _authExplicit;
  final FirebaseFirestore? _firestoreExplicit;
  final GoogleSignIn? _googleSignInExplicit;
  final String? _serverClientId;

  /// Whether this repository is running inside `sese_hub`.
  ///
  /// When `false` (the default — `sese_ride`), the `admin_users` Firestore
  /// lookup is skipped entirely so regular customers / drivers never trigger
  /// a PERMISSION_DENIED on that hub-only collection.
  final bool isHubApp;

  UserRole _pendingSelectedRole = UserRole.customer;

  @override
  void setPendingSelectedRole(UserRole role) {
    _pendingSelectedRole = role;
  }

  FirebaseAuthRepository({
    fb.FirebaseAuth? auth,
    FirebaseFirestore? firestore,
    GoogleSignIn? googleSignIn,
    String? serverClientId,
    this.isHubApp = false,
  })  : _authExplicit = auth,
        _firestoreExplicit = firestore,
        _googleSignInExplicit = googleSignIn,
        _serverClientId = serverClientId ?? defaultServerClientId;

  fb.FirebaseAuth? get _auth {
    try {
      return _authExplicit ?? fb.FirebaseAuth.instance;
    } catch (_) {
      return null;
    }
  }

  FirebaseFirestore? get _firestore {
    try {
      return _firestoreExplicit ?? FirebaseFirestore.instance;
    } catch (_) {
      return null;
    }
  }

  GoogleSignIn get _googleSignIn =>
      _googleSignInExplicit ??
      GoogleSignIn(
        serverClientId: _serverClientId,
        clientId: kIsWeb ? _serverClientId : null,
      );

  // ─── AuthRepository ───────────────────────────────────────────────────────

  @override
  Stream<AppUser?> get authStateChanges {
    final auth = _auth;
    if (auth == null) return const Stream.empty();

    return auth.authStateChanges().asyncMap((firebaseUser) async {
      if (firebaseUser == null) return null;
      try {
        final user = await _fetchAppUser(firebaseUser);
        LocalCacheService.instance.setJsonMap(
          'cached_app_user_${firebaseUser.uid}',
          user.toMap(),
        );
        return user;
      } catch (e) {
        debugPrint('FirebaseAuthRepository.authStateChanges error: $e');
        final cached = LocalCacheService.instance.getJsonMap(
          'cached_app_user_${firebaseUser.uid}',
        );
        if (cached != null) {
          try {
            return AppUser.fromMap(cached);
          } catch (_) {}
        }
        return null;
      }
    });
  }

  @override
  Future<AppUser> signInWithEmailPassword({
    required String email,
    required String password,
    UserRole? selectedRole,
  }) async {
    final auth = _auth;
    if (auth == null) {
      throw fb.FirebaseAuthException(
        code: 'firebase-uninitialized',
        message: 'App services are still initializing. Please try again in a moment.',
      );
    }
    final trimmedEmail = email.trim();
    if (trimmedEmail.isEmpty || password.isEmpty) {
      throw fb.FirebaseAuthException(
        code: 'invalid-credential',
        message: 'Please provide both email and password.',
      );
    }
    try {
      final credential = await auth.signInWithEmailAndPassword(
        email: trimmedEmail,
        password: password,
      );
      final user = credential.user;
      if (user == null) {
        throw fb.FirebaseAuthException(
          code: 'user-not-found',
          message: 'Unable to retrieve user account after sign in.',
        );
      }
      return await _fetchAppUser(user, selectedRole: selectedRole);
    } on fb.FirebaseAuthException {
      rethrow;
    } on PlatformException catch (e) {
      debugPrint(
        'FirebaseAuthRepository.signInWithEmailPassword platform error: '
        '${e.code} (${e.message})',
      );
      throw fb.FirebaseAuthException(
        code: e.code.isNotEmpty ? e.code : 'channel-error',
        message: e.message ?? 'Authentication channel error.',
      );
    } catch (e) {
      debugPrint('FirebaseAuthRepository.signInWithEmailPassword unexpected error: $e');
      if (e is fb.FirebaseAuthException) rethrow;
      throw fb.FirebaseAuthException(
        code: 'channel-error',
        message: e.toString(),
      );
    }
  }

  @override
  Future<AppUser> signInWithGoogle({UserRole? selectedRole}) async {
    final auth = _auth;
    if (auth == null) {
      throw fb.FirebaseAuthException(code: 'firebase-uninitialized');
    }
    final firebaseUser = await _authenticateWithGoogle(auth);
    final appUser =
        await _fetchAppUser(firebaseUser, selectedRole: selectedRole);
    // Synchronize the OAuth provider record — customer/driver collections
    // only (never mint a `users/{uid}` doc for hub staff from here).
    if (appUser.role == UserRole.customer ||
        appUser.role == UserRole.driver) {
      // ignore: discarded_futures
      _recordAuthProvider(firebaseUser.uid, appUser.role, 'google.com');
    }
    return appUser;
  }

  @override
  Future<bool> driverAccountExists(String uid) async {
    final firestore = _firestore;
    if (uid.isEmpty) return false;
    if (firestore == null) return false;
    try {
      final doc = await firestore.collection('drivers').doc(uid).get();
      return doc.exists;
    } catch (e) {
      debugPrint('FirebaseAuthRepository.driverAccountExists error: $e');
      return false;
    }
  }

  @override
  Future<AppUser> registerDriverWithGoogle() async {
    final auth = _auth;
    final firestore = _firestore;
    if (auth == null || firestore == null) {
      throw fb.FirebaseAuthException(code: 'firebase-uninitialized');
    }
    final firebaseUser = await _authenticateWithGoogle(auth);

    // Existing driver account -> return it unchanged (never overwrite
    // submitted onboarding / hub approval flags).
    try {
      final existing =
          await firestore.collection('drivers').doc(firebaseUser.uid).get();
      if (existing.exists && existing.data() != null) {
        final data = Map<String, dynamic>.from(existing.data()!);
        data['uid'] = firebaseUser.uid;
        data['email'] = firebaseUser.email ?? data['email'] ?? '';
        if ((data['displayName'] ?? '').toString().trim().isEmpty &&
            (firebaseUser.displayName ?? '').trim().isNotEmpty) {
          data['displayName'] = firebaseUser.displayName!.trim();
        }
        if ((data['phoneNumber'] ?? '').toString().trim().isEmpty &&
            (firebaseUser.phoneNumber ?? '').trim().isNotEmpty) {
          data['phoneNumber'] = firebaseUser.phoneNumber!.trim();
        }
        data.putIfAbsent('role', () => 'driver');
        data.putIfAbsent(
          'photoUrl',
          () => data['photoURL'] ?? firebaseUser.photoURL ?? '',
        );
        return AppUser.fromMap(data);
      }
    } catch (e) {
      debugPrint(
          'FirebaseAuthRepository.registerDriverWithGoogle read error: $e');
    }

    final now = DateTime.now();
    final rawEmail = (firebaseUser.email ?? '').trim();
    final displayName = (firebaseUser.displayName ?? '').trim();
    final parts =
        displayName.isNotEmpty ? displayName.split(RegExp(r'\s+')) : <String>[];
    final firstName = parts.isNotEmpty ? parts.first : '';
    final lastName = parts.length > 1 ? parts.sublist(1).join(' ') : '';
    final appUser = AppUser(
      uid: firebaseUser.uid,
      fullName: displayName.isNotEmpty ? displayName : rawEmail,
      email: rawEmail,
      phoneNumber: firebaseUser.phoneNumber ?? '',
      role: UserRole.driver,
      isActive: false,
      createdAt: firebaseUser.metadata.creationTime ?? now,
      photoUrl: firebaseUser.photoURL ?? '',
      verificationStatus: DriverVerification.pendingOnboarding,
    );
    final driverDoc = _buildSafeNewDriverDoc(
      uid: firebaseUser.uid,
      email: rawEmail,
      fullName: displayName.isNotEmpty ? displayName : rawEmail,
      firstName: firstName,
      lastName: lastName,
      phoneNumber: (firebaseUser.phoneNumber ?? '').trim(),
      photoUrl: (firebaseUser.photoURL ?? '').trim(),
      authProviders: const ['google.com'],
    );
    await firestore
        .collection('drivers')
        .doc(firebaseUser.uid)
        .set(driverDoc, SetOptions(merge: true));
    // Synchronize the OAuth provider record (profile fallback for later
    // email/password linkage and cross-surface method display).
    // ignore: discarded_futures
    _recordAuthProvider(firebaseUser.uid, UserRole.driver, 'google.com');
    return appUser;
  }

  /// Builds a `drivers/{uid}` creation payload that strictly respects
  /// `firestore.rules` `allow create` (omitting server-managed keys like
  /// `verificationStatus`, `averageRating`, `totalRatingSum`, `totalRatingCount`).
  Map<String, dynamic> _buildSafeNewDriverDoc({
    required String uid,
    required String email,
    required String fullName,
    required String firstName,
    required String lastName,
    String middleName = '',
    String phoneNumber = '',
    String photoUrl = '',
    List<String> authProviders = const [],
    String? initialVehicleType,
    String? licenseNo,
  }) {
    final trimmedEmail = email.trim();
    final trimmedPhone = phoneNumber.trim();
    return <String, dynamic>{
      'uid': uid,
      'email': trimmedEmail,
      'normalizedEmail': UniquenessService.normalizeEmail(trimmedEmail),
      'displayName': fullName.trim(),
      'fullName': fullName.trim().isNotEmpty ? fullName.trim() : trimmedEmail,
      'firstName': firstName.trim(),
      'middleName': middleName.trim(),
      'lastName': lastName.trim(),
      'photoUrl': photoUrl.trim(),
      'role': 'driver',
      if (authProviders.isNotEmpty) 'authProviders': authProviders,
      'profileStatus': DriverVerification.pendingOnboarding,
      'isPendingReview': false,
      DriverVerification.fieldProfileVerified: false,
      DriverVerification.fieldVehicleVerified: false,
      DriverVerification.fieldCanGoOnline: false,
      'isActive': false,
      if (trimmedPhone.isNotEmpty) 'phoneNumber': trimmedPhone,
      if (trimmedPhone.isNotEmpty) 'phoneNumberE164': trimmedPhone,
      if (initialVehicleType != null && initialVehicleType.trim().isNotEmpty)
        'initialVehicleType': initialVehicleType.trim(),
      if (licenseNo != null && licenseNo.trim().isNotEmpty)
        'licenseNo': licenseNo.trim(),
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    };
  }

  @override
  Future<AppUser> continueWithGoogle({
    UserRole? selectedRole,
    bool isSignUp = false,
  }) async {
    final auth = _auth;
    final firestore = _firestore;
    if (auth == null) {
      throw fb.FirebaseAuthException(code: 'firebase-uninitialized');
    }

    final effectiveRole = selectedRole ?? _pendingSelectedRole;
    _pendingSelectedRole = effectiveRole;

    final firebaseUser = await _authenticateWithGoogle(auth);
    final isDriver = effectiveRole == UserRole.driver;

    // ─── Unified Account Check (applies to both Sign In & Create Account) ───
    // If an account already exists in Firestore (by UID, linkedUid, email, or
    // server-side resolveUnifiedAccount), sign them in smoothly and record
    // google.com in authProviders without creating duplicates.
    if (firestore != null) {
      AppUser? existingAppUser;
      try {
        existingAppUser =
            await _fetchAppUser(firebaseUser, selectedRole: effectiveRole);
      } on fb.FirebaseAuthException catch (e) {
        if (e.code != 'driver-account-missing') rethrow;
      } catch (_) {}

      if (existingAppUser != null) {
        final driverDoc =
            await firestore.collection('drivers').doc(firebaseUser.uid).get();
        final userDoc =
            await firestore.collection('users').doc(firebaseUser.uid).get();
        bool docExists = (driverDoc.exists && driverDoc.data() != null) ||
            (userDoc.exists && userDoc.data() != null);
        if (!docExists &&
            firebaseUser.email != null &&
            firebaseUser.email!.trim().isNotEmpty) {
          try {
            final normEmail =
                UniquenessService.normalizeEmail(firebaseUser.email!.trim());
            final rawEmail = firebaseUser.email!.trim();
            final dQuery = await firestore
                .collection('drivers')
                .where('normalizedEmail', isEqualTo: normEmail)
                .limit(1)
                .get();
            final uQuery = await firestore
                .collection('users')
                .where('normalizedEmail', isEqualTo: normEmail)
                .limit(1)
                .get();
            docExists = dQuery.docs.isNotEmpty || uQuery.docs.isNotEmpty;
            if (!docExists) {
              final dRaw = await firestore
                  .collection('drivers')
                  .where('email', isEqualTo: rawEmail)
                  .limit(1)
                  .get();
              final uRaw = await firestore
                  .collection('users')
                  .where('email', isEqualTo: rawEmail)
                  .limit(1)
                  .get();
              docExists = dRaw.docs.isNotEmpty || uRaw.docs.isNotEmpty;
            }
          } catch (e) {
            debugPrint(
              'FirebaseAuthRepository.continueWithGoogle email lookup skipped: $e',
            );
          }
        }

        if (docExists || existingAppUser.uid != firebaseUser.uid) {
          // Preserve driver entry intent: if user chose Driver mode but only a
          // Customer profile existed, bootstrap a rules-compliant driver doc
          // and return a driver user in pending_onboarding so they are routed
          // smoothly into guided Driver Onboarding instead of Customer Mode.
          if (isDriver && existingAppUser.role != UserRole.driver) {
            final fullName = existingAppUser.fullName.trim().isNotEmpty
                ? existingAppUser.fullName.trim()
                : (firebaseUser.displayName ?? firebaseUser.email ?? '').trim();
            final nameParts = fullName.isNotEmpty
                ? fullName.split(RegExp(r'\s+'))
                : <String>[];
            final fName = nameParts.isNotEmpty ? nameParts.first : '';
            final lName =
                nameParts.length > 1 ? nameParts.sublist(1).join(' ') : '';
            final driverDocData = _buildSafeNewDriverDoc(
              uid: firebaseUser.uid,
              email: firebaseUser.email ?? existingAppUser.email,
              fullName: fullName,
              firstName: fName,
              lastName: lName,
              phoneNumber: existingAppUser.phoneNumber.isNotEmpty
                  ? existingAppUser.phoneNumber
                  : (firebaseUser.phoneNumber ?? ''),
              photoUrl: existingAppUser.photoUrl.isNotEmpty
                  ? existingAppUser.photoUrl
                  : (firebaseUser.photoURL ?? ''),
              authProviders: const ['google.com'],
            );
            try {
              await firestore
                  .collection('drivers')
                  .doc(firebaseUser.uid)
                  .set(driverDocData, SetOptions(merge: true));
            } catch (e) {
              debugPrint(
                'FirebaseAuthRepository.continueWithGoogle driver bootstrap error: $e',
              );
            }
            final promotedDriver = AppUser(
              uid: firebaseUser.uid,
              fullName: fullName,
              email: firebaseUser.email ?? existingAppUser.email,
              phoneNumber: existingAppUser.phoneNumber.isNotEmpty
                  ? existingAppUser.phoneNumber
                  : (firebaseUser.phoneNumber ?? ''),
              role: UserRole.driver,
              isActive: false,
              createdAt: existingAppUser.createdAt,
              photoUrl: existingAppUser.photoUrl.isNotEmpty
                  ? existingAppUser.photoUrl
                  : (firebaseUser.photoURL ?? ''),
              verificationStatus: DriverVerification.pendingOnboarding,
            );
            LocalCacheService.instance.setJsonMap(
              'cached_app_user_${firebaseUser.uid}',
              promotedDriver.toMap(),
            );
            return promotedDriver;
          }

          debugPrint(
            'FirebaseAuthRepository.continueWithGoogle: Existing registered account '
            'recognized for ${firebaseUser.email} (role=${existingAppUser.role.name}, '
            'status=${existingAppUser.verificationStatus}).',
          );
          // ignore: discarded_futures
          _recordAuthProvider(
              existingAppUser.uid, existingAppUser.role, 'google.com');
          final fbPhoto = (firebaseUser.photoURL ?? '').trim();
          if (existingAppUser.photoUrl.trim().isEmpty && fbPhoto.isNotEmpty) {
            final col =
                existingAppUser.role == UserRole.driver ? 'drivers' : 'users';
            // ignore: discarded_futures
            firestore
                .collection(col)
                .doc(existingAppUser.uid)
                .set({'photoUrl': fbPhoto}, SetOptions(merge: true))
                .catchError((_) {});
            return existingAppUser.copyWith(photoUrl: fbPhoto);
          }
          return existingAppUser;
        }
      }
    }

    // ─── New Account Creation (smart auto-create on Sign In or Create Account) ───
    String firstName = '';
    String lastName = '';
    final displayName = firebaseUser.displayName?.trim() ?? '';
    if (displayName.isNotEmpty) {
      final parts = displayName.split(RegExp(r'\s+'));
      firstName = parts.first;
      if (parts.length > 1) {
        lastName = parts.sublist(1).join(' ');
      }
    }

    final rawEmail = (firebaseUser.email ?? '').trim();
    final normEmail = UniquenessService.normalizeEmail(rawEmail);

    String extractedPhone = (firebaseUser.phoneNumber ?? '').trim();
    if (extractedPhone.isEmpty) {
      for (final provider in firebaseUser.providerData) {
        final pPhone = (provider.phoneNumber ?? '').trim();
        if (pPhone.isNotEmpty) {
          extractedPhone = pPhone;
          break;
        }
      }
    }

    if (isDriver) {
      bool isNewDriver = false;
      if (firestore != null) {
        final driverDocRef =
            firestore.collection('drivers').doc(firebaseUser.uid);
        final existingDoc = await driverDocRef.get();
        isNewDriver = !existingDoc.exists;
        final existingData = existingDoc.data();

        final driverData = _buildSafeNewDriverDoc(
          uid: firebaseUser.uid,
          email: rawEmail,
          fullName: displayName.isNotEmpty ? displayName : rawEmail,
          firstName: firstName,
          middleName: (existingData?['middleName'] ?? '').toString(),
          lastName: lastName,
          phoneNumber: extractedPhone,
          photoUrl: firebaseUser.photoURL ?? '',
          authProviders: const ['google.com'],
        );
        if (existingDoc.exists) {
          driverData.remove('createdAt');
          driverData.remove('profileStatus');
          driverData.remove('isPendingReview');
          driverData.remove(DriverVerification.fieldProfileVerified);
          driverData.remove(DriverVerification.fieldVehicleVerified);
          driverData.remove(DriverVerification.fieldCanGoOnline);
          driverData.remove('isActive');
          driverData['authProviders'] = FieldValue.arrayUnion(['google.com']);
        }
        await driverDocRef.set(driverData, SetOptions(merge: true));
      }

      return AppUser(
        uid: firebaseUser.uid,
        fullName: displayName.isNotEmpty ? displayName : rawEmail,
        email: rawEmail,
        phoneNumber: extractedPhone,
        role: UserRole.driver,
        isActive: false,
        createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
        photoUrl: firebaseUser.photoURL ?? '',
        verificationStatus: DriverVerification.pendingOnboarding,
        isNewRegistration: isNewDriver,
      );
    } else {
      bool isNewCustomer = false;
      if (firestore != null) {
        final userDocRef =
            firestore.collection('users').doc(firebaseUser.uid);
        final existingDoc = await userDocRef.get();
        isNewCustomer = !existingDoc.exists;
        final existingData = existingDoc.data();

        final userData = <String, dynamic>{
          'uid': firebaseUser.uid,
          'email': rawEmail,
          'normalizedEmail': normEmail,
          'firstName': firstName,
          'middleName': existingData?['middleName'] ?? '',
          'lastName': lastName,
          'fullName': displayName.isNotEmpty ? displayName : rawEmail,
          'photoUrl': firebaseUser.photoURL ?? '',
          'role': 'customer',
          'authProviders': FieldValue.arrayUnion(['google.com']),
          'verificationStatus':
              existingData?['verificationStatus'] ?? 'unverified',
          'customerVerificationStatus':
              existingData?['customerVerificationStatus'] ?? 'unverified',
          'isPendingReview': existingData?['isPendingReview'] ?? false,
          'isProfileVerified': existingData?['isProfileVerified'] ?? false,
          'isVerifiedCustomer':
              existingData?['isVerifiedCustomer'] ?? false,
          'isActive': true,
          'createdAt':
              existingData?['createdAt'] ?? FieldValue.serverTimestamp(),
          'updatedAt': FieldValue.serverTimestamp(),
        };
        if (extractedPhone.isNotEmpty) {
          userData['phoneNumber'] = extractedPhone;
          userData['phoneNumberE164'] = extractedPhone;
        }
        await userDocRef.set(userData, SetOptions(merge: true));
      }

      return AppUser(
        uid: firebaseUser.uid,
        fullName: displayName.isNotEmpty ? displayName : rawEmail,
        email: rawEmail,
        phoneNumber: extractedPhone,
        role: UserRole.customer,
        isActive: true,
        createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
        photoUrl: firebaseUser.photoURL ?? '',
        isNewRegistration: isNewCustomer,
      );
    }
  }

  /// Signs in with an existing email + password and links a pending Google
  /// [AuthCredential] to that same Firebase Auth UID so both sign-in methods
  /// share one unified account.
  Future<AppUser> linkGoogleCredentialWithPassword({
    required String email,
    required String password,
    required fb.AuthCredential pendingCredential,
    UserRole? selectedRole,
  }) async {
    final auth = _auth;
    if (auth == null) {
      throw fb.FirebaseAuthException(
        code: 'firebase-uninitialized',
        message: 'App services are still initializing. Please try again in a moment.',
      );
    }
    final userCredential = await auth.signInWithEmailAndPassword(
      email: email.trim(),
      password: password,
    );
    final user = userCredential.user;
    if (user == null) {
      throw fb.FirebaseAuthException(
        code: 'user-not-found',
        message: 'Unable to retrieve user account after sign in.',
      );
    }
    try {
      await user.linkWithCredential(pendingCredential);
    } on fb.FirebaseAuthException catch (e) {
      if (e.code != 'provider-already-linked' &&
          e.code != 'credential-already-in-use') {
        rethrow;
      }
    }
    final appUser = await _fetchAppUser(user, selectedRole: selectedRole);
    if (appUser.role == UserRole.customer || appUser.role == UserRole.driver) {
      // ignore: discarded_futures
      _recordAuthProvider(user.uid, appUser.role, 'google.com');
    }
    return appUser;
  }

  /// Shared Google authentication flow (web popup / mobile GMS), returning
  /// the signed-in Firebase user. Used by [signInWithGoogle] (sign-in mode)
  /// and [registerDriverWithGoogle] (create-account mode).
  Future<fb.User> _authenticateWithGoogle(fb.FirebaseAuth auth) async {
    fb.UserCredential userCredential;
    if (kIsWeb) {
      debugPrint('FirebaseAuthRepository.signInWithGoogle: Using web signInWithPopup');
      final provider = fb.GoogleAuthProvider();
      userCredential = await auth.signInWithPopup(provider);
    } else {
      debugPrint('FirebaseAuthRepository.signInWithGoogle: Launching mobile GoogleSignIn');
      GoogleSignInAccount? googleUser;
      try {
        await _googleSignIn.signOut();
      } catch (_) {}
      try {
        googleUser = await _googleSignIn.signIn();
      } on PlatformException catch (e) {
        debugPrint('FirebaseAuthRepository._authenticateWithGoogle PlatformException: $e');
        if (e.code == 'network_error' ||
            e.message?.contains('ApiException: 7') == true ||
            e.message?.contains('network_error') == true) {
          throw fb.FirebaseAuthException(
            code: 'network-request-failed',
            message:
                'Network connection error. Please check your internet connection and try again.',
          );
        } else if (e.code == 'sign_in_canceled' || e.code == 'canceled') {
          throw fb.FirebaseAuthException(
            code: 'google-sign-in-cancelled',
            message: 'Google sign-in was cancelled.',
          );
        } else if (e.code == 'sign_in_failed' ||
            e.message?.contains('12500') == true ||
            e.message?.contains('10') == true) {
          throw fb.FirebaseAuthException(
            code: 'google-sign-in-failed',
            message:
                'Google sign-in failed. Please verify Google Play Services and try again.',
          );
        }
        rethrow;
      }
      if (googleUser == null) {
        throw fb.FirebaseAuthException(code: 'google-sign-in-cancelled');
      }

      GoogleSignInAuthentication googleAuth;
      try {
        googleAuth = await googleUser.authentication;
      } on PlatformException catch (e) {
        debugPrint(
            'FirebaseAuthRepository._authenticateWithGoogle authentication PlatformException: $e');
        if (e.code == 'network_error' ||
            e.message?.contains('ApiException: 7') == true) {
          throw fb.FirebaseAuthException(
            code: 'network-request-failed',
            message:
                'Network connection error. Please check your internet connection and try again.',
          );
        }
        rethrow;
      }
      debugPrint(
        'FirebaseAuthRepository.signInWithGoogle: tokens received -> '
        'idToken: ${googleAuth.idToken != null ? "[present]" : "[null]"}, '
        'accessToken: ${googleAuth.accessToken != null ? "[present]" : "[null]"}',
      );
      if (googleAuth.idToken == null) {
        throw fb.FirebaseAuthException(
          code: 'google-id-token-missing',
          message:
              'Google returned no idToken. Check SHA-1/SHA-256 in Firebase console, '
              'google-services.json freshness, and Google Play Services on this device '
              '(Huawei devices without GMS cannot use Google Sign-In).',
        );
      }

      final credential = fb.GoogleAuthProvider.credential(
        accessToken: googleAuth.accessToken,
        idToken: googleAuth.idToken,
      );
      try {
        userCredential = await auth.signInWithCredential(credential);
      } on fb.FirebaseAuthException catch (e) {
        if (e.code == 'account-exists-with-different-credential') {
          debugPrint(
            'FirebaseAuthRepository._authenticateWithGoogle: '
            'account-exists-with-different-credential caught for ${e.email ?? googleUser.email}.',
          );
          if (auth.currentUser != null &&
              auth.currentUser!.email?.toLowerCase() ==
                  googleUser.email.toLowerCase()) {
            try {
              userCredential =
                  await auth.currentUser!.linkWithCredential(credential);
            } on fb.FirebaseAuthException catch (linkErr) {
              if (linkErr.code == 'provider-already-linked') {
                userCredential =
                    await auth.signInWithCredential(credential);
              } else {
                rethrow;
              }
            }
          } else {
            throw fb.FirebaseAuthException(
              code: 'account-exists-with-different-credential',
              message:
                  'An account already exists with the email address ${googleUser.email}. '
                  'Please sign in with your email and password to link your Google account.',
              credential: e.credential ?? credential,
              email: e.email ?? googleUser.email,
            );
          }
        } else {
          rethrow;
        }
      }
    }
    return userCredential.user!;
  }

  @override
  Future<AppUser> register({
    required String fullName,
    required String email,
    required String phoneNumber,
    required String password,
    required UserRole role,
    String? vehicleType,
    String? licenseNo,
  }) async {
    return registerWithReferral(
      fullName: fullName,
      email: email,
      phoneNumber: phoneNumber,
      password: password,
      role: role,
      vehicleType: vehicleType,
      licenseNo: licenseNo,
    );
  }

  /// Registration with optional referral attribution.
  ///
  /// Creates the Firebase Auth user and writes the initial profile document.
  /// A referral code is **not** generated here; it is minted server-side by
  /// `_generateAndSaveReferralCode` in `verification.ts` once an admin
  /// approves the user's KYC. This prevents unverified users from having
  /// shareable referral codes.
  ///
  /// [referredBy] is the referrer's uid or referral code and, when present,
  /// is stored in the profile for downstream commission attribution.
  Future<AppUser> registerWithReferral({
    required String fullName,
    required String email,
    required String phoneNumber,
    required String password,
    required UserRole role,
    String? vehicleType,
    String? licenseNo,
    String? referredBy,
  }) async {
    final auth = _auth;
    final firestore = _firestore;
    if (auth == null || firestore == null) {
      throw fb.FirebaseAuthException(
        code: 'firebase-uninitialized',
        message: 'App services are still initializing. Please try again in a moment.',
      );
    }

    final trimmedEmail = email.trim();
    if (trimmedEmail.isEmpty || password.isEmpty) {
      throw fb.FirebaseAuthException(
        code: 'invalid-credential',
        message: 'Please provide both email and password.',
      );
    }

    fb.UserCredential? credential;
    bool recoveredExistingAuth = false;
    try {
      credential = await auth.createUserWithEmailAndPassword(
        email: trimmedEmail,
        password: password,
      );
    } on fb.FirebaseAuthException catch (e) {
      if (e.code == 'email-already-in-use') {
        // Attempt to sign in with the supplied password in case this user
        // already created their Auth account in a previous interrupted signup.
        try {
          credential = await auth.signInWithEmailAndPassword(
            email: trimmedEmail,
            password: password,
          );
          recoveredExistingAuth = true;
        } on fb.FirebaseAuthException catch (signInErr) {
          if (signInErr.code == 'wrong-password' ||
              signInErr.code == 'invalid-credential') {
            throw fb.FirebaseAuthException(
              code: 'already-exists',
              message: IdentifierAvailabilityResult.genericConflictMessage,
            );
          }
          rethrow;
        }
      } else {
        rethrow;
      }
    } on PlatformException catch (e) {
      debugPrint(
        'FirebaseAuthRepository.registerWithReferral platform error: '
        '${e.code} (${e.message})',
      );
      throw fb.FirebaseAuthException(
        code: e.code.isNotEmpty ? e.code : 'channel-error',
        message: e.message ?? 'Authentication channel error.',
      );
    } catch (e) {
      debugPrint('FirebaseAuthRepository.registerWithReferral unexpected error: $e');
      if (e is fb.FirebaseAuthException) rethrow;
      throw fb.FirebaseAuthException(
        code: 'channel-error',
        message: e.toString(),
      );
    }
    final firebaseUser = credential.user!;
    if ((firebaseUser.displayName ?? '').trim().isEmpty && fullName.isNotEmpty) {
      try {
        await firebaseUser.updateDisplayName(fullName);
      } catch (_) {}
    }

    if (recoveredExistingAuth) {
      final targetCol = role == UserRole.driver ? 'drivers' : 'users';
      final existingSnap =
          await firestore.collection(targetCol).doc(firebaseUser.uid).get();
      if (existingSnap.exists && existingSnap.data() != null) {
        return _fetchAppUser(firebaseUser, selectedRole: role);
      }
      // Also check unified lookup by email/phone before creating a new doc.
      try {
        final existingUnified =
            await _fetchAppUser(firebaseUser, selectedRole: role);
        if (existingUnified.role == role ||
            existingUnified.uid != firebaseUser.uid) {
          return existingUnified;
        }
      } on fb.FirebaseAuthException catch (e) {
        if (e.code != 'driver-account-missing') rethrow;
      } catch (_) {}
    }

    final now = DateTime.now();
    final isDriver = role == UserRole.driver;

    // Atomically enforce normalized email + phone uniqueness on the server
    // before committing any profile document. Roll back newly created Auth user
    // if a duplicate identifier conflict occurs.
    if (fullName.trim().isNotEmpty &&
        (phoneNumber.trim().isNotEmpty || trimmedEmail.isNotEmpty)) {
      try {
        await FirebaseFunctions.instance
            .httpsCallable('registerUser', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
            .call<Map<String, dynamic>>({
          'fullName': fullName.trim(),
          'phoneNumber': phoneNumber.trim(),
          'email': trimmedEmail,
          'role': isDriver ? 'driver' : 'customer',
          'reserveOnly': true,
        });
      } on FirebaseFunctionsException catch (e) {
        if (e.code == 'already-exists') {
          if (!recoveredExistingAuth) {
            try {
              await firebaseUser.delete();
            } catch (_) {}
            try {
              await auth.signOut();
            } catch (_) {}
          }
          throw fb.FirebaseAuthException(
            code: 'already-exists',
            message: IdentifierAvailabilityResult.genericConflictMessage,
          );
        }
        // Only surface availability conflict or invalid args cleanly; other
        // transient channel issues shouldn't leak backend details.
        if (e.code == 'invalid-argument') {
          throw fb.FirebaseAuthException(
            code: 'invalid-argument',
            message: e.message ?? 'Invalid registration details.',
          );
        }
      } catch (e) {
        if (e is fb.FirebaseAuthException) rethrow;
      }
    }

    final appUser = AppUser(
      uid: firebaseUser.uid,
      fullName: fullName,
      email: email.trim(),
      phoneNumber: phoneNumber.trim(),
      role: role,
      // Drivers start inactive (Step 2 onboarding -> pending hub approval).
      isActive: !isDriver,
      createdAt: now,
      verificationStatus:
          isDriver ? DriverVerification.pendingOnboarding : '',
    );

    // Note: Per fintech compliance rules, referral IDs are strictly
    // verification-gated on the backend (Cloud Function verification review).
    // They remain empty on registration until the user/driver profile is approved.

    // Write profile document to the appropriate Firestore collection.
    //
    // Referral attribution is NOT stored on the client: `referredBy` /
    // `referralSignupAt` are server-minted fields and are banned from all
    // client writes by `firestore.rules`. Referral codes are generated
    // server-side once the profile is verified + phone-gated
    // (`verification.ts:_generateAndSaveReferralCode`).
    final nameParts = fullName.trim().isNotEmpty
        ? fullName.trim().split(RegExp(r'\s+'))
        : <String>[];
    final firstName = nameParts.isNotEmpty ? nameParts.first : '';
    final lastName =
        nameParts.length > 1 ? nameParts.sublist(1).join(' ') : '';

    if (isDriver) {
      final data = _buildSafeNewDriverDoc(
        uid: firebaseUser.uid,
        email: trimmedEmail,
        fullName: fullName.trim(),
        firstName: firstName,
        lastName: lastName,
        phoneNumber: phoneNumber.trim(),
        authProviders: const ['password'],
        initialVehicleType: vehicleType,
        licenseNo: licenseNo,
      );
      await firestore
          .collection('drivers')
          .doc(firebaseUser.uid)
          .set(data, SetOptions(merge: true));
    } else {
      await firestore
          .collection('users')
          .doc(firebaseUser.uid)
          .set({
        ...appUser.toMap(),
        'displayName': fullName.trim(),
        'firstName': firstName,
        'lastName': lastName,
        'normalizedEmail': UniquenessService.normalizeEmail(trimmedEmail),
        'authProviders': ['password'],
        'customerVerificationStatus': 'unverified',
        'isVerifiedCustomer': false,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    }

    // ignore: discarded_futures
    _recordAuthProvider(firebaseUser.uid, role, 'password');

    return appUser;
  }

  @override
  Future<List<String>> authProviders() async {
    final user = _auth?.currentUser;
    if (user == null) return const [];
    try {
      await user.reload();
    } catch (_) {
      // Fall through to the cached provider list.
    }
    try {
      final fresh = _auth?.currentUser ?? user;
      return fresh.providerData.map((p) => p.providerId).toList();
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<void> setAccountPassword({
    String? currentPassword,
    required String newPassword,
    UserRole? role,
  }) async {
    final auth = _auth;
    if (auth == null) {
      throw fb.FirebaseAuthException(
        code: 'firebase-uninitialized',
        message: 'App services are still initializing. Please try again in a moment.',
      );
    }
    // Non-nullable local: inferred from the checked value, so every use
    // below is statically safe even across the reload reassignment.
    final initialUser = auth.currentUser;
    if (initialUser == null) {
      throw fb.FirebaseAuthException(
        code: 'no-current-user',
        message: 'No active session found. Please sign in again.',
      );
    }
    var fbUser = initialUser;
    try {
      // Reload for fresh provider data (link state may have changed).
      await fbUser.reload();
      final fresh = auth.currentUser;
      if (fresh != null) fbUser = fresh;
    } catch (_) {
      // Fall through with the cached user.
    }
    // Email is trimmed (identifiers normalize); passwords are VERBATIM on
    // every path — trimming here while sign-in compares raw would mint a
    // set-then-mismatch failure on stray whitespace.
    final email = (fbUser.email ?? '').trim();
    if (email.isEmpty) {
      throw fb.FirebaseAuthException(
        code: 'no-email',
        message: 'An email address is required to set an account password.',
      );
    }
    final hasPasswordProvider =
        fbUser.providerData.any((p) => p.providerId == 'password');
    try {
      if (hasPasswordProvider) {
        if (currentPassword == null || currentPassword.isEmpty) {
          throw fb.FirebaseAuthException(
            code: 'reauth-required',
            message: 'Please enter your current account password.',
          );
        }
        await fbUser.reauthenticateWithCredential(
          fb.EmailAuthProvider.credential(
              email: email, password: currentPassword),
        );
        await fbUser.updatePassword(newPassword);
      } else {
        // OAuth/phone user: link the email/password credential so both
        // methods sign into the SAME uid going forward.
        final cred = fb.EmailAuthProvider.credential(
            email: email, password: newPassword);
        try {
          await fbUser.linkWithCredential(cred);
        } on fb.FirebaseAuthException catch (linkErr) {
          if (linkErr.code == 'provider-already-linked') {
            await fbUser.updatePassword(newPassword);
          } else {
            rethrow;
          }
        }
      }
      try {
        await fbUser.reload();
      } catch (_) {}
    } on fb.FirebaseAuthException {
      rethrow;
    } on PlatformException catch (e) {
      throw fb.FirebaseAuthException(
        code: e.code.isNotEmpty ? e.code : 'channel-error',
        message: e.message ?? 'Authentication channel error.',
      );
    }
    // Synchronize the provider record so every surface (ride customer /
    // driver, hub) can see which sign-in methods this account supports.
    await _recordAuthProvider(fbUser.uid, role, 'password');
  }

  /// Best-effort union of [providerId] into the profile's `authProviders`
  /// array (`drivers/{uid}` for drivers, `users/{uid}` otherwise). Never
  /// throws — provider bookkeeping must never fail a sign-in or update.
  Future<void> _recordAuthProvider(
    String uid,
    UserRole? role,
    String providerId,
  ) async {
    final firestore = _firestore;
    if (firestore == null || uid.isEmpty) return;
    try {
      if (role != null) {
        final collection = role == UserRole.driver ? 'drivers' : 'users';
        await firestore.collection(collection).doc(uid).set({
          'authProviders': FieldValue.arrayUnion([providerId]),
        }, SetOptions(merge: true));
      } else {
        for (final col in ['users', 'drivers']) {
          final docRef = firestore.collection(col).doc(uid);
          final snap = await docRef.get();
          if (snap.exists) {
            await docRef.set({
              'authProviders': FieldValue.arrayUnion([providerId]),
            }, SetOptions(merge: true));
          }
        }
      }
    } catch (e) {
      debugPrint('FirebaseAuthRepository._recordAuthProvider error: $e');
    }
  }

  @override
  Future<void> verifyPhoneNumber({
    required String phoneNumber,
    required void Function(String verificationId, int? resendToken) codeSent,
    required void Function(Object exception) verificationFailed,
    required void Function(String verificationId) codeAutoRetrievalTimeout,
  }) async {
    final auth = _auth;
    if (auth == null) {
      throw fb.FirebaseAuthException(
        code: 'firebase-uninitialized',
        message: 'App services are unavailable right now. Please try again.',
      );
    }
    await auth.verifyPhoneNumber(
      phoneNumber: phoneNumber.trim(),
      verificationCompleted: (fb.PhoneAuthCredential credential) async {
        try {
          await auth.signInWithCredential(credential);
        } catch (e) {
          debugPrint('verifyPhoneNumber auto-completion error: $e');
        }
      },
      verificationFailed: (fb.FirebaseAuthException e) {
        verificationFailed(e);
      },
      codeSent: (String verificationId, int? resendToken) {
        codeSent(verificationId, resendToken);
      },
      codeAutoRetrievalTimeout: (String verificationId) {
        codeAutoRetrievalTimeout(verificationId);
      },
    );
  }

  @override
  Future<AppUser> signInWithPhoneCredential({
    required String verificationId,
    required String smsCode,
    UserRole? selectedRole,
  }) async {
    final auth = _auth;
    if (auth == null) {
      throw fb.FirebaseAuthException(
        code: 'firebase-uninitialized',
        message: 'App services are unavailable right now. Please try again.',
      );
    }
    final credential = fb.PhoneAuthProvider.credential(
      verificationId: verificationId,
      smsCode: smsCode.trim(),
    );
    final userCredential = await auth.signInWithCredential(credential);
    final firebaseUser = userCredential.user!;

    // Prevent duplicate profile creation when a Phone OTP sign-in creates a
    // brand-new Firebase UID for a phone number already bound to an existing
    // Google/email account in `unique_identifiers`.
    final isNewAuthUser = userCredential.additionalUserInfo?.isNewUser == true;
    final phone = (firebaseUser.phoneNumber ?? '').trim();
    if (isNewAuthUser && phone.isNotEmpty) {
      try {
        final existingDoc =
            await _firestore?.collection('users').doc(firebaseUser.uid).get();
        if (existingDoc == null || !existingDoc.exists) {
          final checkCallable = FirebaseFunctions.instance.httpsCallable(
            'checkIdentifierAvailability',
            options: HttpsCallableOptions(timeout: const Duration(seconds: 10)),
          );
          final checkRes = await checkCallable.call<dynamic>({
            'type': 'phone',
            'value': phone,
          });
          final map = checkRes.data is Map
              ? Map<String, dynamic>.from(checkRes.data as Map)
              : const <String, dynamic>{};
          if (map['available'] == false) {
            await auth.signOut();
            throw fb.FirebaseAuthException(
              code: 'account-exists-with-different-credential',
              message:
                  'This phone number is already linked to an existing SeSe account. '
                  'Please sign in with Google or your original sign-in method.',
            );
          }
        }
      } on fb.FirebaseAuthException {
        rethrow;
      } catch (e) {
        if (kDebugMode) {
          debugPrint(
            'signInWithPhoneCredential uniqueness pre-check skipped: $e',
          );
        }
      }
    }

    final appUser = await _fetchAppUser(firebaseUser, selectedRole: selectedRole);
    if (appUser.role == UserRole.customer || appUser.role == UserRole.driver) {
      // ignore: discarded_futures
      _recordAuthProvider(firebaseUser.uid, appUser.role, 'phone');
    }
    return appUser;
  }

  @override
  Future<void> sendPasswordResetEmail({required String email}) async {
    final auth = _auth;
    if (auth == null) {
      throw fb.FirebaseAuthException(
        code: 'firebase-uninitialized',
        message: 'App services are still initializing. Please try again in a moment.',
      );
    }
    final trimmedEmail = email.trim();
    if (trimmedEmail.isEmpty || !trimmedEmail.contains('@')) {
      throw fb.FirebaseAuthException(
        code: 'invalid-email',
        message: 'Please enter a valid email address.',
      );
    }
    try {
      await auth.sendPasswordResetEmail(email: trimmedEmail);
    } on fb.FirebaseAuthException {
      rethrow;
    } on PlatformException catch (e) {
      debugPrint(
        'FirebaseAuthRepository.sendPasswordResetEmail platform error: '
        '${e.code} (${e.message})',
      );
      throw fb.FirebaseAuthException(
        code: e.code.isNotEmpty ? e.code : 'channel-error',
        message: e.message ?? 'Authentication channel error.',
      );
    } catch (e) {
      debugPrint('FirebaseAuthRepository.sendPasswordResetEmail unexpected error: $e');
      if (e is fb.FirebaseAuthException) rethrow;
      throw fb.FirebaseAuthException(
        code: 'channel-error',
        message: e.toString(),
      );
    }
  }

  @override
  Future<void> deleteAccount({String? password}) async {
    final auth = _auth;
    final currentUser = auth?.currentUser;
    if (auth == null || currentUser == null) {
      throw fb.FirebaseAuthException(
        code: 'user-not-found',
        message: 'No active user session found.',
      );
    }

    // 1. Explicit re-authentication
    if (password != null && password.isNotEmpty) {
      final email = currentUser.email;
      if (email != null && email.isNotEmpty) {
        final credential = fb.EmailAuthProvider.credential(
          email: email,
          password: password,
        );
        await currentUser.reauthenticateWithCredential(credential);
      }
    } else {
      // Google account re-authentication
      await _authenticateWithGoogle(auth);
    }

    // 2. Soft-delete and 30-day regulatory archival in Firestore
    final firestore = _firestore;
    if (firestore != null) {
      final now = DateTime.now();
      final purgeDate = now.add(const Duration(days: 30));
      final archiveData = {
        'status': 'deleted',
        'isDeleted': true,
        'deletedAt': now.toIso8601String(),
        'scheduledPurgeAt': purgeDate.toIso8601String(),
        'isActive': false,
        'canGoOnline': false,
      };

      try {
        await firestore.collection('users').doc(currentUser.uid).set(
              archiveData,
              SetOptions(merge: true),
            );
      } catch (e) {
        debugPrint('FirebaseAuthRepository.deleteAccount users soft-delete error: $e');
      }

      try {
        await firestore.collection('drivers').doc(currentUser.uid).set(
              archiveData,
              SetOptions(merge: true),
            );
      } catch (e) {
        debugPrint('FirebaseAuthRepository.deleteAccount drivers soft-delete error: $e');
      }
    }

    // 3. Purge Firebase Auth account and revoke session
    await currentUser.delete();
    await signOut();
  }

  @override
  Future<void> signOut() async {
    final currentUser = _auth?.currentUser;
    final uid = currentUser?.uid;
    final email = currentUser?.email;
    _pendingSelectedRole = UserRole.customer;
    PushNotificationService.clearBoundUser();

    if (uid != null && uid.isNotEmpty) {
      try {
        LocalCacheService.instance.remove('cached_app_user_$uid');
      } catch (e) {
        debugPrint('FirebaseAuthRepository.signOut clear cached user error: $e');
      }
      // Clear stale FCM token from Firestore & local instance so a signed-out
      // device never receives order wake-up pushes for this user.
      try {
        if (_firestore != null) {
          await Future.wait([
            _firestore!
                .collection('users')
                .doc(uid)
                .set({'fcmToken': FieldValue.delete()}, SetOptions(merge: true))
                .catchError((_) {}),
            _firestore!
                .collection('drivers')
                .doc(uid)
                .set({'fcmToken': FieldValue.delete()}, SetOptions(merge: true))
                .catchError((_) {}),
          ]).timeout(const Duration(seconds: 4));
        }
      } catch (_) {}
      if (!kIsWeb) {
        try {
          await FirebaseMessaging.instance
              .deleteToken()
              .timeout(const Duration(seconds: 4));
        } catch (_) {}
      }
    }
    if (email != null && email.isNotEmpty) {
      try {
        LocalCacheService.instance.remove('cached_hub_access_${email.toLowerCase()}');
      } catch (e) {
        debugPrint('FirebaseAuthRepository.signOut clear cached access error: $e');
      }
    }

    try {
      CallServiceManager.instance.clearUserSession();
    } catch (_) {}
    try {
      AwarenessTooltipService.instance.resetSession();
    } catch (_) {}

    // Each step is time-boxed: a hung GoogleSignIn plugin call must never
    // wedge sign-out (an `await` that never completes leaves the user
    // stranded on the signed-in UI with zero feedback). Firebase sign-out
    // always runs, even if the Google step stalls or throws.
    if (!kIsWeb) {
      try {
        await _googleSignIn
            .signOut()
            .timeout(const Duration(seconds: 8), onTimeout: () {
          debugPrint(
              'FirebaseAuthRepository.signOut: googleSignIn timed out.');
          return null;
        });
      } catch (e) {
        debugPrint('FirebaseAuthRepository.signOut: googleSignIn signOut error: $e');
      }
    }
    try {
      await _auth
          ?.signOut()
          .timeout(const Duration(seconds: 10), onTimeout: () {
        debugPrint('FirebaseAuthRepository.signOut: firebase timed out.');
      });
    } catch (e) {
      debugPrint('FirebaseAuthRepository.signOut: firebase signOut error: $e');
    }
  }

  // ─── Internal ─────────────────────────────────────────────────────────────

  /// Resolves a Firebase Auth [fb.User] to an [AppUser] by reading Firestore
  /// and/or inspecting ID-token custom claims.
  ///
  /// [selectedRole] is the role picked on the login screen:
  /// - Customer toggle (or default): new users are created in `users/{uid}`
  ///   with `role: 'customer'` and land directly on the Customer View.
  /// - Driver toggle on SIGN-IN: existing `drivers/{uid}` accounts route to
  ///   Driver Home (or Step 2 onboarding when
  ///   `verificationStatus == 'pending_onboarding'`). Missing accounts throw
  ///   `driver-account-missing` and no document is auto-created.
  /// - Existing users keep their designated stored role, which governs the
  ///   default landing page via the AuthGate.
  Future<AppUser> _fetchAppUser(
    fb.User firebaseUser, {
    UserRole? selectedRole,
  }) async {
    // 0. Prime from instant local cache for zero-latency hydration.
    final cachedData = LocalCacheService.instance.getJsonMap(
      'cached_app_user_${firebaseUser.uid}',
    );
    AppUser? cachedUser;
    if (cachedData != null) {
      try {
        cachedUser = AppUser.fromMap(cachedData);
      } catch (_) {}
    }

    // 1. Check Firebase ID-token custom claims (set by Cloud Functions for super admin & hub staff).
    try {
      final idToken = await firebaseUser.getIdTokenResult();
      final isAdminClaim = idToken.claims?['admin'] == true;
      final claimRole = idToken.claims?['role'] as String?;
      if (isAdminClaim || claimRole == 'SUPER_ADMIN' || claimRole == 'super_admin') {
        final adminUser = AppUser(
          uid: firebaseUser.uid,
          fullName: firebaseUser.displayName ?? 'Super Admin',
          email: firebaseUser.email ?? '',
          phoneNumber: firebaseUser.phoneNumber ?? '',
          role: UserRole.superRole,
          isActive: true,
          createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
          photoUrl: firebaseUser.photoURL ?? '',
        );
        LocalCacheService.instance.setJsonMap(
          'cached_app_user_${firebaseUser.uid}',
          adminUser.toMap(),
        );
        return adminUser;
      }
      if (claimRole != null) {
        final userRole = _claimToUserRole(claimRole);
        final claimedUser = AppUser(
          uid: firebaseUser.uid,
          fullName: firebaseUser.displayName ?? firebaseUser.email ?? '',
          email: firebaseUser.email ?? '',
          phoneNumber: firebaseUser.phoneNumber ?? '',
          role: userRole,
          isActive: true,
          createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
          photoUrl: firebaseUser.photoURL ?? '',
        );
        LocalCacheService.instance.setJsonMap(
          'cached_app_user_${firebaseUser.uid}',
          claimedUser.toMap(),
        );
        return claimedUser;
      }
    } catch (e) {
      debugPrint('FirebaseAuthRepository._fetchAppUser: claims error $e');
    }

    final firestore = _firestore;
    if (firestore != null) {
      // 3. Check admin_users/{email} — hub staff provisioned via sese_hub.
      //    Skipped entirely in sese_ride to avoid PERMISSION_DENIED for
      //    regular customers and drivers who have no admin_users record.
      if (isHubApp && firebaseUser.email != null) {
        try {
          final adminDoc = await firestore
              .collection('admin_users')
              .doc(firebaseUser.email)
              .get();
          if (adminDoc.exists && adminDoc.data() != null) {
            final data = adminDoc.data()!;
            final roleStr = (data['role'] as String? ?? 'agent').toLowerCase();
            final staffUser = AppUser(
              uid: firebaseUser.uid,
              fullName: firebaseUser.displayName ??
                  data['fullName'] ??
                  firebaseUser.email!,
              email: firebaseUser.email!,
              phoneNumber: firebaseUser.phoneNumber ?? data['phone'] ?? '',
              role: UserRoleExtension.fromString(roleStr),
              isActive: true,
              createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
              photoUrl: (data['photoUrl'] ?? data['photoURL'] ?? firebaseUser.photoURL ?? '').toString(),
            );
            LocalCacheService.instance.setJsonMap(
              'cached_app_user_${firebaseUser.uid}',
              staffUser.toMap(),
            );
            return staffUser;
          }
        } catch (e) {
          debugPrint('FirebaseAuthRepository._fetchAppUser admin_users error: $e');
        }
      }

      // 4. Role-aware lookup: Explicit Customer-selected sign-in checks users/{uid} first.
      // On cold-start session restore (selectedRole == null), fall through to drivers/{uid}
      // first so stub users/{uid} docs written for FCM tokens or sessionState never shadow
      // a driver account's fallback role. Pure customers still resolve via step 5 below.
      if (selectedRole == UserRole.customer && !isHubApp) {
        try {
          final userDoc =
              await firestore.collection('users').doc(firebaseUser.uid).get();
          if (userDoc.exists && userDoc.data() != null) {
            final data = Map<String, dynamic>.from(userDoc.data()!);
            data['uid'] = firebaseUser.uid;
            data['email'] = firebaseUser.email ?? data['email'] ?? '';
            if ((data['displayName'] ?? '').toString().trim().isEmpty &&
                (firebaseUser.displayName ?? '').trim().isNotEmpty) {
              data['displayName'] = firebaseUser.displayName!.trim();
            }
            if ((data['phoneNumber'] ?? '').toString().trim().isEmpty &&
                (firebaseUser.phoneNumber ?? '').trim().isNotEmpty) {
              data['phoneNumber'] = firebaseUser.phoneNumber!.trim();
            }
            data.putIfAbsent('role', () => 'customer');
            data.putIfAbsent(
              'photoUrl',
              () => data['photoURL'] ?? firebaseUser.photoURL ?? '',
            );
            final existing = AppUser.fromMap(data);
            _logRoleSelection(existing.role, selectedRole);
            LocalCacheService.instance.setJsonMap(
              'cached_app_user_${firebaseUser.uid}',
              existing.toMap(),
            );
            return existing;
          }
        } catch (e) {
          debugPrint('FirebaseAuthRepository._fetchAppUser customer-first error: $e');
        }
      }

      // 5. Check drivers/{uid} — driver accounts are authoritative for the Driver toggle.
      try {
        final driverDoc =
            await firestore.collection('drivers').doc(firebaseUser.uid).get();
        if (driverDoc.exists && driverDoc.data() != null) {
          final data = Map<String, dynamic>.from(driverDoc.data()!);
          final linkedUid = (data['linkedUid'] as String?)?.trim();
          if (linkedUid != null && linkedUid.isNotEmpty) {
            final canonicalDoc =
                await firestore.collection('drivers').doc(linkedUid).get();
            if (canonicalDoc.exists && canonicalDoc.data() != null) {
              final canonicalData =
                  Map<String, dynamic>.from(canonicalDoc.data()!);
              canonicalData['uid'] = linkedUid;
              canonicalData['email'] =
                  firebaseUser.email ?? canonicalData['email'] ?? '';
              final existing = AppUser.fromMap(canonicalData);
              _logRoleSelection(existing.role, selectedRole);
              LocalCacheService.instance.setJsonMap(
                'cached_app_user_${firebaseUser.uid}',
                existing.toMap(),
              );
              return existing;
            }
          }
          data['uid'] = firebaseUser.uid;
          data['email'] = firebaseUser.email ?? data['email'] ?? '';
          if ((data['displayName'] ?? '').toString().trim().isEmpty &&
              (firebaseUser.displayName ?? '').trim().isNotEmpty) {
            data['displayName'] = firebaseUser.displayName!.trim();
          }
          if ((data['phoneNumber'] ?? '').toString().trim().isEmpty &&
              (firebaseUser.phoneNumber ?? '').trim().isNotEmpty) {
            data['phoneNumber'] = firebaseUser.phoneNumber!.trim();
          }
          data.putIfAbsent('role', () => 'driver');
          data.putIfAbsent(
            'photoUrl',
            () => data['photoURL'] ?? firebaseUser.photoURL ?? '',
          );
          final existing = AppUser.fromMap(data);
          _logRoleSelection(existing.role, selectedRole);
          LocalCacheService.instance.setJsonMap(
            'cached_app_user_${firebaseUser.uid}',
            existing.toMap(),
          );
          return existing;
        }
      } catch (e) {
        debugPrint('FirebaseAuthRepository._fetchAppUser drivers error: $e');
      }

      // 5. Check users/{uid} — customer accounts self-registered in sese_ride.
      try {
        final userDoc =
            await firestore.collection('users').doc(firebaseUser.uid).get();
        if (userDoc.exists && userDoc.data() != null) {
          final data = Map<String, dynamic>.from(userDoc.data()!);

          // If the user explicitly chose to enter as a Driver, initialize or transition
          // them into the driver onboarding flow without creating a separate user or throwing an error.
          if (selectedRole == UserRole.driver && !isHubApp) {
            final now = DateTime.now();
            final rawEmail = (firebaseUser.email ?? data['email'] ?? '').toString().trim();
            final displayName = (data['fullName'] ?? data['displayName'] ?? firebaseUser.displayName ?? '').toString().trim();
            final phone = (data['phoneNumber'] ?? data['phoneNumberE164'] ?? firebaseUser.phoneNumber ?? '').toString().trim();
            final photo = (data['photoUrl'] ?? data['photoURL'] ?? firebaseUser.photoURL ?? '').toString().trim();

            final driverData = _buildSafeNewDriverDoc(
              uid: firebaseUser.uid,
              email: rawEmail,
              fullName: displayName.isNotEmpty ? displayName : rawEmail,
              firstName: (data['firstName'] ?? '').toString(),
              lastName: (data['lastName'] ?? '').toString(),
              phoneNumber: phone,
              photoUrl: photo,
              authProviders: (data['authProviders'] is List)
                  ? List<String>.from((data['authProviders'] as List).map((e) => e.toString()))
                  : const ['google.com', 'password'],
            );
            try {
              await firestore
                  .collection('drivers')
                  .doc(firebaseUser.uid)
                  .set(driverData, SetOptions(merge: true));
            } catch (e) {
              debugPrint(
                'FirebaseAuthRepository._fetchAppUser driver bootstrap error: $e',
              );
            }
            final driverUser = AppUser(
              uid: firebaseUser.uid,
              fullName: displayName.isNotEmpty ? displayName : rawEmail,
              email: rawEmail,
              phoneNumber: phone,
              role: UserRole.driver,
              isActive: false,
              createdAt: firebaseUser.metadata.creationTime ?? now,
              photoUrl: photo,
              verificationStatus: DriverVerification.pendingOnboarding,
            );
            LocalCacheService.instance.setJsonMap(
              'cached_app_user_${firebaseUser.uid}',
              driverUser.toMap(),
            );
            return driverUser;
          }

          final linkedUid = (data['linkedUid'] as String?)?.trim();
          if (linkedUid != null && linkedUid.isNotEmpty) {
            final canonicalDoc =
                await firestore.collection('users').doc(linkedUid).get();
            if (canonicalDoc.exists && canonicalDoc.data() != null) {
              final canonicalData =
                  Map<String, dynamic>.from(canonicalDoc.data()!);
              canonicalData['uid'] = linkedUid;
              canonicalData['email'] =
                  firebaseUser.email ?? canonicalData['email'] ?? '';
              final existing = AppUser.fromMap(canonicalData);
              _logRoleSelection(existing.role, selectedRole);
              LocalCacheService.instance.setJsonMap(
                'cached_app_user_${firebaseUser.uid}',
                existing.toMap(),
              );
              return existing;
            }
          }
          data['uid'] = firebaseUser.uid;
          data['email'] = firebaseUser.email ?? data['email'] ?? '';
          if ((data['displayName'] ?? '').toString().trim().isEmpty &&
              (firebaseUser.displayName ?? '').trim().isNotEmpty) {
            data['displayName'] = firebaseUser.displayName!.trim();
          }
          if ((data['phoneNumber'] ?? '').toString().trim().isEmpty &&
              (firebaseUser.phoneNumber ?? '').trim().isNotEmpty) {
            data['phoneNumber'] = firebaseUser.phoneNumber!.trim();
          }
          data.putIfAbsent(
            'photoUrl',
            () => data['photoURL'] ?? firebaseUser.photoURL ?? '',
          );
          final existing = AppUser.fromMap(data);
          _logRoleSelection(existing.role, selectedRole);
          LocalCacheService.instance.setJsonMap(
            'cached_app_user_${firebaseUser.uid}',
            existing.toMap(),
          );
          return existing;
        }
      } catch (e) {
        debugPrint('FirebaseAuthRepository._fetchAppUser users error: $e');
      }

      // 5.4. Server-authoritative unified account lookup by normalized email
      // and phone number (bypasses client query restrictions on other UIDs).
      if (!isHubApp &&
          ((firebaseUser.email ?? '').trim().isNotEmpty ||
              (firebaseUser.phoneNumber ?? '').trim().isNotEmpty)) {
        try {
          final callable =
              FirebaseFunctions.instance.httpsCallable('resolveUnifiedAccount', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)));
          final res = await callable.call<Map<String, dynamic>>({
            'email': firebaseUser.email ?? '',
            'phoneNumber': firebaseUser.phoneNumber ?? '',
            'preferredRole': (selectedRole ?? _pendingSelectedRole) ==
                    UserRole.driver
                ? 'driver'
                : 'customer',
          });
          final resData = Map<String, dynamic>.from(res.data);
          if (resData['found'] == true && resData['data'] is Map) {
            final data = Map<String, dynamic>.from(resData['data'] as Map);
            final appUser = AppUser.fromMap(data);
            _logRoleSelection(appUser.role, selectedRole);
            LocalCacheService.instance.setJsonMap(
              'cached_app_user_${firebaseUser.uid}',
              appUser.toMap(),
            );
            return appUser;
          }
        } catch (e) {
          debugPrint(
              'FirebaseAuthRepository._fetchAppUser resolveUnifiedAccount error: $e');
        }
      }

      // 5.5. Check for existing profile by email across drivers and users
      // to handle account linking and prevent duplicate user profile documents.
      if (firebaseUser.email != null &&
          firebaseUser.email!.trim().isNotEmpty) {
        final normEmail = firebaseUser.email!.trim();

        // Check drivers collection by email
        try {
          final driverQuery = await firestore
              .collection('drivers')
              .where('email', isEqualTo: normEmail)
              .limit(1)
              .get();
          if (driverQuery.docs.isNotEmpty) {
            final canonicalDoc = driverQuery.docs.first;
            final canonicalUid = canonicalDoc.id;
            final data = Map<String, dynamic>.from(canonicalDoc.data());
            data['uid'] = canonicalUid;
            data['email'] = normEmail;
            data.putIfAbsent('role', () => 'driver');

            final photoUrl = (data['photoUrl'] ??
                    data['photoURL'] ??
                    data['selfieUrl'] ??
                    firebaseUser.photoURL ??
                    '')
                .toString();
            data['photoUrl'] = photoUrl;

            await firestore.collection('drivers').doc(canonicalUid).set({
              'authProviders': FieldValue.arrayUnion(['google.com', 'password']),
              if (photoUrl.isNotEmpty) 'photoUrl': photoUrl,
            }, SetOptions(merge: true));

            if (firebaseUser.uid != canonicalUid) {
              await firestore.collection('drivers').doc(firebaseUser.uid).set({
                'linkedUid': canonicalUid,
                'email': normEmail,
                'role': 'driver',
                'authProviders':
                    FieldValue.arrayUnion(['google.com', 'password']),
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
            }

            final appUser = AppUser.fromMap(data);
            _logRoleSelection(appUser.role, selectedRole);
            LocalCacheService.instance.setJsonMap(
              'cached_app_user_${firebaseUser.uid}',
              appUser.toMap(),
            );
            return appUser;
          }
        } catch (e) {
          debugPrint(
              'FirebaseAuthRepository._fetchAppUser driver email query error: $e');
        }

        // Check users collection by email
        try {
          final userQuery = await firestore
              .collection('users')
              .where('email', isEqualTo: normEmail)
              .limit(1)
              .get();
          if (userQuery.docs.isNotEmpty) {
            final canonicalDoc = userQuery.docs.first;
            final canonicalUid = canonicalDoc.id;
            final data = Map<String, dynamic>.from(canonicalDoc.data());
            data['uid'] = canonicalUid;
            data['email'] = normEmail;
            data.putIfAbsent('role', () => 'customer');

            final photoUrl = (data['photoUrl'] ??
                    data['photoURL'] ??
                    data['selfieUrl'] ??
                    firebaseUser.photoURL ??
                    '')
                .toString();
            data['photoUrl'] = photoUrl;

            await firestore.collection('users').doc(canonicalUid).set({
              'authProviders': FieldValue.arrayUnion(['google.com', 'password']),
              if (photoUrl.isNotEmpty) 'photoUrl': photoUrl,
            }, SetOptions(merge: true));

            if (firebaseUser.uid != canonicalUid) {
              await firestore.collection('users').doc(firebaseUser.uid).set({
                'linkedUid': canonicalUid,
                'email': normEmail,
                'role': 'customer',
                'authProviders':
                    FieldValue.arrayUnion(['google.com', 'password']),
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
            }

            final appUser = AppUser.fromMap(data);
            _logRoleSelection(appUser.role, selectedRole);
            LocalCacheService.instance.setJsonMap(
              'cached_app_user_${firebaseUser.uid}',
              appUser.toMap(),
            );
            return appUser;
          }
        } catch (e) {
          debugPrint(
              'FirebaseAuthRepository._fetchAppUser user email query error: $e');
        }
      }
    }

    // If network / Firestore reads were unavailable, seamlessly fall back to local cache.
    if (cachedUser != null) {
      return cachedUser;
    }

    // 6. New user (no Firestore doc):
    // - Customer toggle (or default): create `users/{uid}` with
    //   `role: 'customer'` -> lands directly on the Customer View.
    // - Driver toggle on SIGN-IN: refuse — there is no driver account to
    //   sign into. The UI catches `driver-account-missing`, signs out, and
    //   shows "Account does not exist. Please tap 'Create Account' to
    //   register as a driver." Driver creation lives in [register] and
    //   [registerDriverWithGoogle] only.
    // - sese_hub: NO doc is auto-created. A missing record is expected for
    //   unprovisioned staff — writing a `users/{uid}` customer doc from a
    //   doomed hub login pollutes the collection and masks the
    //   "no hub_staff record" rejection the hub gate relies on.
    final requestedRole = selectedRole ?? _pendingSelectedRole;
    if (requestedRole == UserRole.driver) {
      if (isHubApp) {
        throw fb.FirebaseAuthException(
          code: 'driver-account-missing',
          message:
              "Account does not exist. Please tap 'Create Account' to register as a driver.",
        );
      }
      // For sese_ride: new driver user signed in with Google or Email
      // Create initial drivers/{uid} doc with DriverVerification.pendingOnboarding cleanly
      final now = DateTime.now();
      final displayName = (firebaseUser.displayName ?? '').trim();
      final parts = displayName.isNotEmpty
          ? displayName.split(RegExp(r'\s+'))
          : <String>[];
      final firstName = parts.isNotEmpty ? parts.first : '';
      final lastName = parts.length > 1 ? parts.sublist(1).join(' ') : '';
      final rawEmail = (firebaseUser.email ?? '').trim();

      final appUser = AppUser(
        uid: firebaseUser.uid,
        fullName: displayName.isNotEmpty ? displayName : rawEmail,
        email: rawEmail,
        phoneNumber: firebaseUser.phoneNumber ?? '',
        role: UserRole.driver,
        isActive: false,
        createdAt: firebaseUser.metadata.creationTime ?? now,
        photoUrl: firebaseUser.photoURL ?? '',
        verificationStatus: DriverVerification.pendingOnboarding,
      );

      if (firestore != null) {
        try {
          final safeDoc = _buildSafeNewDriverDoc(
            uid: firebaseUser.uid,
            email: rawEmail,
            fullName: displayName.isNotEmpty ? displayName : rawEmail,
            firstName: firstName,
            lastName: lastName,
            phoneNumber: firebaseUser.phoneNumber ?? '',
            photoUrl: firebaseUser.photoURL ?? '',
            authProviders: const ['google.com', 'password'],
          );
          await firestore
              .collection('drivers')
              .doc(firebaseUser.uid)
              .set(safeDoc, SetOptions(merge: true));
        } catch (e) {
          debugPrint('FirebaseAuthRepository._fetchAppUser create driver error: $e');
        }
      }

      LocalCacheService.instance.setJsonMap(
        'cached_app_user_${firebaseUser.uid}',
        appUser.toMap(),
      );
      return appUser;
    }
    final appUser = AppUser(
      uid: firebaseUser.uid,
      fullName: firebaseUser.displayName ?? firebaseUser.email ?? '',
      email: firebaseUser.email ?? '',
      phoneNumber: firebaseUser.phoneNumber ?? '',
      role: UserRole.customer,
      isActive: true,
      createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
      photoUrl: firebaseUser.photoURL ?? '',
    );

    if (firestore != null && !isHubApp) {
      try {
        final rawEmail = (firebaseUser.email ?? '').trim();
        final displayName = (firebaseUser.displayName ?? '').trim();
        final parts = displayName.isNotEmpty
            ? displayName.split(RegExp(r'\s+'))
            : <String>[];
        await firestore
            .collection('users')
            .doc(firebaseUser.uid)
            .set({
          ...appUser.toMap(),
          'displayName': displayName,
          'firstName': parts.isNotEmpty ? parts.first : '',
          'lastName': parts.length > 1 ? parts.sublist(1).join(' ') : '',
          'normalizedEmail': UniquenessService.normalizeEmail(rawEmail),
          'customerVerificationStatus': 'unverified',
          'isVerifiedCustomer': false,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
    }

    return appUser;
  }

  /// Logs when the login-screen role pick differs from the stored account
  /// role. Existing users always land on their designated role's dashboard.
  void _logRoleSelection(UserRole storedRole, UserRole? selectedRole) {
    if (selectedRole != null && selectedRole != storedRole) {
      debugPrint(
        'FirebaseAuthRepository: login selectedRole=${selectedRole.name} '
        'differs from stored role=${storedRole.name}; '
        'routing to designated ${storedRole.name} landing page.',
      );
    }
  }

  /// Maps a Firebase custom claim role string to [UserRole].
  UserRole _claimToUserRole(String claim) {
    switch (claim.toUpperCase()) {
      case 'SUPER_ADMIN':
      case 'ROLE_SUPER_ADMIN':
        return UserRole.superRole;
      case 'OPERATIONS_ADMIN':
      case 'FINANCE_ADMIN':
      case 'SECURITY_AUDITOR':
        return UserRole.admin;
      case 'AGENT':
      case 'ROLE_CUSTOMER_SUPPORT':
      case 'ROLE_DRIVER_SUPPORT':
      case 'DISPATCH_OPERATIONS':
        return UserRole.agent;
      case 'DRIVER':
        return UserRole.driver;
      default:
        return UserRole.customer;
    }
  }
}
