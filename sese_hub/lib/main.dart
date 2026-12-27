import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter_android/google_maps_flutter_android.dart';
import 'package:google_maps_flutter_platform_interface/google_maps_flutter_platform_interface.dart';
import 'package:sese_core/sese_core.dart';
import 'firebase_options.dart';
import 'features/auth/login_page.dart';
import 'features/config/services/system_config_service.dart';
import 'features/dashboard/presentation/adaptive_view_wrapper.dart';
import 'features/dashboard/presentation/hub_dashboard_screen.dart';
import 'features/dashboard/services/hub_push_router.dart';
import 'features/dashboard/services/hub_route_persistence.dart';
import 'features/dashboard/services/view_mode_controller.dart';
import 'features/staff/services/hub_access_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform)
      .timeout(const Duration(seconds: 6), onTimeout: () => Firebase.app());

  // App Check is enforced on Firestore: MUST be activated BEFORE
  // any Firestore settings or network calls so all requests carry attestation headers.
  await AppCheckService.initialize(appId: 'sese_hub').timeout(
    const Duration(seconds: 4),
    onTimeout: () {
      debugPrint('sese_hub: AppCheckService.initialize timed out; continuing launch.');
    },
  );

  // Execute client-side zero-trust security & anti-tampering verification (bounded timeout).
  SecurityCheckResult? securityResult;
  try {
    securityResult = await SecurityBootstrapService.instance
        .verifyAppIntegrity()
        .timeout(const Duration(seconds: 4));
  } catch (e) {
    debugPrint('sese_hub security check fallback: $e');
  }

  // Enable offline persistence with bounded 50 MB cache for fast Hub loads without disk bloat.
  try {
    FirebaseFirestore.instance.settings = const Settings(
      persistenceEnabled: true,
      cacheSizeBytes: 50 * 1024 * 1024,
    );
  } catch (e) {
    debugPrint('Hub Firestore persistence error: $e');
  }

  // Prime local storage cache.
  await LocalCacheService.instance.init();

  // Hydrate cached active map provider & credentials immediately so Live Map
  // reflects system_config/api_keys on first frame without waiting for network.
  await MapConfigController.instance.hydrateFromCache();
  unawaited(_warmUpHubGoogleMapsRenderer());

  // Prime server-driven assets cache in persistent storage.
  unawaited(IconCacheService.instance.initialize());

  // Prime cached country code with bounded timeout so cold start never hangs.
  unawaited(
    CountryDetectionService.instance
        .detectCountryCode()
        .timeout(const Duration(seconds: 4))
        .catchError((_) => ''),
  );

  // Initialize enterprise silent crash logging & error recovery handlers.
  CrashReporterService.initialize(appName: 'sese_hub');

  // Start background network reachability monitoring for instant top warning banner.
  NetworkStatusService.instance.startMonitoring();

  // Unified high-priority push (escalations, announcements) with chime.
  // Staff topics subscribe after qualification (dashboard shell).
  // ignore: discarded_futures
  PushNotificationService.init(onTap: _handlePushTap);

  // Prime persisted ViewMode preference (auto, mobile, desktop).
  await ViewModeController.instance.load();

  runApp(MyApp(showSplash: true, securityResult: securityResult));
}

/// Ensures Google Maps latest Android renderer is warmed up before mounting
/// [GoogleMap] views inside [DriverManagementScreen].
Future<void> _warmUpHubGoogleMapsRenderer() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  try {
    final impl = GoogleMapsFlutterPlatform.instance;
    if (impl is GoogleMapsFlutterAndroid) {
      impl.useAndroidViewSurface = true;
      await impl
          .initializeWithRenderer(AndroidMapRenderer.latest)
          .timeout(const Duration(milliseconds: 1800));
    }
  } catch (e) {
    debugPrint('sese_hub GoogleMaps renderer warmup info: $e');
  }
}

/// Routes hub notification taps directly to the corresponding dashboard tab.
void _handlePushTap(Map<String, String> data) {
  debugPrint('sese_hub push tap: $data');
  HubPushRouter.handleTap(data);
}

class MyApp extends StatefulWidget {
  final AuthRepository? authRepository;
  final HubAccessService? accessService;
  final bool showSplash;
  final SecurityCheckResult? securityResult;

