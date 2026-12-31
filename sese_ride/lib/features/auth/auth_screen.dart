import 'dart:async';
import 'dart:io' show Platform;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sese_core/sese_core.dart';

import 'auth_controller.dart';
import '../driver/presentation/driver_onboarding_screen.dart';
import '../home/customer_home_shell.dart';
import '../home/driver_home_shell.dart';
import '../permissions/permission_onboarding_gate.dart';
import '../referral/referral_input_widget.dart';
import '../settings/role_controller.dart';

/// Unified Authentication Screen for sese_ride.
/// Supports Customer and Driver authentication with dual action modes:
/// - Sign In (`isSignUpMode == false`, the default entry state)
/// - Create Account (`isSignUpMode == true`)
///
/// The active [UserRole] is pre-selected upstream by
/// `WelcomeRoleSelectionScreen` and passed in as [initialRole]. There is
/// deliberately NO in-screen Customer/Driver toggle: the role is stored in
/// the [AuthController] (`selectedRole`, mirrored to the auth repository via
/// `setPendingSelectedRole`) and applied silently to every sign-in, sign-up,
/// and OAuth request. Back navigation (app-bar arrow / system back) returns
/// to the Welcome screen because this screen is pushed, never replacing it.
///
/// Features:
/// 1. Warm Gold (`seseGold`) dynamic highlight for active action mode and role.
/// 2. Platform-aware social buttons: Google (Android/Web/iOS) and Apple (iOS).
/// 3. Sign In OAuth check: If document does NOT exist in `users`/`drivers`,
///    login is stopped and red SnackBar shown:
///    "Account does not exist. Please tap 'Create Account' to register."
/// 4. Create Account OAuth check: Extracts displayName, email, photoURL, and
///    pre-populates fields on the SAME screen for editing before final submission.
/// 5. OAuth buttons bypass Form key validation so empty field errors never block them.
class AuthScreen extends StatefulWidget {
  final AuthRepository? auth;
  final AuthController? controller;
  final UserRole initialRole;
  final bool initialSignUpMode;

  const AuthScreen({
    super.key,
    this.auth,
    this.controller,
    this.initialRole = UserRole.customer,
    this.initialSignUpMode = false,
  });

  @override
  State<AuthScreen> createState() => _AuthScreenState();
}

class _AuthScreenState extends State<AuthScreen> {
  final _formKey = GlobalKey<FormState>();

  late final AuthController _controller;
  late final AuthRepository _auth;

  final _firstNameController = TextEditingController();
  final _lastNameController = TextEditingController();
  final _emailController = TextEditingController();
  final _phoneController = TextEditingController();
  final _passwordController = TextEditingController();

  String? _selectedPhoneIsoCode;
  bool _obscurePassword = true;
  String? _enteredReferralCode;

  static const Color _seseGold = AppColors.seseGold;

  static const String _accountMissingMessage =
      "Account does not exist. Please tap 'Create Account' to register.";

  @override
  void initState() {
    super.initState();
    _auth = widget.auth ?? FirebaseAuthRepository();
    _controller = widget.controller ??
        AuthController(
          auth: _auth,
          initialRole: widget.initialRole,
          initialSignUpMode: widget.initialSignUpMode,
        );
    _controller.addListener(_onControllerUpdate);
  }

  void _onControllerUpdate() {
    if (!mounted) return;
    if (_controller.isOAuthPrePopulated) {
      if (_controller.firstName != _firstNameController.text) {
        _firstNameController.text = _controller.firstName;
      }
      if (_controller.lastName != _lastNameController.text) {
        _lastNameController.text = _controller.lastName;
      }
      if (_controller.email != _emailController.text && _controller.email.isNotEmpty) {
        _emailController.text = _controller.email;
      }
      if (_controller.phoneNumber != _phoneController.text && _controller.phoneNumber.isNotEmpty) {
        _phoneController.text = _controller.phoneNumber;
      }
    }
    setState(() {});
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerUpdate);
    if (widget.controller == null) {
      _controller.dispose();
    }
    _firstNameController.dispose();
    _lastNameController.dispose();
    _emailController.dispose();
    _phoneController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: Colors.red.shade700,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // ─── OAuth Authentication Pipeline ──────────────────────────────────────────

