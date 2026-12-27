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
import 'package:latlong2/latlong.dart';

import 'background_handler.dart';
import 'core/screens/force_update_screen.dart';
import 'core/screens/maintenance_screen.dart';
import 'core/services/remote_config_service.dart';
import 'core/services/shorebird_update_service.dart';
import 'core/services/update_prompt_service.dart';
import 'core/services/user_session_state_service.dart';
import 'firebase_options.dart';
import 'features/address_request/incoming_pin_request_overlay.dart';
import 'features/address_request/pin_request_service.dart';
import 'features/auth/login_page.dart';
import 'features/driver/presentation/driver_onboarding_screen.dart';
import 'features/driver/services/driver_wake_service.dart';
import 'features/family/family_profile_screen.dart';
import 'features/home/customer_home_shell.dart';
import 'features/home/driver_home_shell.dart';
import 'features/permissions/permission_onboarding_gate.dart';
import 'features/sos/emergency_safety_contacts_screen.dart';
import 'features/sos/sos_shield_button.dart';
import 'features/trips/presentation/customer_bid_overlay.dart';
import 'features/settings/role_controller.dart';
import 'features/customer/services/location_service.dart';
import 'features/support/support_chat_screen.dart';
import 'features/trips/presentation/live_trip_screen.dart';
import 'features/trips/presentation/trip_chat_screen.dart';
import 'features/trips/services/trip_service.dart';
import 'widgets/map_provider.dart'
    show GmsAvailability, GoogleMapsRendererWarmup, SeseUniversalMap;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Use AndroidViewSurface (Hybrid Composition) so native Google Maps renders
  // directly through Android's window surface composition without frame-1 stalls.
  final GoogleMapsFlutterPlatform mapsImplementation =
      GoogleMapsFlutterPlatform.instance;
  if (mapsImplementation is GoogleMapsFlutterAndroid) {
    mapsImplementation.useAndroidViewSurface = true;
  }

  // Prime GMS availability, native Android Maps renderer, and borderless country/currency detection.
  // ignore: discarded_futures
  unawaited(GmsAvailability.isAvailable());
  // ignore: discarded_futures
  unawaited(GoogleMapsRendererWarmup.ensureInitialized());
  // ignore: discarded_futures
  unawaited(CountryCurrencyService.instance.initializeOnBoot());

  assert(
    !kReleaseMode || SeseUniversalMap.debugTileProviderOverride == null,
    'FATAL: debugTileProviderOverride active in release build',
  );

  // Run ONLY fast local SharedPreferences hydration before runApp() (< 30 ms) so
  // the branded first Flutter frame appears immediately on tap without blocking on
  // network, App Check, or Remote Config initialization.
  await Future.wait([
    LocalCacheService.instance
        .init()
        .then((_) => DriverSessionCache.instance.init()),
    ThemeController.instance.load(),
    MapConfigController.instance.hydrateFromCache(),
  ]);

  final bootstrapState = ValueNotifier<({String version, SecurityCheckResult? security})>(
    (version: '', security: null),
  );
  final bootstrapFuture = _bootstrapAppServices(bootstrapState);

  // Check urgent killed-state order wake before deciding splash bypass.
  final stashedOffer = await PushNotificationService.consumePendingOfferPayload();
  if (stashedOffer != null && stashedOffer.isNotEmpty) {
    PushNotificationService.incomingOfferNotifier.value = stashedOffer;
  }
  final nativeWakeState =
      await DriverWakeService.instance.getNativeDriverWakeState();
  final nativePendingOrderId =
      (nativeWakeState?['pendingOrderId'] ?? '').toString().trim();
  final nativePendingOrderType =
      (nativeWakeState?['pendingOrderType'] ?? 'incoming_order').toString().trim();
  if (nativePendingOrderId.isNotEmpty &&
      PushNotificationService.incomingOfferNotifier.value == null) {
    PushNotificationService.incomingOfferNotifier.value = <String, String>{
      'tripId': nativePendingOrderId,
      'type': nativePendingOrderType.isEmpty ? 'incoming_order' : nativePendingOrderType,
    };
  }
  final hasNativeOnlineSession = nativeWakeState?['isOnline'] == true ||
      nativeWakeState?['hasActiveTrip'] == true;
  final hasPendingOffer = PushNotificationService.incomingOfferNotifier.value != null;
  final hasCachedOnlineSession = (DriverSessionCache.instance.isOnline &&
          DriverSessionCache.instance.driverUid.isNotEmpty) ||
      hasNativeOnlineSession;

  // Skip animated splash hold ONLY when an urgent incoming order woke the app.
  final showSplash = !hasPendingOffer && !hasCachedOnlineSession;

  runApp(MyApp(
    showSplash: showSplash,
    bootstrapFuture: bootstrapFuture,
    bootstrapState: bootstrapState,
  ));
}

