import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:app_launcher/app_launcher.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:sese_core/sese_core.dart';

import 'package:google_maps_flutter_android/google_maps_flutter_android.dart'
    show GoogleMapsFlutterAndroid;
import 'package:google_maps_flutter_platform_interface/google_maps_flutter_platform_interface.dart'
    show GoogleMapsFlutterPlatform;

import 'background_handler.dart';
import 'core/screens/force_update_screen.dart';
import 'core/screens/maintenance_screen.dart';
import 'core/services/remote_config_service.dart';
import 'core/services/shorebird_update_service.dart';
import 'core/services/update_prompt_service.dart';
import 'firebase_options.dart';
import 'features/auth/login_page.dart';
import 'features/driver/presentation/driver_onboarding_screen.dart';
import 'features/driver/services/driver_wake_service.dart';
import 'features/home/customer_home_shell.dart';
import 'features/home/driver_home_shell.dart';
import 'features/permissions/permission_onboarding_gate.dart';
import 'features/trips/presentation/customer_bid_overlay.dart';
import 'features/settings/role_controller.dart';
import 'features/customer/services/location_service.dart';
import 'features/support/support_chat_screen.dart';
import 'features/trips/presentation/live_trip_screen.dart';
import 'features/trips/presentation/trip_chat_screen.dart';
import 'features/trips/services/trip_service.dart';
import 'widgets/map_provider.dart' show GmsAvailability, SeseUniversalMap;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Use AndroidViewSurface (Hybrid Composition) so native Google Maps renders
  // directly through Android's window surface composition. This completely avoids
  // OpenGL dequeueBuffer timeouts (-110) and GPU texture synchronization deadlocks
  // on Kirin/Mali devices (e.g. Huawei Mate 20 Pro), and ensures touch events register
  // immediately on cold-start without requiring a mode switch to unblock gesture dispatch.
  final GoogleMapsFlutterPlatform mapsImplementation =
      GoogleMapsFlutterPlatform.instance;
  if (mapsImplementation is GoogleMapsFlutterAndroid) {
    mapsImplementation.useAndroidViewSurface = true;
  }

  // Prime GMS availability check so map surfaces have synchronous 0ms resolution.
  // ignore: discarded_futures
  unawaited(GmsAvailability.isAvailable());

  assert(
    !kReleaseMode || SeseUniversalMap.debugTileProviderOverride == null,
    'FATAL: debugTileProviderOverride active in release build',
  );

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  // App Check attestation is ENFORCED on Firestore: MUST be activated BEFORE
  // any Firestore settings or network calls so the very first request carries attestation headers.
  await AppCheckService.initialize(appId: 'sese_ride');

  // Execute client-side zero-trust security & anti-tampering verification.
  final securityResult =
      await SecurityBootstrapService.instance.verifyAppIntegrity();

  // Enable persistent offline cache with unbounded capacity for instant zero-latency startup.
  try {
    FirebaseFirestore.instance.settings = const Settings(
      persistenceEnabled: true,
      cacheSizeBytes: Settings.CACHE_SIZE_UNLIMITED,
    );
  } catch (e) {
    debugPrint('Firestore persistence setting error: $e');
  }

  // Prime local storage cache for instant screen hydration.
  await LocalCacheService.instance.init();

  // Prime driver session cache for zero-latency cold-start hydration.
  // DriverSessionCache shares the same SharedPreferences instance and reads
  // synchronously after init(), so the first frame sees the last-known
  // online/session/trip state before any Firestore round-trip.
  await DriverSessionCache.instance.init();

  // Analytics SDK is present so Firebase AB-testing / Remote Config can
  // resolve the ABT bridge (silences the "Analytics SDK not available"
  // runtime warning). Collection is explicitly disabled until a privacy
  // decision is made and the consent flow ships; the native SDK still
  // initializes and the warning disappears.
  try {
    await FirebaseAnalytics.instance.setAnalyticsCollectionEnabled(false);
  } catch (e) {
    debugPrint('Analytics init error: $e');
  }

  // Detect user's country/dial code at startup (primary: locale, fallback: timezone, default: NG).
  // Result is cached synchronously for SesePhoneInputField's initialValue.
  await CountryDetectionService.instance.detectCountryCode();

  // Proactive fast location priming on boot (uses last known position for instant load)
  // ignore: discarded_futures
  unawaited(LocationService.primeFastLocation());

  // Restore the persisted theme (defaults to system theme) before first frame builds.
  await ThemeController.instance.load();

  // App-wide dynamic flags (maintenance mode, minimum version, driver
  // verification rules). Must run after App Check is activated so the fetch
  // is not rejected, and before runApp so the first frame is already gated.
  // Never throws: RemoteConfigService falls back to compiled defaults.
  await RemoteConfigService.init();

  // Prime custom UI icons cache (vehicles, package boxes) from local storage
  // and sync from backend Firebase Storage.
  // ignore: discarded_futures
  unawaited(IconCacheService.instance.initialize());

  // Prime dynamic awareness & info tooltips from server and local view tracking.
  // ignore: discarded_futures
  unawaited(AwarenessTooltipService.instance.initialize());

  // Non-blocking Over-The-Air (OTA) Dart patch check via Shorebird.
  // Downloads updates in background; applied on next cold app restart.
  // ignore: discarded_futures
  unawaited(ShorebirdUpdateService().checkForUpdates());

  // Resolved here, behind the splash, so _AppGuard can decide synchronously.
  // An empty string means "unknown" and is treated as supported.
  final installedVersion = await _resolveInstalledVersion();

  // Unified high-priority push (order/chat/system) with custom chime.
  // Suppress immediate notification permission prompt on cold launch:
  // All permissions are handled exclusively via the role-based Permission Dashboard.
  // ignore: discarded_futures
  PushNotificationService.init(
    onTap: _handlePushTap,
    backgroundMessageHandler: driverBackgroundHandler,
    onBackgroundNotificationResponse: driverNotificationActionBackgroundHandler,
    requestPermissionImmediately: false,
  );
  PushNotificationService.isSupportChatVisible =
      (chatId) => SupportChatScreen.isViewingChat(chatId);

  // ── Killed-state offer cold-start handoff ──────────────────────────────
  // When a driver offer FCM arrives while the app is killed, pushBackgroundHandler
  // stashes the payload in SharedPreferences. Consume it here (after the
  // notifications pipeline is live) and immediately expand the overlay order
  // card so the driver sees the interactive offer instantly on first frame.
  unawaited(_consumeKilledStateOffer());

  // Initialize enterprise silent crash logging & error recovery handlers.
  // Catches framework errors, unhandled isolate errors, and widget build failures.
  // Captures stack traces & device context in background to Firestore crash_reports
  // for The Hub developer queue, and presents a clean, reassuring UI to the user.
  CrashReporterService.initialize(
    appName: 'sese_ride',
    appVersion: installedVersion,
  );

  // Start background network reachability monitoring for instant top warning banner.
  NetworkStatusService.instance.startMonitoring();

  // Initialize optimistic cancellation queue and background retry executor
  CancellationQueueService.instance.cancellationExecutor = (req) async {
    try {
      await FirebaseFunctions.instance.httpsCallable('cancelTrip').call({
        'tripId': req.tripId,
        if (req.reason != null && req.reason!.isNotEmpty) 'reason': req.reason,
        if (req.useCashSettlement) 'useCashSettlement': true,
      });
    } catch (e) {
      debugPrint('Cancellation executor retry failed for ${req.tripId}: $e');
      rethrow;
    }
  };
  unawaited(CancellationQueueService.instance.init());
  unawaited(_initDynamicMapCredentials());

  // ── Splash bypass for incoming-order wake ──────────────────────────────
  // When the app is killed and an incoming order wakes it via FCM or native
  // FullScreenIntent, the driver must see the Accept/Reject screen in the
  // minimum possible frames. Skip the 2-second branded splash when:
  //   1. A pending offer payload was stashed by driverBackgroundHandler, OR
  //   2. DriverSessionCache confirms the driver was online and there is a
  //      pending wake order ID from the native MainActivity intent.
  // The splash is still shown for normal cold-starts (no pending offer).
  final hasPendingOffer = PushNotificationService.incomingOfferNotifier.value != null;
  final hasCachedOnlineSession = DriverSessionCache.instance.isOnline &&
      DriverSessionCache.instance.driverUid.isNotEmpty;

  // showSplash: suppress for order-wake cold starts so the driver reaches
  // the incoming-offer screen in the fewest frames possible.
  // The native Android window is a plain solid-colour fill matching the system
  // theme, so there is no flash on wake; the Flutter engine renders directly
  // into the auth gate → driver shell → incoming offer.
  final showSplash = !hasPendingOffer && !hasCachedOnlineSession;
  debugPrint(
    'sese_ride: showSplash=$showSplash '
    '(hasPendingOffer=$hasPendingOffer, '
    'hasCachedOnlineSession=$hasCachedOnlineSession)',
  );

  runApp(MyApp(
    showSplash: showSplash,
    installedVersion: installedVersion,
    securityResult: securityResult,
  ));
}