  Future<void> _handleOAuth(String provider) async {
    _controller.setLoading(true);
    _controller.clearError();

    try {
      if (provider == 'google') {
        final appUser = await _controller.continueWithGoogle(
          role: _controller.selectedRole,
        );

        if (!mounted) return;

        if (await _shouldPromptReferral(appUser)) {
          await _promptGoogleReferralOrSkip(appUser);
          await _markReferralHandled(appUser);
          if (!mounted) return;
        }

        final intendedRole = _controller.selectedRole;
        final routedUser = (intendedRole == UserRole.driver &&
                appUser.role != UserRole.driver)
            ? appUser.copyWith(
                role: UserRole.driver,
                isActive: false,
                verificationStatus: DriverVerification.pendingOnboarding,
              )
            : appUser;

        await RoleController.instance
            .activateMode(routedUser.uid, routedUser.role);

        if (!mounted) return;

        if (routedUser.role == UserRole.driver) {
          if (routedUser.isPendingOnboarding) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: const Text(
                  'No driver profile found yet — complete setup to start earning.',
                ),
                backgroundColor: Theme.of(context).colorScheme.primary,
                behavior: SnackBarBehavior.floating,
              ),
            );
            Navigator.of(context).pushAndRemoveUntil(
              MaterialPageRoute(
                builder: (_) =>
                    DriverOnboardingScreen(user: routedUser, auth: _auth),
              ),
              (route) => false,
            );
          } else {
            Navigator.of(context).pushAndRemoveUntil(
              MaterialPageRoute(
                builder: (_) => PermissionOnboardingGate.wrap(
                  user: routedUser,
                  role: UserRole.driver,
                  auth: _auth,
                  child: DriverHomeShell(user: routedUser, auth: _auth),
                ),
              ),
              (route) => false,
            );
          }
        } else {
          // Customer role -> CustomerHomeShell
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Welcome, ${routedUser.fullName.isNotEmpty ? routedUser.fullName : routedUser.email}!',
              ),
              backgroundColor: Theme.of(context).colorScheme.primary,
              behavior: SnackBarBehavior.floating,
            ),
          );
          Navigator.of(context).pushAndRemoveUntil(
            MaterialPageRoute(
              builder: (_) => PermissionOnboardingGate.wrap(
                user: routedUser,
                role: routedUser.role,
                auth: _auth,
                child: CustomerHomeShell(user: routedUser, auth: _auth),
              ),
            ),
            (route) => false,
          );
        }
        return;
      }

      if (provider != 'apple') {
        throw Exception('Unsupported provider: $provider');
      }

      final fbAuth = fb.FirebaseAuth.instance;
      final appleProvider = fb.AppleAuthProvider();
      final credential = await fbAuth.signInWithProvider(appleProvider);

      final firebaseUser = credential.user;
      if (firebaseUser == null) {
        throw Exception('User authentication failed.');
      }

      final uid = firebaseUser.uid;
      final isDriver = _controller.selectedRole == UserRole.driver;
      final targetCollection = isDriver ? 'drivers' : 'users';

      final firestore = FirebaseFirestore.instance;

      final docByUid = await firestore.collection(targetCollection).doc(uid).get();
      final docExists = docByUid.exists && docByUid.data() != null;

      if (!_controller.isSignUpMode) {
        // ─── Mode A: SIGN IN ──────────────────────────────────────────────────
        if (docExists) {
          final appUser = await _fetchExistingAppUser(firebaseUser, _controller.selectedRole);
          if (mounted) {
            _routeToHome(appUser);
          }
        } else {
          try {
            await _auth.signOut();
          } catch (_) {}
          _showError(_accountMissingMessage);
        }
      } else {
        // ─── Mode B: CREATE ACCOUNT ───────────────────────────────────────────
        // Check if an existing registered account already exists for this user
        final driverDoc = await firestore.collection('drivers').doc(uid).get();
        final userDoc = await firestore.collection('users').doc(uid).get();
        if (driverDoc.exists || userDoc.exists) {
          final existingAppUser = await _fetchExistingAppUser(firebaseUser, _controller.selectedRole);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Welcome back, ${existingAppUser.fullName.isNotEmpty ? existingAppUser.fullName : existingAppUser.email}!',
                ),
                backgroundColor: Colors.green.shade800,
                behavior: SnackBarBehavior.floating,
              ),
            );
            _routeToHome(existingAppUser);
          }
          return;
        }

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

        if (isDriver) {
          final driverDocRef = firestore.collection('drivers').doc(uid);
          final existingDoc = await driverDocRef.get();
          final existingData = existingDoc.data();

          final driverData = <String, dynamic>{
            'uid': uid,
            'email': firebaseUser.email ?? '',
            'displayName': displayName,
            'fullName': displayName.isNotEmpty ? displayName : (firebaseUser.email ?? ''),
            'firstName': firstName,
            'lastName': lastName,
            'photoURL': firebaseUser.photoURL ?? '',
            'photoUrl': firebaseUser.photoURL ?? '',
            'role': 'driver',
            'profileStatus': existingData?['profileStatus'] ?? DriverVerification.pendingOnboarding,
            'isProfileVerified': existingData?['isProfileVerified'] ?? false,
            'isVehicleVerified': existingData?['isVehicleVerified'] ?? false,
            'canGoOnline': existingData?['canGoOnline'] ?? false,
            'isActive': existingData?['isActive'] ?? false,
            'createdAt': existingData?['createdAt'] ?? FieldValue.serverTimestamp(),
          };
          if (firebaseUser.phoneNumber != null && firebaseUser.phoneNumber!.trim().isNotEmpty) {
            driverData['phoneNumber'] = firebaseUser.phoneNumber!.trim();
          }
          await driverDocRef.set(driverData, SetOptions(merge: true));

          final appUser = AppUser(
            uid: uid,
            fullName: displayName.isNotEmpty ? displayName : (firebaseUser.email ?? ''),
            email: firebaseUser.email ?? '',
            phoneNumber: firebaseUser.phoneNumber ?? '',
            role: UserRole.driver,
            isActive: false,
            createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
            photoUrl: firebaseUser.photoURL ?? '',
            verificationStatus: DriverVerification.pendingOnboarding,
          );

          if (mounted) {
            _routeToHome(appUser);
          }
        } else {
          final userDocRef = firestore.collection('users').doc(uid);
          final existingDoc = await userDocRef.get();
          final existingData = existingDoc.data();

          final userData = <String, dynamic>{
            'uid': uid,
            'email': firebaseUser.email ?? '',
            'displayName': displayName,
            'fullName': displayName.isNotEmpty ? displayName : (firebaseUser.email ?? ''),
            'firstName': firstName,
            'lastName': lastName,
            'photoURL': firebaseUser.photoURL ?? '',
            'photoUrl': firebaseUser.photoURL ?? '',
            'role': 'customer',
            'isActive': true,
            'createdAt': existingData?['createdAt'] ?? FieldValue.serverTimestamp(),
          };
          if (firebaseUser.phoneNumber != null && firebaseUser.phoneNumber!.trim().isNotEmpty) {
            userData['phoneNumber'] = firebaseUser.phoneNumber!.trim();
          }
          await userDocRef.set(userData, SetOptions(merge: true));

          final appUser = AppUser(
            uid: uid,
            fullName: displayName.isNotEmpty ? displayName : (firebaseUser.email ?? ''),
            email: firebaseUser.email ?? '',
            phoneNumber: firebaseUser.phoneNumber ?? '',
            role: UserRole.customer,
            isActive: true,
            createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
            photoUrl: firebaseUser.photoURL ?? '',
          );

          if (mounted) {
            _routeToHome(appUser);
          }
        }
      }
    } on fb.FirebaseAuthException catch (e) {
      if (e.code == 'driver-account-missing') {
        try {
          await _auth.signOut();
        } catch (_) {}
        _showError(_accountMissingMessage);
      } else if (e.code == 'account-exists-with-different-credential' &&
          e.credential != null &&
          _auth is FirebaseAuthRepository &&
          mounted) {
        await _showLinkGoogleWithPasswordDialog(
          email: (e.email ?? _emailController.text).trim(),
          pendingCredential: e.credential!,
        );
      } else if (e.code != 'google-sign-in-cancelled' && e.code != 'canceled') {
        _showError(_mapAuthError(e.code, message: e.message));
      }
    } on FirebaseException catch (e) {
      debugPrint('AuthScreen._handleOAuth FirebaseException(${e.code}): ${e.message}');
      _showError(_mapAuthError(e.code, message: e.message));
    } on PlatformException catch (e) {
      debugPrint('AuthScreen._handleOAuth PlatformException(${e.code}): ${e.message}');
      if (e.code != 'sign_in_canceled' && e.code != 'canceled') {
        _showError(_mapAuthError(e.code, message: e.message));
      }
    } catch (e) {
      debugPrint('AuthScreen._handleOAuth unexpected error: $e');
      final lower = e.toString().toLowerCase();
      final isNetwork = lower.contains('socketexception') ||
          lower.contains('network') ||
          lower.contains('timeout') ||
          lower.contains('failed host lookup');
      _showError(
        isNetwork
            ? 'Network connection error. Please check your internet connection and try again.'
            : 'Unable to complete sign-in right now. Please try again.',
      );
    } finally {
      if (mounted) _controller.setLoading(false);
    }
  }

  Future<AppUser> _fetchExistingAppUser(fb.User firebaseUser, UserRole selectedRole) async {
    final firestore = FirebaseFirestore.instance;
    final isDriver = selectedRole == UserRole.driver;
    final collection = isDriver ? 'drivers' : 'users';

    final doc = await firestore.collection(collection).doc(firebaseUser.uid).get();
    if (doc.exists && doc.data() != null) {
      final data = Map<String, dynamic>.from(doc.data()!);
      data['uid'] = firebaseUser.uid;
      data['email'] = firebaseUser.email ?? data['email'] ?? '';
      data.putIfAbsent('role', () => isDriver ? 'driver' : 'customer');
      data.putIfAbsent(
        'photoUrl',
        () => data['photoURL'] ?? firebaseUser.photoURL ?? '',
      );
      return AppUser.fromMap(data);
    }

    return AppUser(
      uid: firebaseUser.uid,
      fullName: firebaseUser.displayName ?? firebaseUser.email ?? '',
      email: firebaseUser.email ?? '',
      phoneNumber: firebaseUser.phoneNumber ?? '',
      role: selectedRole,
      isActive: !isDriver,
      createdAt: firebaseUser.metadata.creationTime ?? DateTime.now(),
      photoUrl: firebaseUser.photoURL ?? '',
    );
  }

  // ─── Email / Password Submission ────────────────────────────────────────────

  Future<void> _submitEmailPassword() async {
    if (!_formKey.currentState!.validate()) return;

    final email = _emailController.text.trim();
    final password = _passwordController.text;

    _controller.email = email;
    _controller.password = password;
    _controller.firstName = _firstNameController.text.trim();
    _controller.lastName = _lastNameController.text.trim();
    _controller.phoneNumber = _phoneController.text.trim();

    _controller.setLoading(true);
    _controller.clearError();

    if (email.isEmpty) {
      _showError('Please enter your email address.');
      _controller.setLoading(false);
      return;
    }
    if (password.isEmpty) {
      _showError('Please enter your password.');
      _controller.setLoading(false);
      return;
    }

    try {
      if (!_controller.isSignUpMode) {
        // Sign In Flow (smart: routes to stored role/onboarding state cleanly)
        final user = await _auth.signInWithEmailPassword(
          email: email,
          password: password,
          selectedRole: _controller.selectedRole,
        );

        if (mounted) _routeToHome(user);
      } else {
        // Create Account Flow
        final fullName =
            '${_firstNameController.text.trim()} ${_lastNameController.text.trim()}'.trim();

        final phoneNormalized = SesePhoneSanitizer.normalize(
          _phoneController.text.trim(),
          defaultIsoCode: _selectedPhoneIsoCode,
        );

        final repo = _auth is FirebaseAuthRepository
            ? _auth
            : null;
        final AppUser appUser;
        if (repo != null) {
          appUser = await repo.registerWithReferral(
            fullName: fullName,
            email: email,
            phoneNumber: phoneNormalized,
            password: password.isNotEmpty
                ? password
                : 'OAuth-Registered-User-123!',
            role: _controller.selectedRole,
            // Referral attribution is server-minted post-verification;
            // no client-side claim is accepted (see
            // firebase_auth_repository.dart + firestore.rules).
            referredBy: null,
          );
        } else {
          appUser = await _auth.register(
            fullName: fullName,
            email: email,
            phoneNumber: phoneNormalized,
            password: password.isNotEmpty
                ? password
                : 'OAuth-Registered-User-123!',
            role: _controller.selectedRole,
          );
        }

        if (!mounted) return;

        if (_enteredReferralCode != null && _enteredReferralCode!.isNotEmpty) {
          try {
            await const ReferralService().applyReferralCode(_enteredReferralCode!);
          } catch (_) {}
        }
        await _markReferralHandled(appUser);

        if (!mounted) return;

        if (_controller.selectedRole == UserRole.driver) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text(
                'Driver account created! Proceed to Step 2: Personal Information.',
              ),
              backgroundColor: Colors.green.shade800,
              behavior: SnackBarBehavior.floating,
            ),
          );
          Navigator.of(context).pushAndRemoveUntil(
            MaterialPageRoute(
              builder: (_) => DriverOnboardingScreen(user: appUser, auth: _auth),
            ),
            (route) => false,
          );
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Welcome, $fullName! Your account is ready.'),
              backgroundColor: Colors.green.shade800,
              behavior: SnackBarBehavior.floating,
            ),
          );
          _routeToHome(appUser);
        }
      }
    } on fb.FirebaseAuthException catch (e) {
      if (e.code == 'email-already-in-use' && _controller.isSignUpMode) {
        // User already has an account. Attempt to sign them in with the provided password
        try {
          final existingUser = await _auth.signInWithEmailPassword(
            email: email,
            password: password,
            selectedRole: _controller.selectedRole,
          );
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Account already exists. Welcome back, ${existingUser.fullName.isNotEmpty ? existingUser.fullName : existingUser.email}!',
                ),
                backgroundColor: Colors.green.shade800,
                behavior: SnackBarBehavior.floating,
              ),
            );
            _routeToHome(existingUser);
            return;
          }
        } catch (_) {
          // If sign in with password failed, display the clear message with option to sign in
          _showError(
            'An account with this email already exists. Please verify your password or tap Forgot Password.',
          );
          return;
        }
      } else if (e.code == 'user-not-found' && !_controller.isSignUpMode) {
        _controller.setSignUpMode(true);
        _showError('No account found for this email. Enter your name and phone to create one.');
      } else if (e.code == 'driver-account-missing') {
        _controller.setSignUpMode(true);
        _showError('Please complete your details below to register your Driver account.');
      } else {
        _showError(_mapAuthError(e.code, message: e.message));
      }
    } on FirebaseException catch (e) {
      _showError(_mapAuthError(e.code, message: e.message));
    } on PlatformException catch (e) {
      _showError(_mapAuthError(e.code, message: e.message));
    } catch (e) {
      debugPrint('AuthScreen._submitEmailPassword unexpected error: $e');
      final lower = e.toString().toLowerCase();
      final isNetwork = lower.contains('socketexception') ||
          lower.contains('network') ||
          lower.contains('timeout') ||
          lower.contains('failed host lookup');
      _showError(
        isNetwork
            ? 'Network connection error. Please check your internet connection and try again.'
            : 'Unable to complete sign-in right now. Please try again.',
      );
    } finally {
      if (mounted) _controller.setLoading(false);
    }
  }

  void _routeToHome(AppUser user) {
    final intendedRole = _controller.selectedRole;
    final routedUser = (intendedRole == UserRole.driver &&
            user.role != UserRole.driver)
        ? user.copyWith(
            role: UserRole.driver,
            isActive: false,
            verificationStatus: DriverVerification.pendingOnboarding,
          )
        : user;
    unawaited(RoleController.instance.activateMode(routedUser.uid, routedUser.role));
    if (routedUser.role == UserRole.driver) {
      if (routedUser.isPendingOnboarding) {
        Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(
            builder: (_) => DriverOnboardingScreen(user: routedUser, auth: _auth),
          ),
          (route) => false,
        );
        return;
      }
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => PermissionOnboardingGate.wrap(
            user: routedUser,
            role: UserRole.driver,
            auth: _auth,
            child: DriverHomeShell(user: routedUser, auth: _auth),
          ),
        ),
        (route) => false,
      );
    } else {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => PermissionOnboardingGate.wrap(
            user: routedUser,
            role: routedUser.role,
            auth: _auth,
            child: CustomerHomeShell(user: routedUser, auth: _auth),
          ),
        ),
        (route) => false,
      );
    }
  }

  String _mapAuthError(String code, {String? message}) {
    switch (code) {
      case 'driver-account-missing':
        return _accountMissingMessage;
      case 'user-not-found':
        return 'No account found with this email. Please check your email or create an account.';
      case 'wrong-password':
        return 'Incorrect email or password. Please verify your credentials and try again.';
      case 'invalid-credential':
        return 'Invalid email or password. Please verify your credentials and try again.';
      case 'invalid-email':
        return 'Please enter a valid email address.';
      case 'email-already-in-use':
      case 'already-exists':
        return (message != null && message.trim().isNotEmpty)
            ? message.trim()
            : IdentifierAvailabilityResult.genericConflictMessage;
      case 'account-exists-with-different-credential':
      case 'credential-already-in-use':
      case 'provider-already-linked':
        return (message != null && message.trim().isNotEmpty)
            ? message.trim()
            : 'This email is already registered with another sign-in method. Please sign in with your password to link Google.';
      case 'permission-denied':
        return 'Unable to save profile due to a permission error. Please try again or contact support.';
      case 'unavailable':
        return 'Service temporarily unavailable. Please check your internet connection and try again.';
      case 'requires-recent-login':
      case 'reauth-required':
        return 'For security, please sign out and sign back in, then try again.';
      case 'operation-not-allowed':
        return 'This sign-in method is currently disabled. Please contact support.';
      case 'user-token-expired':
      case 'no-current-user':
        return 'Your session expired. Please sign in again.';
      case 'no-email':
        return 'No email address is available for this account. Please contact support.';
      case 'weak-password':
        return 'Password must be at least 6 characters.';
      case 'user-disabled':
        return 'This account has been disabled. Please contact support.';
      case 'too-many-requests':
        return 'Too many failed attempts. Please wait a few moments and try again.';
      case 'network-request-failed':
      case 'network_error':
        return 'Network connection error. Please check your internet connection.';
      case 'channel-error':
        return 'Unable to establish connection. Please check your email, password, and internet connection.';
      case 'firebase-uninitialized':
        return 'System initialization error. Please restart the app.';
      case 'unauthorized-domain':
        return 'This web domain is not yet authorized for sign-in. Please contact support.';
      case 'popup-blocked':
        return 'Sign-in popup was blocked by your browser. Please allow popups and try again.';
      case 'popup-closed-by-user':
      case 'cancelled-popup-request':
        return 'Google sign-in was cancelled.';
      case 'app-check-token-invalid':
      case 'firebase-app-check-token-is-invalid':
      case 'internal-error':
        return 'Security verification failed on web. Please refresh and try again, or contact support.';
      default:
        final trimmed = message?.trim() ?? '';
        if (trimmed.isNotEmpty &&
            trimmed.toLowerCase() != 'error' &&
            !trimmed.toLowerCase().contains('com.sesetech') &&
            !trimmed.toLowerCase().contains('requests from this android client') &&
            !trimmed.toLowerCase().contains('channel-error') &&
            !trimmed.toLowerCase().contains('platformexception') &&
            !trimmed.toLowerCase().contains('exception') &&
            !trimmed.contains('{') &&
            !trimmed.contains(']')) {
          return trimmed;
        }
        return 'Authentication failed. Please verify your details and try again.';
    }
  }

  Future<void> _showLinkGoogleWithPasswordDialog({
    required String email,
    required fb.AuthCredential pendingCredential,
  }) async {
    final passwordCtrl = TextEditingController();
    bool linking = false;
    String? dialogError;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.link_rounded, color: AppColors.seseGold),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Link Google Account',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'An account already exists for $email. Enter your password once to sign in and link your Google account.',
                style: const TextStyle(fontSize: 13, color: Colors.grey),
              ),
              const SizedBox(height: 16),
              TextField(
                key: const Key('link_google_password_field'),
                controller: passwordCtrl,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Account Password',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.lock_outline),
                ),
              ),
              if (dialogError != null) ...[
                const SizedBox(height: 8),
                Text(
                  dialogError!,
                  style: TextStyle(
                    color: Theme.of(ctx).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: linking ? null : () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('link_google_submit_button'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
              ),
              onPressed: linking
                  ? null
                  : () async {
                      final pwd = passwordCtrl.text;
                      if (pwd.isEmpty) {
                        setDialogState(
                          () => dialogError = 'Please enter your password.',
                        );
                        return;
                      }
                      setDialogState(() {
                        linking = true;
                        dialogError = null;
                      });
                      try {
                        final repo = _auth as FirebaseAuthRepository;
                        final linkedUser =
                            await repo.linkGoogleCredentialWithPassword(
                          email: email,
                          password: pwd,
                          pendingCredential: pendingCredential,
                          selectedRole: _controller.selectedRole,
                        );
                        if (!ctx.mounted) return;
                        Navigator.of(ctx).pop();
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: const Text(
                              'Google account linked! Signing you in...',
                            ),
                            backgroundColor: Colors.green.shade800,
                            behavior: SnackBarBehavior.floating,
                          ),
                        );
                        _routeToHome(linkedUser);
                      } on fb.FirebaseAuthException catch (e) {
                        if (!ctx.mounted) return;
                        setDialogState(() {
                          linking = false;
                          dialogError = _mapAuthError(e.code, message: e.message);
                        });
                      } catch (_) {
                        if (!ctx.mounted) return;
                        setDialogState(() {
                          linking = false;
                          dialogError =
                              'Unable to link Google account. Please check your password and try again.';
                        });
                      }
                    },
              child: linking
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black,
                      ),
                    )
                  : const Text('Sign In & Link'),
            ),
          ],
        ),
      ),
    );
    Future.delayed(const Duration(milliseconds: 500), () {
      try {
        passwordCtrl.dispose();
      } catch (_) {}
    });
  }

  void _showForgotPasswordDialog() {
    final resetEmailCtrl = TextEditingController(text: _emailController.text.trim());
    bool sending = false;
    String? resetError;

    showDialog<void>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Row(
            children: [
              Icon(Icons.lock_reset, color: AppColors.seseGold),
              SizedBox(width: 8),
              Text('Reset Password', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Enter your registered email address and we will send you a password reset link.',
                style: TextStyle(fontSize: 13, color: Colors.grey),
              ),
              const SizedBox(height: 16),
              TextField(
                key: const Key('forgot_password_email_field'),
                controller: resetEmailCtrl,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(
                  labelText: 'Email Address',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.email_outlined),
                ),
              ),
              if (resetError != null) ...[
                const SizedBox(height: 8),
                Text(
                  resetError!,
                  style: TextStyle(
                    color: Theme.of(ctx).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: sending ? null : () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('forgot_password_submit_button'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black,
              ),
              onPressed: sending
                  ? null
                  : () async {
                      final email = resetEmailCtrl.text.trim();
                      if (email.isEmpty || !email.contains('@')) {
                        setDialogState(() => resetError = 'Please enter a valid email address.');
                        return;
                      }
                      setDialogState(() {
                        sending = true;
                        resetError = null;
                      });
                      try {
                        await _auth.sendPasswordResetEmail(email: email);
                        if (!ctx.mounted) return;
                        Navigator.of(ctx).pop();
                        ScaffoldMessenger.of(ctx).showSnackBar(
                          const SnackBar(
                            content: Text('Password reset email sent! Please check your inbox.'),
                            backgroundColor: Colors.green,
                          ),
                        );
                      } catch (e) {
                        if (!ctx.mounted) return;
                        setDialogState(() {
                          sending = false;
                          resetError = e is fb.FirebaseAuthException
                              ? _mapAuthError(e.code, message: e.message)
                              : 'Unable to send reset email. Please try again.';
                        });
                      }
                    },
              child: sending
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black),
                    )
                  : const Text('Send Reset Link'),
            ),
          ],
        ),
      ),
    );
  }

  Future<bool> _shouldPromptReferral(AppUser user) async {
    if (user.referredBy.trim().isNotEmpty) {
      return false;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final handled = prefs.getBool('referral_prompt_handled_${user.uid}') ?? false;
      if (handled) return false;

      // Never re-prompt existing accounts signing in on a new device/reinstall.
      final accountAge = DateTime.now().difference(user.createdAt);
      if (!_controller.isSignUpMode && accountAge.inMinutes > 5) {
        await _markReferralHandled(user);
        return false;
      }

      // Check server-side flag so skipped/submitted referrals never re-prompt across devices.
      final col = user.role == UserRole.driver ? 'drivers' : 'users';
      final snap = await FirebaseFirestore.instance.collection(col).doc(user.uid).get();
      final data = snap.data();
      if (data != null &&
          (data['referralPromptHandled'] == true ||
              (data['referredBy']?.toString().trim().isNotEmpty ?? false))) {
        await prefs.setBool('referral_prompt_handled_${user.uid}', true);
        return false;
      }

      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _markReferralHandled(AppUser user) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('referral_prompt_handled_${user.uid}', true);
    } catch (_) {}
    try {
      final col = user.role == UserRole.driver ? 'drivers' : 'users';
      await FirebaseFirestore.instance
          .collection(col)
          .doc(user.uid)
          .set({'referralPromptHandled': true}, SetOptions(merge: true));
    } catch (_) {}
  }

  Future<void> _promptGoogleReferralOrSkip(AppUser appUser) async {
    String? typedCode;
    String? resolvedId;
    bool isSubmitting = false;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      isDismissible: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (modalCtx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            return Padding(
              padding: EdgeInsets.only(
                left: 24,
                right: 24,
                top: 20,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.grey.shade300,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: _seseGold.withOpacity(0.18),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.card_giftcard_rounded,
                          color: Color(0xFFD97706),
                          size: 26,
                        ),
                      ),
                      const SizedBox(width: 14),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Have a Referral Code?',
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            SizedBox(height: 2),
                            Text(
                              'Enter a verified Member ID or skip to continue.',
                              style: TextStyle(
                                fontSize: 13,
                                color: Colors.black54,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  ReferralInputWidget(
                    referralService: const ReferralService(),
                    onResolved: (refId) {
                      setModalState(() => resolvedId = refId);
                    },
                    onDetailsResolved: (refId, code) {
                      setModalState(() {
                        resolvedId = refId;
                        typedCode = code;
                      });
                    },
                  ),
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: isSubmitting
                              ? null
                              : () => Navigator.of(ctx).pop(),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            side: BorderSide(color: Colors.grey.shade300),
                          ),
                          child: const Text(
                            'Skip',
                            style: TextStyle(
                              color: Colors.black87,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: ElevatedButton(
                          onPressed: isSubmitting
                              ? null
                              : () async {
                                  final code = typedCode?.trim().toUpperCase();
                                  if (code == null || code.isEmpty || resolvedId == null) {
                                    // Nothing entered or invalid -> continue smoothly without blocking
                                    Navigator.of(ctx).pop();
                                    return;
                                  }
                                  setModalState(() => isSubmitting = true);
                                  try {
                                    final success = await const ReferralService().applyReferralCode(code);
                                    if (success && mounted) {
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        SnackBar(
                                          content: Text('Referral $code applied successfully!'),
                                          backgroundColor: Colors.green.shade800,
                                        ),
                                      );
                                    }
                                  } catch (_) {}
                                  if (ctx.mounted) Navigator.of(ctx).pop();
                                },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: _seseGold,
                            foregroundColor: Colors.black87,
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          child: isSubmitting
                              ? const SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Text(
                                  'Continue',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ─── UI Widgets ─────────────────────────────────────────────────────────────

  bool get _isAppleSupported {
    if (kIsWeb) return false;
    return Platform.isIOS || Platform.isMacOS;
  }

  @override
  Widget build(BuildContext context) {
    final isSignUp = _controller.isSignUpMode;
    final isDriver = _controller.selectedRole == UserRole.driver;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final inputFillColor =
        Theme.of(context).colorScheme.surfaceContainerHighest;

    InputDecoration buildInputDecoration({
      required String labelText,
      String? hintText,
      required IconData prefixIcon,
      Widget? suffixIcon,
    }) {
      return InputDecoration(
        labelText: labelText,
        hintText: hintText,
        filled: true,
        fillColor: inputFillColor,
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
        prefixIcon: Icon(prefixIcon),
        suffixIcon: suffixIcon,
      );
    }

    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          key: const Key('auth_screen_back_button'),
          icon: const Icon(Icons.arrow_back_rounded),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            // 16px side gutters keep cards/fields edge-to-edge on phones;
            // the 420 cap only centers content on tablets/desktop.
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Brand Logo & Title — use the official SeSe mark, not a generic icon.
                    Center(
                      child: SeSeLogo(size: 96, variant: SeSeLogoVariant.ride),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'SeSe Ride',
                      style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.5,
                          ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      isSignUp
                          ? 'Create your ${isDriver ? "Driver" : "Customer"} account'
                          : 'Welcome back! Sign in as ${isDriver ? "Driver" : "Customer"}',
                      style: Theme.of(context).textTheme.bodyMedium,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 20),

                    // Action Mode Selector (Sign In vs Create Account Toggle)
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: isDark ? const Color(0xFF2A2A2A) : Colors.grey.shade200,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: _ModeToggleButton(
                              title: 'Sign In',
                              isSelected: !isSignUp,
                              onTap: _controller.isLoading
                                  ? null
                                  : () => _controller.setSignUpMode(false),
                            ),
                          ),
                          Expanded(
                            child: _ModeToggleButton(
                              title: 'Create Account',
                              isSelected: isSignUp,
                              onTap: _controller.isLoading
                                  ? null
                                  : () => _controller.setSignUpMode(true),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 20),

                    // 3. Platform-aware Social Sign-In Buttons (Bypasses Form validation)
                    GoogleSignInButton(
                      text: isSignUp ? 'Sign up with Google' : 'Continue with Google',
                      onPressed: () {
                        if (!_controller.isLoading) _handleOAuth('google');
                      },
                    ),

                    if (_isAppleSupported) ...[
                      const SizedBox(height: 10),
                      AppleSignInButton(
                        text: isSignUp ? 'Sign up with Apple' : 'Continue with Apple',
                        onPressed: () {
                          if (!_controller.isLoading) _handleOAuth('apple');
                        },
                      ),
                    ],

                    const SizedBox(height: 18),
                    const Row(
                      children: [
                        Expanded(child: SizedBox(height: 12)),
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 10),
                          child: Text('or continue with email',
                              style: TextStyle(color: Colors.grey, fontSize: 13)),
                        ),
                        Expanded(child: SizedBox(height: 12)),
                      ],
                    ),
                    const SizedBox(height: 18),

                    // 4. Form Fields
                    if (isSignUp) ...[
                      Row(
                        children: [
                          Expanded(
                            child: TextFormField(
                              controller: _firstNameController,
                              textCapitalization: TextCapitalization.words,
                              decoration: buildInputDecoration(
                                labelText: 'First Name',
                                prefixIcon: Icons.person_outline,
                              ),
                              validator: (v) {
                                if (v == null || v.trim().isEmpty) {
                                  return 'Required';
                                }
                                return null;
                              },
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextFormField(
                              controller: _lastNameController,
                              textCapitalization: TextCapitalization.words,
                              decoration: buildInputDecoration(
                                labelText: 'Last Name',
                                prefixIcon: Icons.person_outline,
                              ),
                              validator: (v) {
                                if (v == null || v.trim().isEmpty) {
                                  return 'Required';
                                }
                                return null;
                              },
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      SesePhoneInputField(
                        controller: _phoneController,
                        labelText: 'Phone Number',
                        hintText: '8012345678',
                        onPhoneNumberChanged: (pn) {
                          _selectedPhoneIsoCode = pn.isoCode;
                        },
                        validator: (v) {
                          if (v == null || v.trim().isEmpty) {
                            return 'Phone number is required';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 12),
                      ReferralInputWidget(
                        referralService:
                            const ReferralService(),
                        onResolved: (_) {},
                        onDetailsResolved: (_, code) {
                          _enteredReferralCode = code;
                        },
                      ),
                      const SizedBox(height: 12),
                    ],

                    TextFormField(
                      controller: _emailController,
                      keyboardType: TextInputType.emailAddress,
                      decoration: buildInputDecoration(
                        labelText: 'Email Address',
                        prefixIcon: Icons.email_outlined,
                      ),
                      validator: (v) {
                        if (v == null || v.trim().isEmpty) return 'Email is required';
                        if (!v.contains('@')) return 'Enter a valid email address';
                        return null;
                      },
                    ),
                    const SizedBox(height: 12),

                    TextFormField(
                      controller: _passwordController,
                      obscureText: _obscurePassword,
                      decoration: buildInputDecoration(
                        labelText: isSignUp && _controller.isOAuthPrePopulated
                            ? 'Set Password (Optional for OAuth)'
                            : 'Password',
                        prefixIcon: Icons.lock_outlined,
                        suffixIcon: IconButton(
                          icon: Icon(
                            _obscurePassword
                                ? Icons.visibility
                                : Icons.visibility_off,
                          ),
                          onPressed: () => setState(
                            () => _obscurePassword = !_obscurePassword,
                          ),
                        ),
                      ),
                      validator: (v) {
                        if (isSignUp && _controller.isOAuthPrePopulated) {
                          return null; // Optional if signing up with Google/Apple
                        }
                        if (v == null || v.isEmpty) return 'Password is required';
                        if (v.length < 6) {
                          return 'Password must be at least 6 characters';
                        }
                        return null;
                      },
                    ),
                    if (!isSignUp) ...[
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          key: const Key('forgot_password_button'),
                          onPressed: _showForgotPasswordDialog,
                          style: TextButton.styleFrom(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: const Text(
                            'Forgot Password?',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: AppColors.seseGold,
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),

                    // 5. Main Action Button (Single dynamic button directly underneath Password)
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        key: Key(isSignUp
                            ? 'create_account_submit_button'
                            : 'sign_in_submit_button'),
                        onPressed: _controller.isLoading
                            ? null
                            : _submitEmailPassword,
                        style: FilledButton.styleFrom(
                          backgroundColor: _seseGold,
                          foregroundColor: Colors.black87,
                          disabledBackgroundColor:
                              _seseGold.withValues(alpha: 0.5),
                          minimumSize: const Size(double.infinity, 54),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          elevation: 0,
                        ),
                        child: _controller.isLoading
                            ? const SizedBox(
                                height: 22,
                                width: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.5,
                                  color: Colors.black87,
                                ),
                              )
                            : Text(
                                isSignUp ? 'Create Account' : 'Sign In',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 16,
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    const LegalAuthDisclaimer(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Mode toggle button with Warm Gold active highlight and dimmed inactive state.
class _ModeToggleButton extends StatelessWidget {
  final String title;
  final bool isSelected;
  final VoidCallback? onTap;

  const _ModeToggleButton({
    required this.title,
    required this.isSelected,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: isSelected ? AppColors.seseGold : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          boxShadow: isSelected
              ? [
                  BoxShadow(
                    color: AppColors.seseGold.withValues(alpha: 0.3),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ]
              : null,
        ),
        child: Text(
          title,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 15,
            color: isSelected
                ? Colors.black87
                : (isDark ? Colors.grey.shade400 : Colors.grey.shade600),
          ),
        ),
      ),
    );
  }
}