Future<void> _bootstrapAppServices(
  ValueNotifier<({String version, SecurityCheckResult? security})> stateNotifier,
) async {
  try {
    await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform)
        .timeout(const Duration(seconds: 4));

    // App Check attestation MUST activate before Firestore network reads.
    await AppCheckService.initialize(appId: 'sese_ride').timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        debugPrint(
          'sese_ride: AppCheckService.initialize timed out; continuing launch.',
        );
      },
    );

    // Start icon manifest sync and disk caching immediately on cold launch
    // (pre-login) in parallel with bootstrap checks.
    unawaited(IconCacheService.instance.initialize());

    // Note: Offline persistence is already enabled by default on Android/iOS
    // Firestore SDKs. Avoid mutating `FirebaseFirestore.instance.settings`
    // asynchronously after `runApp()` or across warm/service restarts, which
    // triggers native Android `IllegalStateException: FirebaseFirestore has
    // already been started and its settings can no longer be changed`.

    SecurityCheckResult? securityResult;
    var installedVersion = '';

    await Future.wait([
      SecurityBootstrapService.instance
          .verifyAppIntegrity()
          .timeout(const Duration(seconds: 3))
          .then<void>((r) => securityResult = r)
          .catchError((_) {}),
      CountryDetectionService.instance
          .detectCountryCode()
          .timeout(const Duration(seconds: 3))
          .then<void>((_) {})
          .catchError((_) {}),
      RemoteConfigService.init()
          .timeout(const Duration(seconds: 3))
          .catchError((_) {}),
      _resolveInstalledVersion()
          .timeout(const Duration(seconds: 2), onTimeout: () => '')
          .then((v) => installedVersion = v),
      FirebaseAnalytics.instance
          .setAnalyticsCollectionEnabled(false)
          .timeout(const Duration(seconds: 2))
          .catchError((Object e) {
        debugPrint('Analytics init error: $e');
      }),
    ]).timeout(
      const Duration(seconds: 4),
      onTimeout: () {
        debugPrint(
          'sese_ride: startup bootstrap checks timed out; proceeding to app.',
        );
        return const <void>[];
      },
    );

    stateNotifier.value = (
      version: installedVersion,
      security: securityResult,
    );

    if (FirebaseAuth.instance.currentUser != null) {
      unawaited(_initDynamicMapCredentials());
    }
    unawaited(LocationService.primeFastLocation(reverseGeocodeInitial: true));
    // Re-trigger any missing icons if connectivity settled during bootstrap.
    IconCacheService.instance.retryMissing();
    // ignore: discarded_futures
    unawaited(AwarenessTooltipService.instance.initialize());
    // ignore: discarded_futures
    unawaited(ShorebirdUpdateService().checkForUpdates());

    // ignore: discarded_futures
    PushNotificationService.init(
      onTap: _handlePushTap,
      backgroundMessageHandler: driverBackgroundHandler,
      onBackgroundNotificationResponse: driverNotificationActionBackgroundHandler,
      requestPermissionImmediately: false,
    );
    PushNotificationService.isSupportChatVisible =
        (chatId) => SupportChatScreen.isViewingChat(chatId);

    unawaited(_consumeKilledStateOffer());

    CrashReporterService.initialize(
      appName: 'sese_ride',
      appVersion: installedVersion,
    );

    NetworkStatusService.instance.startMonitoring();

    CancellationQueueService.instance.cancellationExecutor = (req) async {
      try {
        await FirebaseFunctions.instance.httpsCallable('cancelTrip', options: HttpsCallableOptions(timeout: const Duration(seconds: 15))).call({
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
  } catch (e) {
    debugPrint('sese_ride: _bootstrapAppServices non-fatal error: $e');
  }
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
            .httpsCallable('acceptTrip', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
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
            .httpsCallable('declineTrip', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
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
            final rawRole =
                (userData['userRole'] ?? userData['role'] ?? 'customer')
                    .toString()
                    .trim()
                    .toLowerCase();
            final role = rawRole == 'driver' ? 'driver' : 'customer';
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
      } else {
        // Notification body tapped: immediately surface the in-app incoming call
        // overlay so the user can accept/decline even if the Firestore listener lags.
        CallServiceManager.instance.presentIncomingCallHint(
          callId: callId,
          callerId: callerId,
          callerName: callerName,
          callerAvatar: callerAvatar,
        );
      }
    }
    return;
  }

  if (type == 'incoming_pin_request') {
    final requestId = (data['requestId'] ?? '').trim();
    final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    if (requestId.isNotEmpty && currentUid.isNotEmpty) {
      try {
        final snap = await FirebaseFirestore.instance
            .collection('pending_pin_requests')
            .doc(requestId)
            .get();
        final reqData = snap.data();
        if (reqData != null) {
          final req = PendingPinRequest.fromMap(snap.id, reqData);
          if (req.isAwaitingPin) {
            final ctx = IncomingCallOverlay.navigatorKey.currentContext;
            if (ctx != null && ctx.mounted) {
              final initPos = LocationService.lastKnownPosition ??
                  const LatLng(6.5244, 3.3792);
              await showModalBottomSheet<String>(
                context: ctx,
                isScrollControlled: true,
                isDismissible: false,
                enableDrag: false,
                backgroundColor: Colors.transparent,
                builder: (_) => IncomingPinRequestSheet(
                  request: req,
                  recipientUserId: currentUid,
                  initialPosition: initPos,
                ),
              );
            }
          }
        }
      } catch (e) {
        debugPrint('sese_ride: incoming_pin_request push tap failed: $e');
      }
    }
    return;
  }

  if (type == 'emergency_contact_request') {
    final requestId = (data['requestId'] ?? '').trim();
    final navCtx = IncomingCallOverlay.navigatorKey.currentContext;
    if (requestId.isNotEmpty && navCtx != null && navCtx.mounted) {
      unawaited(
        showEmergencyContactRequestModal(
          navCtx,
          requestId: requestId,
          fallbackRequesterFirstName: data['requesterFirstName'],
          fallbackRelationship: data['relationship'],
        ),
      );
    }
    return;
  }

  if (type == 'emergency_contact_response' || type == 'family_link') {
    final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final navState = IncomingCallOverlay.navigatorKey.currentState;
    if (currentUid.isNotEmpty && navState != null) {
      try {
        final snap = await FirebaseFirestore.instance
            .collection('users')
            .doc(currentUid)
            .get();
        final d = snap.data();
        if (d != null && navState.mounted) {
          final user = AppUser.fromMap(<String, dynamic>{
            ...d,
            'uid': currentUid,
          });
          navState.push(
            MaterialPageRoute(
              builder: (_) => type == 'family_link'
                  ? FamilyProfileScreen(user: user)
                  : EmergencySafetyContactsScreen(user: user),
            ),
          );
        }
      } catch (e) {
        debugPrint('sese_ride: $type push tap navigation failed: $e');
      }
    }
    return;
  }

  if (type == 'shared_trip_linked' || type == 'shared_trip_update') {
    debugPrint('sese_ride: 3-way shared trip notification tap ($type) — opening LiveTripScreen.');
    final tripId = (data['tripId'] ?? '').trim();
    if (tripId.isNotEmpty) {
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

  if (type == 'trip_chat_message' ||
      type == 'chat_message' ||
      type == 'chat') {
    debugPrint('sese_ride: trip chat message tap ($type) — opening chat screen.');
    final tripId = (data['tripId'] ?? '').trim();
    final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    if (tripId.isNotEmpty && currentUid.isNotEmpty) {
      final incomingSenderRole =
          (data['senderRole'] ?? data['role'] ?? '').trim().toLowerCase();
      final localRole = RoleController.instance.currentRole == UserRole.driver ||
              incomingSenderRole == 'customer'
          ? 'driver'
          : 'customer';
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
              senderRole: localRole,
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
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser != null && currentUser.uid.isNotEmpty) {
      _ensureDriverShellVisibleForIncomingOffer(currentUser.uid);
    }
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
StreamSubscription<String>? _nativeOrderWakeSub;
StreamSubscription<Map<String, String>>? _foregroundCallPushSub;
final Set<String> _handledNativeCallActionKeys = <String>{};
AppUser? _activeAuthUser;
AuthRepository? _activeAuthRepo;
bool _authGateMounted = false;

void _ensureDriverShellVisibleForIncomingOffer(String userId) {
  if (userId.isEmpty) return;
  final wasCustomer = RoleController.instance.currentRole != UserRole.driver;
  unawaited(RoleController.instance.activateMode(userId, UserRole.driver));

  final navState = IncomingCallOverlay.navigatorKey.currentState;
  if (navState == null) return;

  // If _AuthGate was detached (e.g. ModeSwitcher used pushAndRemoveUntil) and
  // the user was currently on CustomerHomeShell, explicitly switch back to
  // DriverHomeShell so _PingListener is mounted to display the incoming offer.
  if (!_authGateMounted &&
      wasCustomer &&
      _activeAuthUser != null &&
      _activeAuthUser!.uid == userId &&
      _activeAuthRepo != null) {
    final user = _activeAuthUser!;
    final auth = _activeAuthRepo!;
    navState.pushAndRemoveUntil(
      MaterialPageRoute(
        builder: (_) => PermissionOnboardingGate.wrap(
          user: user,
          role: UserRole.driver,
          auth: auth,
          child: DriverHomeShell(user: user, auth: auth),
        ),
      ),
      (route) => false,
    );
  } else if (wasCustomer && navState.canPop()) {
    navState.popUntil((route) => route.isFirst);
  }
}

void _ensureNativeCallActionListener() {
  DriverWakeService.instance.initialize();
  PushNotificationService.onCancelNativeCallNotification =
      DriverWakeService.instance.cancelCallNotification;
  PushNotificationService.canShowCallOverlay =
      DriverWakeService.instance.canDrawOverlays;
  PushNotificationService.onWakeForIncomingCall =
      DriverWakeService.instance.bringAppToForeground;
  _nativeCallActionSub ??= DriverWakeService.instance.incomingCallActionStream
      .listen(_handleNativeCallAction);
  _foregroundCallPushSub ??=
      PushNotificationService.onMessageDataStream.stream.listen((data) async {
    final type = (data['type'] ?? '').trim();
    if (type != 'incoming_call' && type != 'call' && type != 'voip_call') return;
    final callId = (data['callId'] ?? '').trim();
    if (callId.isEmpty) return;
    final receiverId = (data['receiverId'] ?? '').trim();
    final currentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    if (currentUid.isEmpty) return;
    if (receiverId.isNotEmpty && receiverId != currentUid) return;
    debugPrint(
      '[InAppCall] Foreground FCM hint received -> callId=$callId, receiver=$currentUid',
    );
    await _ensureCallManagerInitializedForCurrentUser();
    CallServiceManager.instance.presentIncomingCallHint(
      callId: callId,
      callerId: (data['callerId'] ?? '').trim(),
      callerName: ((data['callerName'] ?? '').trim().isEmpty)
          ? 'Caller'
          : data['callerName']!.trim(),
      callerAvatar: data['callerAvatar'],
    );
  });
  _nativeOrderWakeSub ??= DriverWakeService.instance.incomingOrderIdStream
      .listen((orderId) {
    if (orderId.isEmpty) return;
    final payload = <String, String>{
      'tripId': orderId,
      'type': 'incoming_order',
    };
    PushNotificationService.incomingOfferNotifier.value = payload;
    try {
      PushNotificationService.onMessageDataStream.add(payload);
    } catch (_) {}
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser != null && currentUser.uid.isNotEmpty) {
      _ensureDriverShellVisibleForIncomingOffer(currentUser.uid);
    }
  });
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
  final actionKey = '$callId:$action';
  if (_handledNativeCallActionKeys.contains(actionKey)) {
    return;
  }
  if (_handledNativeCallActionKeys.length >= 64) {
    _handledNativeCallActionKeys.remove(_handledNativeCallActionKeys.first);
  }
  _handledNativeCallActionKeys.add(actionKey);

  final callerId = (payload['callerId'] ?? '').trim();
  final rawCallerName = (payload['callerName'] ?? '').trim();
  final callerName = rawCallerName.isEmpty ? 'Caller' : rawCallerName;
  final callerAvatar = (payload['callerAvatar'] ?? '').trim();

  unawaited(PushNotificationService.cancelIncomingCallNotification(callId: callId));

  if (action == 'reject' || action == 'decline') {
    PushNotificationService.markCallDismissed(callId);
    await CallServiceManager.instance.rejectCall(
      callId,
      reason: 'declined_from_notification',
    );
    return;
  }

  if (CallServiceManager.instance.isCallTerminalOrActive(callId)) {
    return;
  }

  await _ensureCallManagerInitializedForCurrentUser();

  if (action == 'open') {
    // Surfaced via overlay wake / tapping notification body: present the single
    // unified IncomingCallOverlay top bar without pushing duplicate UIs.
    CallServiceManager.instance.presentIncomingCallHint(
      callId: callId,
      callerId: callerId,
      callerName: callerName,
      callerAvatar: callerAvatar,
    );
    return;
  }

  if (action == 'accept') {
    PushNotificationService.markCallDismissed(callId);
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
Future<void>? _credsInitInFlight;
bool _credsListenerAttached = false;

Future<void> _initDynamicMapCredentials({bool force = false}) {
  if (!force && MapConfigController.instance.currentConfig.hasAnyValidProvider) {
    return Future<void>.value();
  }
  if (_credsInitInFlight != null) {
    return _credsInitInFlight!;
  }
  final future = _performInitDynamicMapCredentials(force: force);
  _credsInitInFlight = future;
  return future.whenComplete(() {
    if (identical(_credsInitInFlight, future)) {
      _credsInitInFlight = null;
    }
  });
}

Future<void> _performInitDynamicMapCredentials({required bool force}) async {
  SeseUniversalMap.onRefreshCredentials = _initDynamicMapCredentials;
  final ctrl = MapConfigController.instance;
  if (FirebaseAuth.instance.currentUser == null) {
    ctrl.isRefreshingCredentialsNotifier.value = false;
    return;
  }
  ctrl.isRefreshingCredentialsNotifier.value = true;

  // Keep native credentials in sync with real-time system_config/api_keys updates.
  if (!_credsListenerAttached) {
    _credsListenerAttached = true;
    ctrl.configNotifier.addListener(() {
      // ignore: discarded_futures
      _injectNativeMapCredentials(ctrl.currentConfig);
    });
  }

  // Subscribe (or re-subscribe after authentication) to live Firestore snapshots
  // so credentials, caps, and usage counters apply as soon as Firestore connects.
  if (force || _apiKeysSub == null) {
    await _apiKeysSub?.cancel();
    _apiKeysSub = const ApiKeysService().streamApiKeys().listen(
      (liveKeys) async {
        final cfg = ctrl.buildEffectiveConfigFromApiKeys(liveKeys);
        if (cfg.hasAnyValidProvider) {
          await _injectNativeMapCredentials(cfg);
        }
        ctrl.applyApiKeysConfig(liveKeys);
      },
      onError: (Object e) {
        debugPrint('sese_ride: streamApiKeys listener warning: $e');
      },
    );
  }

  if (force || _remoteKeysSub == null) {
    await _remoteKeysSub?.cancel();
    _remoteKeysSub = const RemoteKeysService().streamRemoteKeys().listen(
      (remoteKeys) async {
        if (remoteKeys.globalMapConfig.hasAnyValidProvider) {
          await _injectNativeMapCredentials(remoteKeys.globalMapConfig);
        }
        ctrl.applyRemoteKeysConfig(remoteKeys);
      },
      onError: (Object e) {
        debugPrint('sese_ride: streamRemoteKeys listener warning: $e');
      },
    );
  }

  try {
    final detailed = await const ApiKeysService()
        .fetchApiKeysDetailed()
        .timeout(const Duration(seconds: 5));

    if (!detailed.hadError) {
      final apiKeys = detailed.config;
      final resolved = ctrl.buildEffectiveConfigFromApiKeys(apiKeys);
      if (resolved.hasAnyValidProvider) {
        await _injectNativeMapCredentials(resolved);
        // Cache the resolved provider so cold-starts can skip a re-init delay.
        DriverSessionCache.instance.saveMapProvider(apiKeys.effectiveProvider);
        debugPrint(
            'sese_ride: Dynamic map credentials initialized (provider: ${apiKeys.effectiveProvider})');
      }
      ctrl.applyApiKeysConfig(
        apiKeys,
        isAuthoritativeEmpty: detailed.fromServer && !resolved.hasAnyValidProvider,
      );
      if (resolved.hasAnyValidProvider) return;
    }

    // Secondary fallback to RemoteKeysService when api_keys had no valid key or
    // failed pre-auth.
    final remoteKeys = await const RemoteKeysService()
        .fetchRemoteKeys()
        .timeout(const Duration(seconds: 3));
    if (remoteKeys.globalMapConfig.hasAnyValidProvider) {
      await _injectNativeMapCredentials(remoteKeys.globalMapConfig);
      ctrl.applyRemoteKeysConfig(remoteKeys);
      ctrl.markCredentialsFetchOutcome(failed: false);
    } else if (!detailed.hadError && detailed.fromServer) {
      ctrl.applyRemoteKeysConfig(remoteKeys, isAuthoritativeEmpty: true);
    } else {
      // Only surface a retryable failure UI when already authenticated; pre-auth
      // failures on LoginPage stay in initializing state until Auth completes.
      final isSignedIn = FirebaseAuth.instance.currentUser != null;
      ctrl.markCredentialsFetchOutcome(failed: isSignedIn && detailed.hadError);
    }
  } catch (e) {
    debugPrint('sese_ride: _initDynamicMapCredentials fallback warning: $e');
    final isSignedIn = FirebaseAuth.instance.currentUser != null;
    ctrl.markCredentialsFetchOutcome(failed: isSignedIn);
  } finally {
    ctrl.isRefreshingCredentialsNotifier.value = false;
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
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser != null && currentUser.uid.isNotEmpty) {
      _ensureDriverShellVisibleForIncomingOffer(currentUser.uid);
    }
  } catch (e) {
    debugPrint('_consumeKilledStateOffer failed (non-fatal): $e');
  }
}

class MyApp extends StatefulWidget {
  final AuthRepository? authRepository;
  final bool showSplash;

  /// Optional async bootstrap future awaited concurrently with splash / waiting
  /// view so cold starts render Frame 1 without waiting for network init.
  final Future<void>? bootstrapFuture;
  final ValueListenable<({String version, SecurityCheckResult? security})>?
      bootstrapState;

  /// Running build version, resolved in `main()`. Empty or null means unknown,
  /// which `_AppGuard` treats as "supported" so a platform-channel failure can
  /// never lock users out of the app.
  final String? installedVersion;
  final SecurityCheckResult? securityResult;

  const MyApp({
    super.key,
    this.authRepository,
    this.showSplash = false,
    this.bootstrapFuture,
    this.bootstrapState,
    this.installedVersion,
    this.securityResult,
  });

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  bool _securityShown = false;

  void _maybeShowSecurityModal(SecurityCheckResult? result) {
    if (_securityShown || result?.hasViolation != true) return;
    _securityShown = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = IncomingCallOverlay.navigatorKey.currentContext;
      if (ctx != null && result != null) {
        // ignore: discarded_futures
        SecurityBootstrapService.instance.showSecurityModal(ctx, result);
      }
    });
  }

  @override
  void initState() {
    super.initState();
    PushNotificationService.isAppInForeground = true;
    WidgetsBinding.instance.addObserver(this);
    // Best-effort restore of the persisted theme (defaults to system).
    ThemeController.instance.load();

    _maybeShowSecurityModal(
      widget.bootstrapState?.value.security ?? widget.securityResult,
    );
    widget.bootstrapState?.addListener(_onBootstrapUpdated);
  }

  void _onBootstrapUpdated() {
    _maybeShowSecurityModal(widget.bootstrapState?.value.security);
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.bootstrapState?.removeListener(_onBootstrapUpdated);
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
    final effectiveVersion =
        widget.bootstrapState?.value.version ?? widget.installedVersion ?? '';

    // Rebuilds the gate when a live Remote Config push changes a gated flag.
    final gate = ValueListenableBuilder<int>(
      valueListenable: RemoteConfigService.revision,
      builder: (context, _, _) => _AppGuard(
        installedVersion: effectiveVersion,
        child: widget.bootstrapFuture == null
            ? _AuthGate(authRepository: widget.authRepository)
            : FutureBuilder<void>(
                future: widget.bootstrapFuture,
                builder: (context, bootSnap) {
                  if (bootSnap.connectionState != ConnectionState.done) {
                    return const _BrandedWaitingScaffold();
                  }
                  return _AuthGate(authRepository: widget.authRepository);
                },
              ),
      ),
    );

    return ValueListenableBuilder<ThemeMode>(
      valueListenable: ThemeController.instance,
      builder: (context, themeMode, _) {
        return MaterialApp(
          debugShowCheckedModeBanner: false,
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
                  return Stack(
                    children: [
                      CustomerBidOverlay(
                        userId: isDriverMode ? '' : uid,
                        child: child ?? const SizedBox.shrink(),
                      ),
                      Positioned.fill(
                        child: GlobalSosShieldOverlay(
                          navigatorKey: IncomingCallOverlay.navigatorKey,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
          home: widget.showSplash
              ? SeSeSplashScreen(
                  nextScreen: gate,
                  minDuration: const Duration(milliseconds: 950),
                  readyFuture: widget.bootstrapFuture,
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

class _BrandedWaitingScaffold extends StatelessWidget {
  const _BrandedWaitingScaffold();

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF121212) : Colors.white,
      body: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SeSeLogo(size: 132),
            SizedBox(height: 24),
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFFFB800)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AuthGateState extends State<_AuthGate> {
  /// Created once in [initState] and held for the widget's lifetime.
  /// Using [widget.authRepository] when injected (tests), or a fresh
  /// [FirebaseAuthRepository] otherwise — both are created exactly once.
  late final AuthRepository _auth;
  String? _modeRestoreUid;
  String? _credentialsSyncedUid;
  String? _lastAuthUid;
  Future<UserRole>? _modeRestoreFuture;
  UserRole? _initialCachedMode;

  @override
  void initState() {
    super.initState();
    _authGateMounted = true;
    _auth = widget.authRepository ?? FirebaseAuthRepository();
    _activeAuthRepo = _auth;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(UpdatePromptService.checkUsingRemoteConfig(context: context));
    });
  }

  @override
  void dispose() {
    _authGateMounted = false;
    super.dispose();
  }

  /// Resolves the device's IANA timezone (with safe offset mapping fallback)
  /// and syncs it to `users/{uid}` and `drivers/{uid}` so weekly Monday–Sunday
  /// PDF statements always calculate in each user's local timezone.
  static Future<void> _syncUserDeviceTimezone(String uid) async {
    if (uid.isEmpty) return;
    try {
      final now = DateTime.now();
      final offsetMin = now.timeZoneOffset.inMinutes;
      final tzName = now.timeZoneName.trim();
      final iana = _resolveIanaTimezone(tzName, offsetMin);
      final payload = <String, dynamic>{
        'timezone': iana,
        'timezoneOffsetMinutes': offsetMin,
      };
      final db = FirebaseFirestore.instance;
      await db.collection('users').doc(uid).set(payload, SetOptions(merge: true));
      try {
        final drvRef = db.collection('drivers').doc(uid);
        final drvSnap = await drvRef.get();
        if (drvSnap.exists) {
          await drvRef.set(payload, SetOptions(merge: true));
        }
      } catch (_) {
        // Non-driver account or read/write permission denied: ignore gracefully
      }
    } catch (e) {
      debugPrint('sese_ride: _syncUserDeviceTimezone skipped: $e');
    }
  }

  static String _resolveIanaTimezone(String tzName, int offsetMinutes) {
    if (tzName.contains('/')) return tzName;
    switch (tzName.toUpperCase()) {
      case 'WAT':
        return 'Africa/Lagos';
      case 'GMT':
      case 'BST':
      case 'UTC':
        return 'Europe/London';
      case 'EAT':
        return 'Africa/Nairobi';
      case 'SAST':
        return 'Africa/Johannesburg';
      case 'EST':
      case 'EDT':
        return 'America/New_York';
      case 'CST':
      case 'CDT':
        return 'America/Chicago';
      case 'PST':
      case 'PDT':
        return 'America/Los_Angeles';
      case 'CET':
      case 'CEST':
        return 'Europe/Berlin';
      case 'GST':
        return 'Asia/Dubai';
      case 'IST':
        return 'Asia/Kolkata';
    }
    // Offset-based IANA fallback for global coverage
    const offsetMap = <int, String>{
      0: 'Europe/London',
      60: 'Africa/Lagos',
      120: 'Africa/Johannesburg',
      180: 'Africa/Nairobi',
      240: 'Asia/Dubai',
      330: 'Asia/Kolkata',
      480: 'Asia/Singapore',
      -300: 'America/New_York',
      -240: 'America/New_York',
      -360: 'America/Chicago',
      -480: 'America/Los_Angeles',
    };
    return offsetMap[offsetMinutes] ?? 'Africa/Lagos';
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: UserSessionStateService.instance.isSigningOutNotifier,
      builder: (context, isSigningOut, _) {
        if (isSigningOut) {
          return const _BrandedWaitingScaffold();
        }
        return StreamBuilder<AppUser?>(
          stream: _auth.authStateChanges,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const _BrandedWaitingScaffold();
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
          final previousUid = _lastAuthUid;
          _activeAuthUser = null;
          _lastAuthUid = null;
          _modeRestoreUid = null;
          _credentialsSyncedUid = null;
          _modeRestoreFuture = null;
          _initialCachedMode = null;
          unawaited(_apiKeysSub?.cancel());
          _apiKeysSub = null;
          unawaited(_remoteKeysSub?.cancel());
          _remoteKeysSub = null;
          MapConfigController.instance.stopStreams();
          // Clear ALL per-user navigation/tab/draft/role/driver caches on sign-out
          // so the next login starts completely fresh on its own state.
          unawaited(
            UserSessionStateService.instance.clearAllOnSignOut(
              userId: previousUid,
            ),
          );
          return LoginPage(auth: _auth);
        }

        _activeAuthUser = user;
        _activeAuthRepo = _auth;

        if (_lastAuthUid != user.uid) {
          _lastAuthUid = user.uid;
          unawaited(_syncUserDeviceTimezone(user.uid));
          unawaited(
            PublicProfileAvatarService.instance.syncOwnPublicProfile(
              uid: user.uid,
              fullName: user.fullName,
              photoUrl: user.photoUrl,
            ),
          );
          // Chain CallServiceManager.initialize AFTER bindActiveUser finishes so
          // any prior-account clearUserSession() completes BEFORE subscribing the
          // new user's incoming-call listener.
          unawaited(
            UserSessionStateService.instance.bindActiveUser(user.uid).then((_) async {
              if (_lastAuthUid != user.uid) return;
              await CallServiceManager.instance.initialize(
                currentUserId: user.uid,
                displayName: user.fullName,
                avatarUrl: user.photoUrl,
              );
            }),
          );
        } else if (!CallServiceManager.instance.isInitialized) {
          // ignore: discarded_futures
          CallServiceManager.instance.initialize(
            currentUserId: user.uid,
            displayName: user.fullName,
            avatarUrl: user.photoUrl,
          );
        }
        _ensureNativeCallActionListener();

        // /system_config/api_keys requires an authenticated session in Firestore rules.
        // Re-fetch & re-subscribe as soon as Auth signs in so fresh login -> Permissions
        // -> Home always mounts with valid map keys without requiring an app restart.
        if (_credentialsSyncedUid != user.uid) {
          _credentialsSyncedUid = user.uid;
          unawaited(_initDynamicMapCredentials(force: true));
          unawaited(CountryCurrencyService.instance.refreshCachedRates());
        }

        // Driver onboarding gate:
        // - `pending_onboarding` (fresh Create Account, Step 2 not yet
        //   submitted) -> Step 2 Personal Information Form.
        // - Any other driver state (pending hub review, approved) lands on
        //   Driver Home: a persistent banner covers the pending state and
        //   Fleet & Vehicles stays reachable while verification is pending.
        if (user.role == UserRole.driver && user.isPendingOnboarding) {
          return DriverOnboardingScreen(user: user, auth: _auth);
        }

        // All authenticated sese_ride accounts (including admin/superRole/agent
        // accounts using dual-role Driver Mode) resolve their active shell via
        // RoleController so online drivers and incoming order wakes always
        // restore cleanly into Driver Mode instead of falling back to Customer.
        final fallbackMode =
            user.role == UserRole.driver ? UserRole.driver : UserRole.customer;
        if (_modeRestoreUid != user.uid || _modeRestoreFuture == null) {
          _modeRestoreUid = user.uid;
          _initialCachedMode = RoleController.instance
              .getCachedRoleSync(user.uid, fallbackMode);
          _modeRestoreFuture = RoleController.instance.restoreSession(
            userId: user.uid,
            fallbackRole: fallbackMode,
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
        return FutureBuilder<UserRole>(
          future: _modeRestoreFuture,
          initialData: _initialCachedMode,
          builder: (context, modeSnapshot) {
            if (modeSnapshot.connectionState != ConnectionState.done &&
                !modeSnapshot.hasData) {
              return const _BrandedWaitingScaffold();
            }
            return ListenableBuilder(
              listenable: RoleController.instance,
              builder: (context, _) {
                final activeRole = RoleController.instance.currentRole;
                switch (activeRole) {
                  case UserRole.customer:
                  case UserRole.admin:
                  case UserRole.superRole:
                  case UserRole.agent:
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
                }
              },
            );
          },
        );
      },
    );
      },
    );
  }
}