  const MyApp({
    super.key,
    this.authRepository,
    this.accessService,
    this.showSplash = false,
    this.securityResult,
  });

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  @override
  void initState() {
    super.initState();
    // Best-effort restore of the persisted appearance (defaults to
    // ThemeMode.system, which adopts the OS Dark/Light preference).
    ThemeController.instance.load();
    ViewModeController.instance.load();

    if (widget.securityResult?.hasViolation == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.securityResult != null) {
          // ignore: discarded_futures
          SecurityBootstrapService.instance.showSecurityModal(
            context,
            widget.securityResult!,
          );
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final gate = _AuthGate(
      auth: widget.authRepository,
      accessService: widget.accessService,
    );

    return ValueListenableBuilder<ThemeMode>(
      valueListenable: ThemeController.instance,
      builder: (context, themeMode, _) {
        return MaterialApp(
          title: 'sese_hub',
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: themeMode,
          builder: (context, child) => AdaptiveViewWrapper(
            child: NetworkStatusBannerWrapper(
              child: child ?? const SizedBox.shrink(),
            ),
          ),
          home: widget.showSplash
              ? SeSeSplashScreen(
                  nextScreen: gate,
                  subtitle: 'Staff Operations Hub',
                  logoVariant: SeSeLogoVariant.hub,
                )
              : gate,
        );
      },
    );
  }
}

/// Zero-trust gate for Sese Hub.
///
/// Flow:
/// - Not logged in -> [LoginPage] (shows no role hints or options).
/// - Logged in -> silent `hub_staff` qualification check:
///   qualified (doc exists OR primary owner) -> role-scoped dashboard;
///   not registered (verified by a successful registry read) -> sign out
///   once with a logged reason + generic rejection revealing nothing;
///   verification error (offline / PERMISSION_DENIED / App Check) -> the
///   session is PRESERVED and a retry screen is shown — a transient
///   failure never bounces the staffer straight back to sign-in.
class _AuthGate extends StatefulWidget {
  final AuthRepository? auth;
  final HubAccessService? accessService;

  const _AuthGate({this.auth, this.accessService});