/// Reads the running build's version, or `''` when the platform channel is
/// unavailable (unit tests, unsupported platforms).
Future<String> _resolveInstalledVersion() async {
  try {
    return (await PackageInfo.fromPlatform()).version;
  } catch (e) {
    debugPrint('sese_ride: could not resolve package version ($e)');
    return '';
  }
}

/// Routes notification taps to in-app destinations.
Future<void> _handlePushTap(Map<String, String> data) async {
  debugPrint('sese_ride push tap: $data');
  final type = (data['type'] ?? '').toString();
  final actionId = (data['actionId'] ?? '').toString();

  // Handle explicit notification action button clicks
  if (actionId == 'accept_offer' ||
      actionId == 'accept_order' ||
      actionId == 'accept') {
    debugPrint('sese_ride: driver accepted order directly from notification banner.');
    final tripId = (data['tripId'] ?? '').trim();
    if (tripId.isNotEmpty) {
      unawaited(
        FirebaseFunctions.instance
            .httpsCallable('acceptTrip')
            .call(<String, dynamic>{'tripId': tripId}).then<void>((_) {},
                onError: (Object e) {
          debugPrint('sese_ride: acceptTrip from banner failed: $e');
        }),
      );
      final navState = IncomingCallOverlay.navigatorKey.currentState;
      if (navState != null) {
        navState.push(
          MaterialPageRoute(
            builder: (_) => LiveTripScreen(
              tripId: tripId,
              repository: FirestoreTripRepository(),
            ),
          ),
        );
      }
    }
    return;
  }

  if (actionId == 'decline_offer' ||
      actionId == 'decline_order' ||
      actionId == 'decline') {
    debugPrint('sese_ride: driver declined order from notification banner.');
    final tripId = (data['tripId'] ?? '').trim();
    if (tripId.isNotEmpty) {
      unawaited(
        FirebaseFunctions.instance
            .httpsCallable('declineTrip')
            .call(<String, dynamic>{
          'tripId': tripId,
          'action': 'rejected',
        }).then<void>((_) {}, onError: (Object e) {
          debugPrint('sese_ride: declineTrip failed: $e');
        }),
      );
    }
    return;
  }

  if (actionId == 'decline_call') {
    debugPrint('sese_ride: user declined call from notification banner.');
    final callId = data['callId'] ?? '';
    unawaited(PushNotificationService.cancelIncomingCallNotification(
      callId: callId.isEmpty ? null : callId,
    ));
    if (callId.isNotEmpty) {
      unawaited(CallServiceManager.instance.rejectCall(callId, reason: 'declined_from_notification'));
    }
    return;
  }

  if (type == 'foreground_request') {
    debugPrint('sese_ride: online-alert tap — app restored to foreground.');
    unawaited(AppLauncher().bringToForeground());
    return;
  }

  if (type == 'support_reply' ||
      type == 'support_chat' ||
      type == 'support_escalated' ||
      type.startsWith('support_')) {
    debugPrint('sese_ride: support chat notification tap ($type) — opening SupportChatScreen.');
    if (SupportChatScreen.isChatOpen) {
      debugPrint('sese_ride: SupportChatScreen already open — ignoring redundant push tap.');
      return;
    }
    final navState = IncomingCallOverlay.navigatorKey.currentState;
    if (navState != null) {
      final currentUid = FirebaseAuth.instance.currentUser?.uid;
      if (currentUid != null && currentUid.isNotEmpty) {
        try {
          final userDoc = await FirebaseFirestore.instance
              .collection('users')
              .doc(currentUid)
              .get();
          final userData = userDoc.data();
          if (userData != null) {
            final appUser =
                AppUser.fromMap({...userData, 'uid': currentUid});
            final role =
                (userData['userRole'] ?? userData['role'] ?? 'customer')
                    .toString();
            navState.push(
              MaterialPageRoute(
                builder: (_) => SupportChatScreen(
                  user: appUser,
                  userRole: role,
                ),
              ),
            );
            return;
          }
        } catch (e) {
          debugPrint('sese_ride: error opening support chat from push tap: $e');
        }
      }
    }
    return;
  }

  if (type == 'incoming_call' || type == 'call' || type == 'voip_call') {
    debugPrint('sese_ride: incoming call tap ($type, action=$actionId) — handling call action.');
    final callId = (data['callId'] ?? '').trim();
    final callerId = (data['callerId'] ?? '').trim();
    final rawCallerName = (data['callerName'] ?? '').trim();
    final callerName = rawCallerName.isEmpty ? 'Caller' : rawCallerName;
    final callerAvatar = data['callerAvatar'];

    if (callId.isNotEmpty) {
      unawaited(PushNotificationService.cancelIncomingCallNotification(callId: callId));
      await _ensureCallManagerInitializedForCurrentUser();
      if (actionId == 'accept_call') {
        _pushIncomingCallScreenIfNeeded(
          callId: callId,
          callerId: callerId,
          callerName: callerName,
          callerAvatar: callerAvatar,
        );
      }
    }
    return;
  }

  if (type == 'trip_chat_message' ||
      type == 'chat_message' ||
      type == 'chat') {
    debugPrint('sese_ride: trip chat message tap ($type) — opening chat screen.');
    final tripId = (data['tripId'] ?? '').trim();
    if (tripId.isNotEmpty) {
      final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
      final senderRole = (data['senderRole'] ?? data['role'] ?? '').trim();
      final peerName =
          (data['peerName'] ?? data['senderName'] ?? data['name'] ?? 'Chat')
              .trim();
      final peerPhone = (data['peerPhone'] ?? data['phone'] ?? '').trim();
      final navState = IncomingCallOverlay.navigatorKey.currentState;
      if (navState != null) {
        navState.push(
          MaterialPageRoute(
            builder: (_) => TripChatScreen(
              tripId: tripId,
              currentUid: currentUid,
              senderRole: senderRole == 'customer' ? 'driver' : 'customer',
              peerName: peerName.isNotEmpty ? peerName : 'Chat',
              peerPhone: peerPhone,
            ),
          ),
        );
      }
    }
    return;
  }

  if (type == 'driver_counter_bid' ||
      type == 'new_trip_offer' ||
      type == 'trip_offer' ||
      type == 'direct_ping' ||
      type == 'tier_ping' ||
      type == 'marketplace_broadcast' ||
      type == 'incoming_order') {
    debugPrint('sese_ride: driver trip offer / counter-bid tap ($type) — main dispatch UI hydrates from Firestore.');
    PushNotificationService.incomingOfferNotifier.value = data;
    try {
      PushNotificationService.onMessageDataStream.add(data);
    } catch (_) {}
    unawaited(AppLauncher().bringToForeground());
    return;
  }

  final tripId = data['tripId'];
  if (tripId != null && tripId.isNotEmpty) {
    final navState = IncomingCallOverlay.navigatorKey.currentState;
    if (navState != null) {
      navState.push(
        MaterialPageRoute(
          builder: (_) => LiveTripScreen(
            tripId: tripId,
            repository: FirestoreTripRepository(),
          ),
        ),
      );
    }
  }
}

/// Dynamically fetches and applies platform-specific map credentials from Firestore (`system_config/api_keys`).
///
/// 1. Startup Fetcher:
///    Queries `system_config/api_keys` to read `active_map_provider` and the corresponding provider credentials block.
/// 2. Platform-Specific Injection:
///    - If `active_map_provider == "google"`:
///      - On Android, injects `google_maps.android_key`.
///      - On iOS, passes `google_maps.ios_key` to `GMSServices.provideAPIKey()`.
///    - If `active_map_provider == "mapbox"`:
///      - On Android/iOS, initializes Mapbox options using `mapbox.android_token` or `mapbox.ios_token`.
/// 3. Fallback / Safety:
///    - If Firestore fetch fails or times out, falls back gracefully to the build-time injected environment variables
///      (`GOOGLE_MAPS_API_KEY`) to prevent app crashes or blank maps.
Future<void> _injectNativeMapCredentials(GlobalMapConfig cfg) async {
  if (kIsWeb) return;
  const channel = MethodChannel('com.sesetech.sese_ride/map_credentials');
  try {
    if (cfg.isGoogle) {
      final key = cfg.apiKey?.trim() ?? '';
      if (key.isNotEmpty) {
        if (defaultTargetPlatform == TargetPlatform.android) {
          await channel.invokeMethod('injectGoogleMapsApiKey', {'apiKey': key});
        } else if (defaultTargetPlatform == TargetPlatform.iOS) {
          await channel.invokeMethod('provideGMSServicesApiKey', {'apiKey': key});
        }
      }
    } else if (cfg.isMapbox) {
      final token = cfg.mapboxToken?.trim() ?? '';
      if (token.isNotEmpty) {
        await channel.invokeMethod('initializeMapbox', {'token': token});
      }
    }
  } catch (e) {
    debugPrint('sese_ride: platform map credentials injection non-fatal warning: $e');
  }
}