  @override
  State<_AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<_AuthGate> {
  late final AuthRepository _authRepo;
  late final HubAccessService _access;
  final Map<String, Stream<HubAccessResult>> _accessStreams = {};
  final Set<String> _wasQualifiedFor = {};
  final Set<String> _signedOutFor = {};
  bool _revokedLockoutActive = false;
  late Stream<AppUser?> _authStream;
  StreamSubscription<ApiKeysConfig>? _apiKeysSub;
  StreamSubscription<RemoteKeysConfig>? _remoteKeysSub;
  String? _mapConfigSyncedForEmail;

  @override
  void initState() {
    super.initState();
    _authRepo = widget.auth ?? FirebaseAuthRepository(isHubApp: true);
    _access = widget.accessService ?? const HubAccessService();
    _authStream = _authRepo.authStateChanges;
  }

  @override
  void dispose() {
    _apiKeysSub?.cancel();
    _remoteKeysSub?.cancel();
    super.dispose();
  }

  void _ensureMapConfigSynced(String email) {
    final clean = email.trim().toLowerCase();
    if (clean.isEmpty || _mapConfigSyncedForEmail == clean) return;
    if (Firebase.apps.isEmpty) return;
    _mapConfigSyncedForEmail = clean;
    final ctrl = MapConfigController.instance;
    _apiKeysSub?.cancel();
    _apiKeysSub = const ApiKeysService().streamApiKeys().listen(
      (liveKeys) => ctrl.applyApiKeysConfig(liveKeys),
      onError: (Object e) {
        debugPrint('sese_hub: streamApiKeys listener warning: $e');
      },
    );
    _remoteKeysSub?.cancel();
    _remoteKeysSub = const RemoteKeysService().streamRemoteKeys().listen(
      (remoteKeys) => ctrl.applyRemoteKeysConfig(remoteKeys),
      onError: (Object e) {
        debugPrint('sese_hub: streamRemoteKeys listener warning: $e');
      },
    );
  }

  void _stopMapConfigSync() {
    _mapConfigSyncedForEmail = null;
    _apiKeysSub?.cancel();
    _apiKeysSub = null;
    _remoteKeysSub?.cancel();
    _remoteKeysSub = null;
  }

  Stream<HubAccessResult> _watch(String email) {
    final key = email.trim().toLowerCase();
    return _accessStreams.putIfAbsent(
      key,
      () => _access.watchAccess(email: email),
    );
  }

  /// Drops the cached hub_staff stream for [email] so the next build re-runs
  /// the qualification stream (used after a transient verification error).
  void _retryAccessCheck(String email) {
    setState(() => _accessStreams.remove(email.trim().toLowerCase()));
  }

  /// Re-subscribes to the auth stream so a failed profile fetch (which the
  /// repository maps to `null`) is retried without forcing the staffer
  /// back through Google sign-in.
  void _retryProfileResolution() {
    setState(() => _authStream = _authRepo.authStateChanges);
  }

  void _signOutOnce(String email, String reason, {bool revoked = false}) {
    final key = email.trim().toLowerCase();
    if (revoked) {
      _revokedLockoutActive = true;
    }
    if (_signedOutFor.add(key)) {
      debugPrint('sese_hub auth gate: signing out "$key" — $reason');
      if (key.isNotEmpty) {
        LocalCacheService.instance.remove('hub_access_$key');
      }
      // ignore: discarded_futures
      HubRoutePersistence.clearSavedNavigation();
      _authRepo.signOut();
    }
  }

  void _dismissRevokedNotice() {
    setState(() {
      _revokedLockoutActive = false;
      _accessStreams.clear();
      _wasQualifiedFor.clear();
      _signedOutFor.clear();
    });
  }

  /// True when Firebase Auth still holds a signed-in user even though the
  /// repository stream reported `null` (profile fetch failed / unresolved).
  /// Used to keep the staffer OFF the login screen until the profile check
  /// actually completes or fails conclusively.
  bool _hasRawFirebaseSession() {
    try {
      return FirebaseAuth.instance.currentUser != null;
    } catch (_) {
      // Firebase not initialized (unit tests) — no raw session to preserve.
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AppUser?>(
      stream: _authStream,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const _HubGateLoading();
        }

        if (snapshot.hasError) {
          debugPrint(
              'sese_hub auth gate: auth stream error: ${snapshot.error}');
          return _VerificationFailedNotice(
            message: 'Could not restore your session.',
            detail:
                'Your sign-in could not be verified (${snapshot.error}). '
                'Check your connection and try again.',
            onRetry: _retryProfileResolution,
          );
        }

        final user = snapshot.data;

        if (user == null) {
          if (_revokedLockoutActive) {
            return _NoRoleAssigned(
              auth: _authRepo,
              revoked: true,
              onDismissRevoked: _dismissRevokedNotice,
            );
          }
          // Race guard: the repository maps a failed profile fetch to `null`
          // even while a Firebase session is still active. Keep the staffer
          // on a retry screen instead of instantly routing back to Login.
          if (_hasRawFirebaseSession()) {
            debugPrint(
              'sese_hub auth gate: profile unresolved but a Firebase session '
              'is still active — staying on the verification screen.',
            );
            return _VerificationFailedNotice(
              message: 'Could not load your staff profile.',
              detail: 'Your account is signed in but its profile could not '
                  'be read yet. Check your connection and retry — you will '
                  'not need to sign in again.',
              onRetry: _retryProfileResolution,
              signOut: _authRepo.signOut,
            );
          }
          // Genuine sign-out: drop per-email caches so the next sign-in
          // re-runs the hub_staff check instead of replaying a stale
          // rejection (or a stale grant).
          if (_accessStreams.isNotEmpty ||
              _signedOutFor.isNotEmpty ||
              _wasQualifiedFor.isNotEmpty) {
            debugPrint(
                'sese_hub auth gate: session ended; clearing cached access streams.');
            _accessStreams.clear();
            _wasQualifiedFor.clear();
            _signedOutFor.clear();
            _stopMapConfigSync();
          }
          return LoginPage(auth: _authRepo);
        }

        final email = user.email;
        if (email.trim().isEmpty) {
          _signOutOnce(email, 'the account has no verified email address');
          return _NoRoleAssigned(auth: _authRepo);
        }

        final key = email.trim().toLowerCase();
        return StreamBuilder<HubAccessResult>(
          stream: _watch(email),
          builder: (context, accessSnap) {
            if (accessSnap.connectionState == ConnectionState.waiting &&
                !accessSnap.hasData) {
              return const _HubGateLoading(label: 'Verifying staff access…');
            }
            final result = accessSnap.data;
            if (result == null) {
              return _VerificationFailedNotice(
                message: 'Could not verify your access.',
                detail: 'The staff registry check did not complete. Check '
                    'your connection and try again.',
                onRetry: () => _retryAccessCheck(email),
              );
            }
            if (result.status == HubAccessStatus.verificationError) {
              // The hub_staff read itself failed (offline,
              // PERMISSION_DENIED, App Check…). Never revoke the session
              // for a check we could not perform.
              debugPrint(
                'sese_hub auth gate: access check FAILED (not denied) for '
                '"$email": ${result.error}',
              );
              return _VerificationFailedNotice(
                message: 'Could not verify your access.',
                detail: 'Sese Hub could not reach the staff registry. Your '
                    'session is preserved — check your connection and '
                    'retry.',
                onRetry: () => _retryAccessCheck(email),
                signOut: () => _signOutOnce(
                    email, 'manual sign out from the verification screen'),
              );
            }
            if (result.qualified) {
              // Gmail pre-provisioning guard: Super authority always passes;
              // everyone else needs at least one assigned module permission.
              final hasAccess = result.isOwner ||
                  result.role == UserRole.superRole ||
                  result.assignedPermissions.isNotEmpty;
              if (hasAccess) {
                _wasQualifiedFor.add(key);
                _ensureMapConfigSynced(email);
                return HubDashboardScreen(
                  configService: SystemConfigService(),
                  user: user,
                  staffRole: result.role,
                  isOwner: result.isOwner,
                  permissions: result.assignedPermissions,
                  countryScope: result.countryScope,
                );
              }
              final wasActiveSession = _wasQualifiedFor.contains(key);
              _signOutOnce(
                email,
                'the hub_staff record grants no module permissions',
                revoked: wasActiveSession,
              );
              return _NoRoleAssigned(
                auth: _authRepo,
                revoked: wasActiveSession,
                onDismissRevoked:
                    wasActiveSession ? _dismissRevokedNotice : null,
              );
            }
            final isRevokedTransition =
                result.revoked || _wasQualifiedFor.contains(key);
            _signOutOnce(
              email,
              isRevokedTransition
                  ? 'hub_staff access revoked or suspended'
                  : 'no active hub_staff record exists for this email',
              revoked: isRevokedTransition,
            );
            return _NoRoleAssigned(
              auth: _authRepo,
              revoked: isRevokedTransition,
              onDismissRevoked:
                  isRevokedTransition ? _dismissRevokedNotice : null,
            );
          },
        );
      },
    );
  }
}

/// Loading state shown while the auth stream or the hub_staff qualification
/// check is still in flight. The gate NEVER routes to [LoginPage] while one
/// of these is pending.
class _HubGateLoading extends StatelessWidget {
  final String label;