StreamSubscription<Map<String, String>>? _nativeCallActionSub;

void _ensureNativeCallActionListener() {
  DriverWakeService.instance.initialize();
  PushNotificationService.onCancelNativeCallNotification =
      DriverWakeService.instance.cancelCallNotification;
  _nativeCallActionSub ??= DriverWakeService.instance.incomingCallActionStream
      .listen(_handleNativeCallAction);
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    final initial = await DriverWakeService.instance.consumeInitialCallAction();
    if (initial != null) {
      await _handleNativeCallAction(initial);
    }
  });
}

Future<void> _ensureCallManagerInitializedForCurrentUser() async {
  if (CallServiceManager.instance.isInitialized) return;
  try {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    await CallServiceManager.instance.initialize(
      currentUserId: user.uid,
      displayName: user.displayName,
      avatarUrl: user.photoURL,
    );
  } catch (e) {
    debugPrint('sese_ride: _ensureCallManagerInitializedForCurrentUser warning: $e');
  }
}

void _pushIncomingCallScreenIfNeeded({
  required String callId,
  required String callerId,
  required String callerName,
  String? callerAvatar,
}) {
  if (CallServiceManager.instance.isCallUiExpanded.value &&
      CallServiceManager.instance.currentSession?.callId == callId) {
    return;
  }
  final navState = IncomingCallOverlay.navigatorKey.currentState;
  if (navState == null) return;
  navState.push(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => InAppCallScreen(
        callId: callId,
        targetUserId: callerId,
        targetUserName: callerName,
        targetUserAvatar:
            (callerAvatar != null && callerAvatar.isNotEmpty) ? callerAvatar : null,
        isIncoming: true,
      ),
    ),
  );
}

Future<void> _handleNativeCallAction(Map<String, String> payload) async {
  final callId = (payload['callId'] ?? '').trim();
  if (callId.isEmpty) return;
  final action = (payload['action'] ?? 'open').trim();
  final callerId = (payload['callerId'] ?? '').trim();
  final rawCallerName = (payload['callerName'] ?? '').trim();
  final callerName = rawCallerName.isEmpty ? 'Caller' : rawCallerName;
  final callerAvatar = (payload['callerAvatar'] ?? '').trim();

  unawaited(PushNotificationService.cancelIncomingCallNotification(callId: callId));

  if (action == 'reject' || action == 'decline') {
    await CallServiceManager.instance.rejectCall(
      callId,
      reason: 'declined_from_notification',
    );
    return;
  }

  await _ensureCallManagerInitializedForCurrentUser();

  if (action == 'accept') {
    // InAppCallScreen(isIncoming: true) calls answerCall(callId) in initState;
    // do not invoke answerCall a second time here to avoid duplicate peer
    // connections or racing ICE/signaling listeners.
    _pushIncomingCallScreenIfNeeded(
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      callerAvatar: callerAvatar,
    );
  }
}

StreamSubscription<ApiKeysConfig>? _apiKeysSub;
StreamSubscription<RemoteKeysConfig>? _remoteKeysSub;