  const _HubGateLoading({this.label = 'Checking your session…'});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SeSeLogo(
                variant: SeSeLogoVariant.hub,
                size: 48,
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: 140,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    minHeight: 3,
                    backgroundColor: isDark
                        ? const Color(0xFF262626)
                        : const Color(0xFFE5E5E5),
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      Color(0xFFFFB800),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                label,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: isDark ? Colors.grey.shade400 : Colors.grey.shade700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Retry screen for transient verification failures (network offline,
/// PERMISSION_DENIED, profile fetch errors). The session is preserved —
/// only an explicit action signs the staffer out.
class _VerificationFailedNotice extends StatelessWidget {
  final String message;
  final String? detail;
  final VoidCallback onRetry;
  final VoidCallback? signOut;

  const _VerificationFailedNotice({
    required this.message,
    required this.onRetry,
    this.detail,
    this.signOut,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_outlined,
                  size: 64, color: Colors.orange),
              const SizedBox(height: 16),
              Text(
                message,
                style: const TextStyle(
                    fontSize: 20, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
              ),
              if (detail != null) ...[
                const SizedBox(height: 8),
                Text(
                  detail!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.grey),
                ),
              ],
              const SizedBox(height: 24),
              FilledButton.icon(
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
                onPressed: onRetry,
              ),
              if (signOut != null)
                TextButton(
                  onPressed: signOut,
                  child: const Text('Sign out instead'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// No-role / revoked block screen for emails missing from `hub_staff`,
/// holding no active permissions, or revoked/suspended mid-session.
class _NoRoleAssigned extends StatelessWidget {
  final AuthRepository auth;
  final bool revoked;
  final VoidCallback? onDismissRevoked;

  const _NoRoleAssigned({
    required this.auth,
    this.revoked = false,
    this.onDismissRevoked,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.lock_outlined, size: 64, color: Colors.red),
              const SizedBox(height: 16),
              Text(
                revoked
                    ? 'Access Revoked — Contact Super Admin'
                    : hubAccessDeniedMessage,
                style:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                icon: const Icon(Icons.logout),
                label: Text(revoked ? 'Return to Sign In' : 'Sign Out'),
                onPressed: () {
                  auth.signOut();
                  onDismissRevoked?.call();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