Future<void> _initDynamicMapCredentials() async {
  // Keep native credentials in sync with real-time system_config/api_keys updates.
  MapConfigController.instance.configNotifier.addListener(() {
    // ignore: discarded_futures
    _injectNativeMapCredentials(MapConfigController.instance.currentConfig);
  });

  // Subscribe to live Firestore snapshots so even if cold-start fetch times out,
  // credentials, caps, and usage counters apply as soon as Firestore connects.
  await _apiKeysSub?.cancel();
  _apiKeysSub = const ApiKeysService().streamApiKeys().listen(
    (liveKeys) {
      MapConfigController.instance.applyApiKeysConfig(liveKeys);
    },
    onError: (Object e) {
      debugPrint('sese_ride: streamApiKeys listener warning: $e');
    },
  );

  await _remoteKeysSub?.cancel();
  _remoteKeysSub = const RemoteKeysService().streamRemoteKeys().listen(
    (remoteKeys) {
      MapConfigController.instance.applyRemoteKeysConfig(remoteKeys);
    },
    onError: (Object e) {
      debugPrint('sese_ride: streamRemoteKeys listener warning: $e');
    },
  );

  try {
    final apiKeys = await const ApiKeysService()
        .fetchApiKeys()
        .timeout(const Duration(seconds: 4));

    MapConfigController.instance.applyApiKeysConfig(apiKeys);
    await _injectNativeMapCredentials(MapConfigController.instance.currentConfig);
    // Cache the resolved provider so cold-starts can skip a re-init delay.
    DriverSessionCache.instance
        .saveMapProvider(apiKeys.effectiveProvider);

    debugPrint(
        'sese_ride: Dynamic map credentials initialized (provider: ${apiKeys.effectiveProvider})');
  } catch (e) {
    debugPrint('sese_ride: _initDynamicMapCredentials fallback warning: $e');
    try {
      final remoteKeys = await const RemoteKeysService()
          .fetchRemoteKeys()
          .timeout(const Duration(seconds: 3));
      MapConfigController.instance.applyRemoteKeysConfig(remoteKeys);
      await _injectNativeMapCredentials(MapConfigController.instance.currentConfig);
    } catch (_) {
      // Retain pre-existing cached config without resetting to empty.
    }
  }
}

/// Consumes any driver offer payload that [driverBackgroundHandler] stashed in
/// SharedPreferences while the app was killed.
Future<void> _consumeKilledStateOffer() async {
  try {
    final payload = await PushNotificationService.consumePendingOfferPayload();
    if (payload == null || payload.isEmpty) return;
    final tripId = payload['tripId'] ?? '';
    debugPrint('sese_ride: cold-start offer payload consumed for trip $tripId');
    PushNotificationService.incomingOfferNotifier.value = payload;
    try {
      PushNotificationService.onMessageDataStream.add(payload);
    } catch (_) {}
  } catch (e) {
    debugPrint('_consumeKilledStateOffer failed (non-fatal): $e');
  }
}

class MyApp extends StatefulWidget {
  final AuthRepository? authRepository;
  final bool showSplash;

  /// Running build version, resolved in `main()`. Empty or null means unknown,
  /// which `_AppGuard` treats as "supported" so a platform-channel failure can
  /// never lock users out of the app.
  final String? installedVersion;
  final SecurityCheckResult? securityResult;

  const MyApp({
    super.key,
    this.authRepository,
    this.showSplash = false,
    this.installedVersion,
    this.securityResult,
  });

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    PushNotificationService.isAppInForeground = true;
    WidgetsBinding.instance.addObserver(this);
    // Best-effort restore of the persisted theme (defaults to system).
    ThemeController.instance.load();

    if (widget.securityResult?.hasViolation == true) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final ctx = IncomingCallOverlay.navigatorKey.currentContext;
        if (ctx != null && widget.securityResult != null) {
          // ignore: discarded_futures
          SecurityBootstrapService.instance.showSecurityModal(
            ctx,
            widget.securityResult!,
          );
        }
      });
    }
  }

  @override
  void dispose() {
    PushNotificationService.isAppInForeground = false;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    PushNotificationService.isAppInForeground =
        state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      unawaited(_consumeKilledStateOffer());
    }
  }

  @override
  Widget build(BuildContext context) {
    // Rebuilds the gate when a live Remote Config push changes a gated flag.
    final gate = ValueListenableBuilder<int>(
      valueListenable: RemoteConfigService.revision,
      builder: (context, _, _) => _AppGuard(
        installedVersion: widget.installedVersion ?? '',
        child: _AuthGate(authRepository: widget.authRepository),
      ),
    );

    return ValueListenableBuilder<ThemeMode>(
      valueListenable: ThemeController.instance,
      builder: (context, themeMode, _) {
        return MaterialApp(
          navigatorKey: IncomingCallOverlay.navigatorKey,
          title: 'sese_ride',
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: themeMode,
          builder: (context, child) => IncomingCallOverlay(
            child: NetworkStatusBannerWrapper(
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  CustomerBidOverlay.activeCustomerUidNotifier,
                  RoleController.instance,
                ]),
                builder: (context, _) {
                  final uid =
                      CustomerBidOverlay.activeCustomerUidNotifier.value ?? '';
                  final isDriverMode =
                      RoleController.instance.currentRole == UserRole.driver;
                  return CustomerBidOverlay(
                    userId: isDriverMode ? '' : uid,
                    child: child ?? const SizedBox.shrink(),
                  );
                },
              ),
            ),
          ),
          home: widget.showSplash
              ? SeSeSplashScreen(
                  nextScreen: gate,
                  subtitle: 'Ride & Delivery in Motion',
                )
              : gate,
        );
      },
    );
  }
}

/// Enforces the app-health Remote Config flags before any feature UI renders.
///
/// Precedence: maintenance mode wins over the version check, because a locked
/// app cannot offer an update path either. Both gates are re-evaluated on every
/// Remote Config live update because the parent rebuilds from
/// [RemoteConfigService.revision].
///
/// Deliberately synchronous: [installedVersion] is resolved in `main()` while
/// the splash screen is up, so no spinner (and no perpetually-scheduled frame)
/// is introduced on the way to the first feature paint.
class _AppGuard extends StatelessWidget {
  final Widget child;
  final String installedVersion;

  const _AppGuard({required this.child, required this.installedVersion});

  @override
  Widget build(BuildContext context) {
    if (RemoteConfigService.inMaintenanceMode) {
      return MaintenanceScreen(
          message: RemoteConfigService.maintenanceMessage);
    }

    if (!RemoteConfigService.isAppVersionSupported(installedVersion)) {
      return ForceUpdateScreen(
        updateUrl: ForceUpdateScreen.defaultUpdateUrl,
        requiredVersion: RemoteConfigService.minSupportedAppVersion,
      );
    }

    return child;
  }
}

/// Role-based routing gate. Listens to the Firebase auth state stream and
/// renders the correct shell based on the authenticated user's role.
///
/// **Must be a [StatefulWidget].** The [AuthRepository] instance (and
/// therefore its [authStateChanges] async-mapped stream) must survive
/// rebuilds. If it were created inside [build], every parent rebuild would
/// produce a fresh [asyncMap] that re-delivers the still-cached Firebase
/// user before the null event, re-routing a signing-out user back to the
/// dashboard — the "sign-out loop" bug.
class _AuthGate extends StatefulWidget {
  final AuthRepository? authRepository;

  const _AuthGate({this.authRepository});

  @override
  State<_AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<_AuthGate> {
  /// Created once in [initState] and held for the widget's lifetime.
  /// Using [widget.authRepository] when injected (tests), or a fresh
  /// [FirebaseAuthRepository] otherwise — both are created exactly once.
  late final AuthRepository _auth;
  String? _modeRestoreUid;
  Future<UserRole>? _modeRestoreFuture;

  @override
  void initState() {
    super.initState();
    _auth = widget.authRepository ?? FirebaseAuthRepository();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(UpdatePromptService.checkUsingRemoteConfig(context: context));
    });
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AppUser?>(
      stream: _auth.authStateChanges,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          // Transparent scaffold — blends into the SeSeSplashScreen that
          // is still fading in above us. The spinner is intentionally absent
          // here; any loading cue will appear after the splash finishes.
          return const Scaffold(body: SizedBox.shrink());
        }

        final user = snapshot.data;
        final nextUid = user?.uid;
        if (CustomerBidOverlay.activeCustomerUidNotifier.value != nextUid) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (CustomerBidOverlay.activeCustomerUidNotifier.value != nextUid) {
              CustomerBidOverlay.activeCustomerUidNotifier.value = nextUid;
            }
          });
        }

        if (user == null) {
          _modeRestoreUid = null;
          _modeRestoreFuture = null;
          // Clear active background call service session and awareness streams when signed out
          // ignore: discarded_futures
          CallServiceManager.instance.clearUserSession();
          // Clear fast-hydration driver session cache so a fresh login does not
          // inherit a stale online/cached-trip state from the previous session.
          // ignore: discarded_futures
          unawaited(DriverSessionCache.instance.clear());
          AwarenessTooltipService.instance.resetSession();
          return LoginPage(auth: _auth);
        }

        // Initialize in-app VoIP calling subsystem with the authenticated user credentials
        // ignore: discarded_futures
        CallServiceManager.instance.initialize(
          currentUserId: user.uid,
          displayName: user.fullName,
          avatarUrl: user.photoUrl,
        );
        _ensureNativeCallActionListener();

        // Driver onboarding gate:
        // - `pending_onboarding` (fresh Create Account, Step 2 not yet
        //   submitted) -> Step 2 Personal Information Form.
        // - Any other driver state (pending hub review, approved) lands on
        //   Driver Home: a persistent banner covers the pending state and
        //   Fleet & Vehicles stays reachable while verification is pending.
        if (user.role == UserRole.driver && user.isPendingOnboarding) {
          return DriverOnboardingScreen(user: user, auth: _auth);
        }

        if (user.role == UserRole.customer || user.role == UserRole.driver) {
          if (_modeRestoreUid != user.uid || _modeRestoreFuture == null) {
            _modeRestoreUid = user.uid;
            _modeRestoreFuture = RoleController.instance.restoreSession(
              userId: user.uid,
              fallbackRole: user.role,
              onProtectionExpired: () {
                final navigator = IncomingCallOverlay.navigatorKey.currentState;
                if (navigator == null) return;
                navigator.pushAndRemoveUntil(
                  MaterialPageRoute(
                    builder: (_) => PermissionOnboardingGate.wrap(
                      user: user,
                      role: UserRole.driver,
                      auth: _auth,
                      child: DriverHomeShell(user: user, auth: _auth),
                    ),
                  ),
                  (route) => false,
                );
              },
            );
          }
          final cachedMode = RoleController.instance
              .getCachedRoleSync(user.uid, user.role);
          return FutureBuilder<UserRole>(
            future: _modeRestoreFuture,
            initialData: cachedMode,
            builder: (context, modeSnapshot) {
              if (modeSnapshot.connectionState != ConnectionState.done &&
                  !modeSnapshot.hasData) {
                return const Scaffold(body: SizedBox.shrink());
              }
              return ListenableBuilder(
                listenable: RoleController.instance,
                builder: (context, _) {
                  final activeRole = RoleController.instance.currentRole;
                  switch (activeRole) {
                    case UserRole.customer:
                      return PermissionOnboardingGate.wrap(
                        user: user,
                        role: UserRole.customer,
                        auth: _auth,
                        child: CustomerHomeShell(user: user, auth: _auth),
                      );
                    case UserRole.driver:
                      return PermissionOnboardingGate.wrap(
                        user: user,
                        role: UserRole.driver,
                        auth: _auth,
                        child: DriverHomeShell(user: user, auth: _auth),
                      );
                    case UserRole.admin:
                    case UserRole.superRole:
                    case UserRole.agent:
                      return PermissionOnboardingGate.wrap(
                        user: user,
                        role: UserRole.customer,
                        auth: _auth,
                        child: CustomerHomeShell(user: user, auth: _auth),
                      );
                  }
                },
              );
            },
          );
        }

        switch (user.role) {
          case UserRole.customer:
            return PermissionOnboardingGate.wrap(
              user: user,
              role: UserRole.customer,
              auth: _auth,
              child: CustomerHomeShell(user: user, auth: _auth),
            );
          case UserRole.driver:
            return PermissionOnboardingGate.wrap(
              user: user,
              role: UserRole.driver,
              auth: _auth,
              child: DriverHomeShell(user: user, auth: _auth),
            );
          case UserRole.admin:
          case UserRole.superRole:
          case UserRole.agent:
            // Admin/super/agent accounts are permitted to use customer
            // features in sese_ride (unified wallet & account access).
            // Route to CustomerHomeShell so the owner can book rides and
            // monitor the platform while staying logged in.
            return PermissionOnboardingGate.wrap(
              user: user,
              role: UserRole.customer,
              auth: _auth,
              child: CustomerHomeShell(user: user, auth: _auth),
            );
        }
      },
    );
  }
}
