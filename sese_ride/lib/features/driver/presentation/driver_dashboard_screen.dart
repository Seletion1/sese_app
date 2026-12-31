import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/services/remote_config_service.dart';
import '../../customer/services/location_service.dart';
import '../../notifications/notification_inbox_screen.dart';
import '../../permissions/location_permission_map_overlay.dart';
import '../../permissions/permission_onboarding_screen.dart';
import '../../permissions/permission_onboarding_service.dart';
import '../../sos/ride_check_trip_watcher.dart';
import '../../trips/models/trip_models.dart';
import '../../trips/presentation/trip_rating_dialog.dart';
import '../../trips/services/trip_rating_service.dart';
import '../../../widgets/map_provider.dart';
import '../services/driver_fleet_service.dart';
import '../services/driver_status_service.dart';
import '../services/driver_dispatch_service.dart';
import '../services/navigation_launcher_service.dart';
import '../services/driver_presence_service.dart';
import '../services/driver_wake_service.dart';
import 'driver_fleet_screen.dart';
import 'online_verification_shield_modal.dart';
import 'widgets/quick_face_check_screen.dart';
import 'widgets/driver_active_trip_card.dart';
import 'widgets/document_compliance_countdown.dart';
import 'widgets/incoming_offer_sheet.dart';
import 'widgets/order_feed.dart';
import 'widgets/order_pool_sheet.dart';
import 'widgets/slide_to_offline.dart';
import 'widgets/turn_by_turn_banner.dart';
import '../../payments/sese_service.dart';
import 'earnings_screen.dart';
import '../services/earnings_service.dart';
import 'widgets/verification_banner.dart';
import 'widgets/roadside_grace_helpers.dart';
import 'widgets/driver_readiness_flow.dart';

class _ProfileVerificationCheck {
  final bool isVerified;
  final bool isRejected;
  final String rejectionReason;

  const _ProfileVerificationCheck({
    required this.isVerified,
    this.isRejected = false,
    this.rejectionReason = '',
  });
}

class DriverDashboardScreen extends StatefulWidget {
  final DriverFleetService fleetService;

  /// Zero-trust availability handshake. Defaults to the production
  /// Cloud Functions backend; inject a fake in tests.
  final DriverStatusService? statusService;

  /// Daily commission streak data + trip actions. Defaults to the
  /// production backend; inject a fake in tests.
  final DriverStreakService? streakService;
  final String driverId;
  final RegionConfig? config;
  final AppUser? user;
  final VoidCallback? onSignOut;

  /// Test seam: seed map position without touching platform location APIs.
  final LatLng? initialPosition;

  /// True when the driver is actively viewing the Home tab in [DriverHomeShell].
  /// Used to gate automatic Order Pool presentation so it never pops up over
  /// Menu, Trips, or Help.
  final bool isHomeTabActive;

  const DriverDashboardScreen({
    super.key,
    required this.fleetService,
    this.statusService,
    this.streakService,
    this.driverId = 'current_driver',
    this.config,
    this.user,
    this.onSignOut,
    this.initialPosition,
    this.isHomeTabActive = true,
  });

  @override
  State<DriverDashboardScreen> createState() => _DriverDashboardScreenState();
}

class _DriverDashboardScreenState extends State<DriverDashboardScreen>
    with WidgetsBindingObserver {
  bool _isOnline = false;
  VehicleModel? _activeVehicle;
  List<VehicleModel> _fleet = [];
  bool _loading = true;

  /// Active online session ID returned by backend or generated locally.
  String? _currentSessionId;

  /// True when this device's online session was superseded or taken offline
  /// by another device. Drives the non-intrusive notification banner.
  bool _sessionOverriddenOnOtherDevice = false;
  String? _lastOverriddenBySessionId;

  String get _ackTakeoverPrefsKey =>
      'driver_ack_takeover_session_${widget.driverId}';

  Future<void> _acknowledgeTakeoverSession(String? sessionId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (sessionId == null || sessionId.isEmpty) {
        await prefs.remove(_ackTakeoverPrefsKey);
      } else {
        await prefs.setString(_ackTakeoverPrefsKey, sessionId);
      }
    } catch (_) {}
  }

  /// Real-time subscription to driver availability document (`driver_status/{uid}`).
  StreamSubscription<DriverStatusSnapshot>? _statusSubscription;
  bool _hasReceivedInitialStatusSnapshot = false;

  /// Listener callback for silent FCM data messages indicating session termination.
  VoidCallback? _pushSessionListener;

  /// True while the activity is backgrounded (overlay bubble owns the UI).
  bool _appPaused = false;

  // ── Driver Resting Break (Module 4) ────────────────────────────────────────
  /// True while the driver is on a deliberate rest break. Auto-push pings
  /// (Stage 1 exclusive offers) are suppressed but the Quick-Order
  /// pool badge stays visible so the driver can manually accept pool orders.
  bool _isOnBreak = false;

  /// Seconds remaining on the current break countdown.
  int _breakRemainingSeconds = 0;

  /// Ticks every second to decrement [_breakRemainingSeconds] and auto-resume
  /// when the break expires.
  Timer? _breakTimer;

  /// Camera for the home map canvas. Created once; positions move through
  /// it (never recreated — OsmMapView applies the initial center only).
  final SeSeMapController _mapController = SeSeMapController();

  /// Live GPS position stream subscription for continuous tracking & movement detection.
  StreamSubscription<Position>? _livePositionSubscription;
  LatLng? _lastServerSyncedIdlePos;
  DateTime? _lastServerIdleSyncAt;
  bool _idleLocationSyncInFlight = false;

  /// Sheet controller for the full-width draggable active trip bottom sheet.
  final DraggableScrollableController _activeTripSheetController =
      DraggableScrollableController();
  double _activeSheetExtent = _sheetCollapsedSize;

  /// Service calculating live completed trip earnings and daily net profit.
  late final EarningsService _earningsService = EarningsService();

  /// State tracking for auto-collapsing the active trip card on movement.
  ActiveTrip? _currentActiveTrip;
  ActiveTrip? _lastActiveTripForRating;
  String? _trackedTripId;
  TripStatus? _lastTrackedStatus;
  LatLng? _tripStartLocation;
  LatLng? _panOriginPosition;
  bool _hasAutoCollapsedForTrip = false;
  bool _isFollowingUser = true;

  /// Unified controller for immersive map interaction, UI autohide, and snap-to-edge sheet collapse.
  late final MapInteractionController _mapInteractionController =
      MapInteractionController(
    inactivityDuration: const Duration(seconds: 3),
    sheetCollapsedExtent: _sheetCollapsedSize,
    sheetStandardExtent: _sheetStandardSize,
    sheetController: _activeTripSheetController,
    onRecenter: _recenterMap,
    onRestoreSheet: () {
      if (mounted && !_isFollowingUser && _currentActiveTrip != null) {
        _recenterMap();
      }
    },
    onImmersiveChanged: (val) {
      if (mounted) setState(() {});
    },
  );

  bool get _isMapInteracting => _mapInteractionController.isImmersive;
  DateTime? _lastPanTime;
  List<LatLng> _activeRoutePoints = [];
  bool _activeRouteIsFallback = false;
  LatLng? _lastRoutedDest;
  double _currentSpeedKmh = 0.0;
  DateTime? _lastGpsFixTime;
  LatLng? _lastGpsPosition;
  DateTime? _lastRouteFetchTime;
  final Set<String> _ratedTripDocIds = {};

  void _onPublicAvatarUpdated() {
    if (mounted) setState(() {});
  }

  String? _resolveCustomerPhotoUrl(ActiveTrip trip) {
    return PublicProfileAvatarService.instance.resolveOrTrigger(
      trip.customerId,
      directUrl: trip.customerPhotoUrl,
    );
  }

  void _handleMapGestureStarted() {
    _mapInteractionController.notifyInteractionStarted(
      currentLat: _driverPosition.latitude,
      currentLng: _driverPosition.longitude,
    );
  }

  void _checkAndShowPostTripRating(ActiveTrip trip) async {
    final ratedDocId = '${trip.tripId}_${widget.driverId}';
    if (_ratedTripDocIds.contains(ratedDocId)) return;
    _ratedTripDocIds.add(ratedDocId);

    final ratingService = TripRatingService();
    final alreadyRated =
        await ratingService.hasRated(trip.tripId, widget.driverId);
    if (alreadyRated || !mounted) return;

    final customerId =
        trip.customerId.isNotEmpty ? trip.customerId : 'customer';
    final customerName =
        trip.customerName.isNotEmpty ? trip.customerName : 'Customer';

    // ignore: unawaited_futures
    TripRatingDialog.show(
      context,
      tripId: trip.tripId,
      raterId: widget.driverId,
      ratedUserId: customerId,
      ratedUserName: customerName,
      isRatedUserDriver: false,
      ratingService: ratingService,
    );
  }

  /// Immediately reconciles active trip state against authoritative Firestore server document.
  ///
  /// Purges orphaned/stale trips if cancelled, expired, or reassigned while offline.
  Future<void> _reconcileActiveTripWithServer({bool isManualOrReconnect = false}) async {
    final trip = _currentActiveTrip;
    if (trip == null) return;
    try {
      final snap = await FirebaseFirestore.instance
          .collection('trips')
          .doc(trip.tripId)
          .get(const GetOptions(source: Source.server));

      if (!snap.exists) {
        _purgeStaleActiveTrip('This trip is no longer active.');
        return;
      }

      final data = snap.data();
      if (data == null) {
        _purgeStaleActiveTrip('This trip is no longer active.');
        return;
      }

      final serverStatus = (data['status'] ?? '').toString().toUpperCase();
      final assignedDriverId =
          (data['driver']?['driverId'] ?? data['driverId'] ?? '').toString();

      final isDeadOrReassigned =
          serverStatus == 'CANCELLED' ||
          serverStatus == 'CANCELLED_BY_CUSTOMER' ||
          serverStatus == 'CANCELLED_BY_DRIVER' ||
          serverStatus == 'EXPIRED' ||
          serverStatus == 'RETURNED_TO_CUSTOMER' ||
          serverStatus == 'SEARCHING_DRIVER' ||
          (assignedDriverId.isNotEmpty && assignedDriverId != widget.driverId);

      if (isDeadOrReassigned) {
        final reason = serverStatus.contains('CANCEL')
            ? 'Customer has cancelled this order.'
            : 'This order was reassigned or expired.';
        _purgeStaleActiveTrip(reason);
        return;
      }
    } catch (e) {
      debugPrint('Driver active trip server reconciliation skipped: $e');
    }
  }

  /// Purges stale or cancelled active trip state immediately from UI and collapses sheet.
  void _purgeStaleActiveTrip(String userMessage) {
    if (!mounted) return;
    setState(() {
      _currentActiveTrip = null;
      _trackedTripId = null;
      _lastTrackedStatus = null;
      _activeRoutePoints = [];
    });
    TurnByTurnNavigationEngine.instance.reset();
    _collapseActiveTripSheet();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(userMessage),
        backgroundColor: Colors.red.shade800,
        duration: const Duration(seconds: 4),
      ),
    );
  }

  void _handlePushDataMessage(Map<String, String> data) {
    final type = data['type'] ?? '';
    final tripId = data['tripId'] ?? '';
    if (type == 'trip_cancelled') {
      if (_currentActiveTrip != null &&
          (_currentActiveTrip!.tripId == tripId || tripId.isEmpty)) {
        _purgeStaleActiveTrip('Customer has cancelled this order.');
      }
    } else if (type == 'AUTO_SCHEDULE_STATUS_CHANGE') {
      final goOnline = data['isOnline'] == 'true';
      if (!goOnline && _isOnline) {
        _handleRemoteSessionTermination(overriddenOnOtherDevice: false);
      }
    }
  }

  Future<void> _fetchActiveTripRoute(ActiveTrip active) async {
    if (_driverPosition.latitude == 0.0 && _driverPosition.longitude == 0.0) {
      return;
    }
    final isDropoffStage = active.status == TripStatus.inProgress;
    final destLat = isDropoffStage ? active.dropoffLat : active.pickupLat;
    final destLng = isDropoffStage ? active.dropoffLng : active.pickupLng;
    if (destLat == 0.0 || destLng == 0.0) return;

    // Keep the in-app Turn-by-Turn voice & maneuver engine synced with the active leg
    unawaited(
      TurnByTurnNavigationEngine.instance.syncActiveTripLeg(
        routeKey: '${active.tripId}_${isDropoffStage ? 'dropoff' : 'pickup'}',
        driverLat: _driverPosition.latitude,
        driverLng: _driverPosition.longitude,
        destLat: destLat,
        destLng: destLng,
      ),
    );

    final dest = LatLng(destLat, destLng);
    final now = DateTime.now();
    final sameDest = _lastRoutedDest != null &&
        _lastRoutedDest!.latitude == dest.latitude &&
        _lastRoutedDest!.longitude == dest.longitude;
    if (!_activeRouteIsFallback &&
        sameDest &&
        _lastRouteFetchTime != null &&
        now.difference(_lastRouteFetchTime!) < const Duration(seconds: 8) &&
        _activeRoutePoints.isNotEmpty) {
      return;
    }
    _lastRouteFetchTime = now;
    _lastRoutedDest = dest;

    try {
      final road = await LocationService.fetchRoadRoute(_driverPosition, dest);
      if (mounted && road.points.isNotEmpty) {
        _activeRoutePoints = road.points;
        _activeRouteIsFallback = road.isFallback;
        setState(() {});
      }
    } catch (_) {}
  }

  /// Tracks Order Pool visibility and dismissed order IDs so the sheet
  /// auto-opens whenever ANY new unseen order ID arrives (even if total count
  /// stays the same after a removal, e.g. 3 -> 2 -> 3), while staying closed
  /// when orders are merely removed (3 -> 2).
  bool _isPoolSheetOpen = false;
  Set<String> _latestPoolOrderIds = <String>{};
  Set<String> _dismissedPoolOrderIds = <String>{};

  void _handlePoolOrdersUpdated(
    Set<String> currentIds, {
    required bool hasActiveTrip,
  }) {
    _latestPoolOrderIds = currentIds;
    // Prune order IDs that have left the pool so memory stays tiny and
    // re-appearing / replacement orders are detected cleanly.
    _dismissedPoolOrderIds.retainAll(currentIds);

    if (!_isOnline) {
      _dismissedPoolOrderIds.clear();
      return;
    }
    if (hasActiveTrip ||
        _isOnBreak ||
        !widget.isHomeTabActive ||
        _isPoolSheetOpen) {
      return;
    }

    final hasNewUnseen =
        currentIds.any((id) => !_dismissedPoolOrderIds.contains(id));
    if (!hasNewUnseen) return;

    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_isOnline ||
          _isOnBreak ||
          !widget.isHomeTabActive ||
          _isPoolSheetOpen) {
        return;
      }
      final currentRoute = ModalRoute.of(context);
      if (currentRoute != null && !currentRoute.isCurrent) return;
      final stillUnseen = _latestPoolOrderIds
          .any((id) => !_dismissedPoolOrderIds.contains(id));
      if (!stillUnseen) return;
      // ignore: discarded_futures
      AppSoundService.instance.playIncomingMessageSound();
      // ignore: discarded_futures
      _openPoolSheet();
    });
  }

  /// Opens the Tier-3 pool as a bottom sheet. Accepting inside calls the
  /// zero-trust `acceptTrip` callable (atomic first-wins + verified +
  /// approved-vehicle); there is deliberately no separate `claimPoolOrder`
  /// endpoint — a second entry point to the same transaction would be a
  /// duplicate, not a feature.
  Future<void> _openPoolSheet() async {
    if (_isPoolSheetOpen || !mounted) return;
    _isPoolSheetOpen = true;
    String? accepted;
    try {
      accepted = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Colors.transparent,
        builder: (_) => OrderPoolSheet(
          streakService: _streaks,
          driverPosition: _driverPosition,
          currencySymbol: _currencySymbol,
          driverId: widget.driverId,
          activeVehicleCategory: _activeVehicle?.category.name,
        ),
      );
    } finally {
      _isPoolSheetOpen = false;
      // Snapshot every order ID currently in the pool at dismissal time so
      // removing orders keeps the sheet closed, while any brand-new order ID
      // triggers auto-open again.
      _dismissedPoolOrderIds = Set<String>.from(_latestPoolOrderIds);
    }
    if (accepted != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Order accepted — head to pickup.')),
      );
    }
  }

  /// Guards the server handshake so the UI can never self-assert status
  /// while a grant is in flight.
  bool _syncing = false;
  VehicleModel? _pendingGoOnlineVehicleAfterOverlay;

  /// Connectivity reconnection listener for instant state re-synchronization.
  StreamSubscription? _networkReconnectSub;

  /// High-priority foreground FCM listener for immediate cancellation propagation.
  StreamSubscription? _pushMessageSub;

  /// Heartbeat timer periodically verifying active trip health against authoritative server records.
  Timer? _tripReconciliationHeartbeatTimer;

  /// Driver's current coordinates. Defaults to Lagos; refined from the
  /// platform location fix when available. Centers the home map canvas and
  /// feeds the signed online payload plus the incoming-offer route preview.
  late LatLng _driverPosition;
  bool _hasLocationPermission = false;
  VoidCallback? _locationPermListener;

  /// Driver's real-time heading (compass bearing 0–360°, clockwise from north).
  /// Updated on every GPS tick and forwarded to the NAV arrow marker so the
  /// chevron always points in the direction of travel.
  double _driverBearing = 0.0;

  late final DriverStatusService _status =
      widget.statusService ?? DriverStatusService();

  /// Streak streams/actions. Constructing never touches Firebase.
  late final DriverStreakService _streaks =
      widget.streakService ?? DriverStreakService(driverId: widget.driverId);

  late Stream<ActiveTrip?> _activeTripStream;

  String get _currencySymbol => widget.config?.currencySymbol ?? '₦';

  @override
  void initState() {
    super.initState();
    _streaks.driverId ??= widget.driverId;
    _activeTripStream = _streaks.activeTripStream(widget.driverId);
    WidgetsBinding.instance.addObserver(this);
    PublicProfileAvatarService.instance.addListener(_onPublicAvatarUpdated);
    final fast = LocationService.lastKnownPosition;
    // Fall back to last GPS fix persisted by [DriverSessionCache] so the map
    // centres instantly on cold-start before the first live position arrives.
    final cachedLat = DriverSessionCache.instance.lastLatitude;
    final cachedLng = DriverSessionCache.instance.lastLongitude;
    final cachedFix = (cachedLat != null && cachedLng != null)
        ? LatLng(cachedLat, cachedLng)
        : null;
    _driverPosition =
        widget.initialPosition ?? fast ?? cachedFix ?? const LatLng(6.5244, 3.3792); // Lagos fallback
    _loadFleet();
    _hasLocationPermission =
        PermissionOnboardingService.locationGrantedNotifier.value;
    _locationPermListener = () {
      final granted =
          PermissionOnboardingService.locationGrantedNotifier.value;
      if (!mounted) return;
      if (granted != _hasLocationPermission) {
        setState(() => _hasLocationPermission = granted);
      }
      if (granted) {
        unawaited(_resolvePosition());
        _startLivePositionTracking();
      }
    };
    PermissionOnboardingService.locationGrantedNotifier
        .addListener(_locationPermListener!);
    unawaited(PermissionOnboardingService.refreshLocationStatus());
    _resolvePosition();
    _startLivePositionTracking();
    _initSessionControl();
    _activeTripSheetController.addListener(_onActiveTripSheetChanged);
    _mapController.onFollowingChanged = () {
      if (!mounted) return;
      void applyFollowingChange() {
        if (!mounted) return;
        setState(() {
          _isFollowingUser = _mapController.isFollowingUser;
          if (!_isFollowingUser) {
            _lastPanTime = DateTime.now();
            _panOriginPosition = _driverPosition;
            _handleMapGestureStarted();
          }
        });
      }

      final phase = SchedulerBinding.instance.schedulerPhase;
      if (phase == SchedulerPhase.idle ||
          phase == SchedulerPhase.postFrameCallbacks) {
        applyFollowingChange();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) => applyFollowingChange());
      }
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _mapController.move(_driverPosition, 15.0);
    });

    // Network connectivity listener: instant re-sync the moment internet returns
    _networkReconnectSub = NetworkStatusService.instance.onReconnected.listen((_) {
      if (mounted) {
        debugPrint('DriverDashboardScreen: Network restored, reconciling state with server.');
        unawaited(_reconcileActiveTripWithServer(isManualOrReconnect: true));
      }
    });

    // High-priority push data listener: immediate cancellation handling
    _pushMessageSub =
        PushNotificationService.onMessageDataStream.stream.listen(_handlePushDataMessage);

    // Periodic heartbeat: ensures orphaned/stale trips are purged if offline during cancellation
    _tripReconciliationHeartbeatTimer = Timer.periodic(
      const Duration(seconds: 25),
      (_) {
        if (_currentActiveTrip != null && mounted) {
          unawaited(_reconcileActiveTripWithServer());
        }
      },
    );
  }

  static bool _isAutoScheduledSession(String? sessionId) =>
      sessionId != null && sessionId.startsWith('auto_schedule_');

  void _initSessionControl() {
    _statusSubscription =
        _status.driverStatusStream(widget.driverId).listen((snapshot) {
      if (!mounted) return;
      if (!_hasReceivedInitialStatusSnapshot) {
        _hasReceivedInitialStatusSnapshot = true;
        unawaited(_restoreOnlineSession(snapshot));
        return;
      }

      if (!_isOnline) {
        if (snapshot.isOnline &&
            _isAutoScheduledSession(snapshot.activeSessionId)) {
          _applyAutoScheduledOnline(snapshot.activeSessionId!);
        }
        return;
      }

      // Currently online on this device: handle remote/auto-schedule offline
      // or session takeover on another device.
      if (!snapshot.isOnline) {
        _handleRemoteSessionTermination(overriddenOnOtherDevice: false);
        return;
      }

      if (_currentSessionId != null &&
          snapshot.activeSessionId != null &&
          snapshot.activeSessionId != _currentSessionId) {
        if (_isAutoScheduledSession(snapshot.activeSessionId)) {
          _applyAutoScheduledOnline(snapshot.activeSessionId!);
        } else {
          _handleRemoteSessionTermination(
            overriddenOnOtherDevice: true,
            overridingSessionId: snapshot.activeSessionId,
          );
        }
      }
    });

    _pushSessionListener = () {
      final event = PushNotificationService.driverSessionTerminatedEvents.value;
      if (event == null || !mounted) return;
      final termSession = event['terminatedSessionId']?.toString();
      final overridingSession = event['activeSessionId']?.toString();
      // Consume the event so it cannot re-fire on subsequent rebuilds.
      PushNotificationService.driverSessionTerminatedEvents.value = null;
      if (_isOnline &&
          (termSession == null ||
              termSession == _currentSessionId ||
              _currentSessionId == null)) {
        _handleRemoteSessionTermination(
          overriddenOnOtherDevice: true,
          overridingSessionId: overridingSession,
        );
      }
    };
    PushNotificationService.driverSessionTerminatedEvents
        .addListener(_pushSessionListener!);
  }

  void _applyAutoScheduledOnline(String sessionId) {
    if (!mounted) return;
    setState(() {
      _isOnline = true;
      _currentSessionId = sessionId;
      _streaks.activeSessionId = sessionId;
      _sessionOverriddenOnOtherDevice = false;
    });
    _activateOnlinePresence(sessionId: sessionId, playChime: true);
  }

  void _activateOnlinePresence({
    required String sessionId,
    bool playChime = false,
  }) {
    final effectiveDriverId =
        widget.driverId.isNotEmpty && widget.driverId != 'current_driver'
            ? widget.driverId
            : (widget.user?.uid ??
                fb.FirebaseAuth.instance.currentUser?.uid ??
                widget.driverId);
    unawaited(_persistOnlineSession(sessionId));
    _lastOverriddenBySessionId = null;
    PushNotificationService.driverSessionTerminatedEvents.value = null;
    unawaited(_acknowledgeTakeoverSession(null));
    DriverSessionCache.instance.saveSessionState(
      isOnline: true,
      driverUid: effectiveDriverId,
      sessionId: sessionId,
      activeTripId: _currentActiveTrip?.tripId ?? '',
    );
    if (playChime) {
      // ignore: discarded_futures
      AppSoundService.instance.playOnlineSound();
    }
    unawaited(MediaPermissionService.ensureBackgroundLocation());
    unawaited(PushNotificationService.showOngoingOnlineAlert());
    unawaited(DriverPresenceService.instance.onDriverOnline(
      driverId: effectiveDriverId,
    ));
    unawaited(DriverWakeService.instance.syncForegroundServiceState(
      isOnline: true,
      hasActiveTrip: _currentActiveTrip != null,
      driverUid: effectiveDriverId,
      activeTripId: _currentActiveTrip?.tripId,
    ));
    unawaited(PushNotificationService.subscribe('driver_${widget.driverId}'));
  }

  Future<void> _restoreOnlineSession(DriverStatusSnapshot snapshot) async {
    SharedPreferences prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (e) {
      debugPrint('DriverDashboard: could not restore online session: $e');
      return;
    }
    final savedSessionId = prefs.getString('driver_online_session');

    if (!snapshot.isOnline) {
      await DriverPresenceService.instance.onDriverOffline();
      return;
    }

    final activeSessionId = snapshot.activeSessionId;
    final hasLocalSavedSession =
        savedSessionId != null && savedSessionId.isNotEmpty;
    final matchesSaved =
        hasLocalSavedSession &&
        activeSessionId != null &&
        savedSessionId == activeSessionId;
    final isAutoScheduled = _isAutoScheduledSession(activeSessionId);

    if (activeSessionId == null || (!matchesSaved && !isAutoScheduled)) {
      if (hasLocalSavedSession) {
        await prefs.remove('driver_online_session');
      }
      // Show the takeover banner ONLY if THIS device genuinely had an active
      // online session displaced by a different device's activeSessionId,
      // and ONLY once per takeover event.
      final alreadyAcked =
          activeSessionId != null &&
          prefs.getString(_ackTakeoverPrefsKey) == activeSessionId;
      if (hasLocalSavedSession &&
          activeSessionId != null &&
          activeSessionId.isNotEmpty &&
          !alreadyAcked) {
        await prefs.setString(_ackTakeoverPrefsKey, activeSessionId);
        if (mounted) {
          setState(() {
            _lastOverriddenBySessionId = activeSessionId;
            _sessionOverriddenOnOtherDevice = true;
          });
        }
      }
      return;
    }

    if (!mounted || _isOnline) return;
    setState(() {
      _isOnline = true;
      _currentSessionId = activeSessionId;
      _streaks.activeSessionId = activeSessionId;
      _sessionOverriddenOnOtherDevice = false;
    });
    _activateOnlinePresence(sessionId: activeSessionId);
  }

  Future<void> _persistOnlineSession(String? sessionId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      const key = 'driver_online_session';
      if (sessionId == null || sessionId.isEmpty) {
        await prefs.remove(key);
      } else {
        await prefs.setString(key, sessionId);
      }
    } catch (e) {
      debugPrint('DriverDashboard: online session persistence failed: $e');
    }
  }

  void _handleRemoteSessionTermination({
    bool overriddenOnOtherDevice = true,
    String? overridingSessionId,
  }) {
    if (!_isOnline && !_sessionOverriddenOnOtherDevice) return;
    setState(() {
      _isOnline = false;
      _currentSessionId = null;
      _streaks.activeSessionId = null;
      _lastOverriddenBySessionId =
          overriddenOnOtherDevice ? overridingSessionId : null;
      _sessionOverriddenOnOtherDevice = overriddenOnOtherDevice;
    });
    if (overriddenOnOtherDevice &&
        overridingSessionId != null &&
        overridingSessionId.isNotEmpty) {
      unawaited(_acknowledgeTakeoverSession(overridingSessionId));
    }

    // Clear the driver session cache so the next cold-start knows the driver
    // is offline and shows the splash + normal boot sequence.
    DriverSessionCache.instance.saveSessionState(
      isOnline: false,
      driverUid: widget.driverId,
      sessionId: '',
      activeTripId: _currentActiveTrip?.tripId ?? '',
    );

    // Cleanup background and foreground services on this device
    // ignore: discarded_futures
    AppSoundService.instance.playOfflineSound();
    // ignore: discarded_futures
    PushNotificationService.cancelOnlineAlert();
    // ignore: discarded_futures
    DriverPresenceService.instance.onDriverOffline();
    // ignore: discarded_futures
    DriverWakeService.instance.syncForegroundServiceState(
      isOnline: false,
      hasActiveTrip: _currentActiveTrip != null,
      driverUid: widget.driverId,
      activeTripId: _currentActiveTrip?.tripId,
    );
    // ignore: discarded_futures
    PushNotificationService.unsubscribe('driver_${widget.driverId}');
    unawaited(_persistOnlineSession(null));
    _dismissAndClearOfferState();
  }

  void _dismissAndClearOfferState() {
    PushNotificationService.incomingOfferNotifier.value = null;
    SharedPreferences.getInstance().then((prefs) {
      prefs.remove('pending_offer_payload');
    }).catchError((_) {});
  }

  void _onActiveTripSheetChanged() {
    if (_activeTripSheetController.isAttached) {
      _activeSheetExtent = _activeTripSheetController.size;
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _activeTripSheetController.removeListener(_onActiveTripSheetChanged);
    _mapInteractionController.dispose();
    WidgetsBinding.instance.removeObserver(this);
    PublicProfileAvatarService.instance.removeListener(_onPublicAvatarUpdated);
    if (_locationPermListener != null) {
      PermissionOnboardingService.locationGrantedNotifier
          .removeListener(_locationPermListener!);
    }
    _statusSubscription?.cancel();
    _livePositionSubscription?.cancel();
    _activeTripSheetController.dispose();
    if (_pushSessionListener != null) {
      PushNotificationService.driverSessionTerminatedEvents
          .removeListener(_pushSessionListener!);
    }
    _breakTimer?.cancel();
    _networkReconnectSub?.cancel();
    _pushMessageSub?.cancel();
    _tripReconciliationHeartbeatTimer?.cancel();
    TurnByTurnNavigationEngine.instance.reset();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // `inactive` fires on brief focus losses (call overlays, notification shade
    // pull-down, task-switcher peek). We should NOT treat these as a full
    // background event — doing so would incorrectly toggle the bubble and
    // could mislead the online/offline state.
    //
    // `paused`, `detached`, and `hidden` count as genuinely backgrounded
    // for the purposes of the floating bubble.
    final backgrounded =
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden;
    final foreground = state == AppLifecycleState.resumed;

    if (!foreground && !backgrounded) return; // inactive — ignore

    if (foreground) {
      unawaited(PermissionOnboardingService.refreshLocationStatus());
      final pendingVehicle = _pendingGoOnlineVehicleAfterOverlay;
      if (pendingVehicle != null && !_isOnline) {
        unawaited(() async {
          final overlayOk = await DriverWakeService.instance.canDrawOverlays();
          if (overlayOk && mounted && !_isOnline) {
            _pendingGoOnlineVehicleAfterOverlay = null;
            await _finalizeGoOnline(pendingVehicle);
          }
        }());
      }
    }

    final nowPaused = backgrounded;
    if (nowPaused == _appPaused) return;
    setState(() => _appPaused = nowPaused);

    DriverPresenceService.instance.isOnline = _isOnline;
    DriverPresenceService.instance.setActiveTrip(_currentActiveTrip != null);

    if (nowPaused) {
      unawaited(DriverPresenceService.instance.onAppBackgrounded());
      if (_isOnline || _currentActiveTrip != null) {
        unawaited(DriverWakeService.instance.syncForegroundServiceState(
          isOnline: _isOnline,
          hasActiveTrip: _currentActiveTrip != null,
          driverUid: widget.driverId,
          activeTripId: _currentActiveTrip?.tripId,
        ));
      }
    } else if (foreground) {
      unawaited(DriverPresenceService.instance.onAppForegrounded());
      unawaited(_resolvePosition());
      if (_isOnline) {
        unawaited(DriverPresenceService.instance.onDriverOnline(
          driverId: widget.driverId,
        ));
        unawaited(DriverWakeService.instance.syncForegroundServiceState(
          isOnline: true,
          hasActiveTrip: _currentActiveTrip != null,
          driverUid: widget.driverId,
          activeTripId: _currentActiveTrip?.tripId,
        ));
        unawaited(_checkLiveLocationPermissionWhileOnline());
      }
    }
  }

  Future<void> _checkLiveLocationPermissionWhileOnline() async {
    try {
      final perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        if (kDebugMode) {
          debugPrint('DriverDashboard: Location permission was revoked while online ($perm)');
        }
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Location permission was disabled. Please re-enable location to stay online.',
            ),
            duration: Duration(seconds: 4),
          ),
        );
      }
    } catch (_) {}
  }

  /// Best-effort platform fix for the signed online payload and the
  /// incoming-offer route preview. Never throws: falls back to the seeded
  /// default when location is unavailable (denied, disabled, test env).
  /// All location permissions are governed exclusively by the Permission Dashboard;
  /// standalone prompts are completely suppressed.
  Future<void> _resolvePosition() async {
    try {
      final checks = await Future.wait([
        Geolocator.isLocationServiceEnabled(),
        Geolocator.checkPermission(),
      ]);
      final enabled = checks[0] as bool;
      final permission = checks[1] as LocationPermission;
      if (!enabled) return;
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (mounted && _hasLocationPermission) {
          setState(() => _hasLocationPermission = false);
        }
        return;
      }
      if (mounted && !_hasLocationPermission) {
        setState(() => _hasLocationPermission = true);
      }
      // Fast-path: snap immediately to last known position while high-accuracy fix resolves.
      try {
        final lastKnown = await Geolocator.getLastKnownPosition();
        if (lastKnown != null && !lastKnown.isMocked && mounted) {
          final fastPos = LatLng(lastKnown.latitude, lastKnown.longitude);
          LocationService.recordKnownPosition(fastPos);
          setState(() => _driverPosition = fastPos);
          _mapController.recenterTo(fastPos, 16.0);
        }
      } catch (_) {}

      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          timeLimit: Duration(seconds: 8),
        ),
      );
      if (!mounted || pos.isMocked) return;
      final newPos = LatLng(pos.latitude, pos.longitude);
      LocationService.recordKnownPosition(newPos);
      setState(() {
        _driverPosition = newPos;
        _hasLocationPermission = true;
      });
      // Immediately move/recenter map camera on acquired live position.
      // ignore: discarded_futures
      _mapController.recenterTo(_driverPosition, 16.0);
    } catch (_) {
      // No platform location (e.g. widget tests) or native location stack
      // unavailable — keep seeded default. Plain catch handles both
      // Exceptions and Errors (e.g. DynamicLibraryLoadError).
    }
  }

  void _recenterMap() {
    if (_currentActiveTrip != null) {
      final tbt = TurnByTurnNavigationEngine.instance;
      final snapped = tbt.snappedDriverCoord;
      final followTarget =
          snapped != null ? LatLng(snapped.lat, snapped.lng) : _driverPosition;
      final navBearing =
          (tbt.isNavigating && tbt.routeCoordinates.length >= 2)
              ? tbt.activeRouteBearing
              : _driverBearing;
      _mapController.followToBottomCenter(
        followTarget,
        zoom: 17.6,
        bearing: navBearing,
        tilt: 45.0,
      );
    } else {
      _mapController.recenterTo(_driverPosition, 16.5);
    }
    _mapInteractionController.restoreUI();
    if (mounted) {
      setState(() {
        _isFollowingUser = true;
      });
    }
  }

  void _checkAutoResumeTracking(Position pos, LatLng newPos) {
    if (_isFollowingUser) {
      if (_isMapInteracting) {
        _mapInteractionController.restoreUI();
      }
      return;
    }
    final now = DateTime.now();
    if (_lastPanTime == null) return;

    final secondsSincePan = now.difference(_lastPanTime!).inSeconds;
    // Allow driver a quiet window (at least 4s) so manual panning isn't interrupted mid-interaction
    if (secondsSincePan < 4) return;

    // Movement detection: vehicle moving (speed > 1.2 m/s ~ 4.3 km/h) or moved > 10m from pan origin
    bool isMoving = pos.speed > 1.2;
    if (!isMoving && _panOriginPosition != null) {
      final movedM = const Distance().as(
        LengthUnit.Meter,
        _panOriginPosition!,
        newPos,
      );
      if (movedM > 10.0) {
        isMoving = true;
      }
    }

    // Auto-resume tracking if movement progresses or idle timeout reaches 15s
    if (isMoving || secondsSincePan >= 15) {
      _recenterMap();
      // Ensure trip sheet stays collapsed during navigation on movement
      if (_currentActiveTrip != null && isMoving) {
        _collapseActiveTripSheet();
      }
    }
  }

  /// Smooths bearing transitions using angular interpolation across 0/360 boundary.
  static double _smoothBearing(double current, double target, {double factor = 0.4}) {
    if (current == 0.0 && target > 0.0) return target;
    double diff = (target - current + 180.0) % 360.0 - 180.0;
    if (diff < -180.0) diff += 360.0;
    return (current + diff * factor + 360.0) % 360.0;
  }

  /// Continuously follows live GPS movement during active trips and idle positioning.
  /// Detects actual vehicle movement to auto-collapse the bottom action sheet.
  void _startLivePositionTracking() {
    _livePositionSubscription?.cancel();
    try {
      _livePositionSubscription = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 8,
        ),
      ).listen(
        (pos) {
          if (!mounted) return;
          final newPos = LatLng(pos.latitude, pos.longitude);
          if (!pos.isMocked) {
            LocationService.recordKnownPosition(newPos);
          }
          final now = DateTime.now();
          double speedKmh = 0.0;
          if (pos.speed > 0) {
            speedKmh = (pos.speed * 3.6).clamp(0.0, 200.0);
          } else if (_lastGpsFixTime != null && _lastGpsPosition != null) {
            final dtSec = now.difference(_lastGpsFixTime!).inMilliseconds / 1000.0;
            if (dtSec > 0.4 && dtSec < 8.0) {
              final distM = const Distance().as(LengthUnit.Meter, _lastGpsPosition!, newPos);
              speedKmh = ((distM / dtSec) * 3.6).clamp(0.0, 200.0);
            }
          }
          _lastGpsFixTime = now;
          _lastGpsPosition = newPos;

          _mapInteractionController.onLocationUpdate(
            pos.latitude,
            pos.longitude,
            speed: pos.speed,
          );

          // Calculate driver heading / bearing:
          double resolvedBearing = _driverBearing;
          if (pos.heading > 0.0) {
            resolvedBearing = pos.heading.clamp(0.0, 360.0);
          } else if (_lastGpsPosition != null) {
            final distM = const Distance().as(LengthUnit.Meter, _lastGpsPosition!, newPos);
            if (distM >= 1.5) {
              resolvedBearing = LocationService.calculateBearing(_lastGpsPosition!, newPos);
            }
          }
          if (resolvedBearing == 0.0 && _activeRoutePoints.length >= 2) {
            resolvedBearing = LocationService.calculateBearing(newPos, _activeRoutePoints[1]);
          }

          // Smooth bearing with angular lerp to prevent jitter and stutter across 0/360
          double nextBearing = _driverBearing;
          if (resolvedBearing > 0.0 || pos.speed > 0.3) {
            nextBearing = _smoothBearing(_driverBearing, resolvedBearing);
          }

          setState(() {
            _driverPosition = newPos;
            _currentSpeedKmh = speedKmh;
            _driverBearing = nextBearing;
          });

          if (_currentActiveTrip != null &&
              TurnByTurnNavigationEngine.instance.isNavigating) {
            TurnByTurnNavigationEngine.instance.updateDriverPosition(
              driverLat: pos.latitude,
              driverLng: pos.longitude,
            );
          }

          // Persist GPS fix for zero-latency cold-start map centering.
          DriverSessionCache.instance.saveGpsFix(pos.latitude, pos.longitude);

          // Live map camera follow during active trip (forward-framed heading-up)
          // or centered when idle online. Never fights manual pan (_isFollowingUser == false).
          if (_isFollowingUser) {
            if (_currentActiveTrip != null) {
              final tbt = TurnByTurnNavigationEngine.instance;
              final snapped = tbt.snappedDriverCoord;
              final followTarget = snapped != null
                  ? LatLng(snapped.lat, snapped.lng)
                  : newPos;
              final navBearing =
                  (tbt.isNavigating && tbt.routeCoordinates.length >= 2)
                      ? tbt.activeRouteBearing
                      : nextBearing;
              _mapController.followToBottomCenter(
                followTarget,
                zoom: 17.6,
                bearing: navBearing,
                tilt: 45.0,
              );
            } else {
              _mapController.followTo(newPos);
            }
          } else {
            _checkAutoResumeTracking(pos, newPos);
          }

          // Evaluate vehicle movement to auto-collapse the bottom sheet
          _checkMovementAndAutoCollapse(pos);

          // Keep server-side driver_status/{uid}.lastFix fresh when idle online
          // (on first fix after restore/auto-online or after moving > 150m).
          if (_isOnline && _currentActiveTrip == null && !pos.isMocked) {
            unawaited(_syncIdleOnlineLocationToServer(pos));
          }
        },
        onError: (e) {
          debugPrint('DriverDashboard live position stream error: $e');
        },
      );
    } catch (e) {
      debugPrint('Could not start live position tracking: $e');
    }
  }

  Future<void> _syncIdleOnlineLocationToServer(Position pos) async {
    if (_idleLocationSyncInFlight || !_isOnline || _currentActiveTrip != null) {
      return;
    }
    final newPos = LatLng(pos.latitude, pos.longitude);
    final now = DateTime.now();
    final hasSynced = _lastServerSyncedIdlePos != null;
    final elapsedSec = _lastServerIdleSyncAt == null
        ? 999
        : now.difference(_lastServerIdleSyncAt!).inSeconds;
    final movedM = _lastServerSyncedIdlePos == null
        ? double.infinity
        : const Distance().as(LengthUnit.Meter, _lastServerSyncedIdlePos!, newPos);

    if (hasSynced && (movedM < 150.0 || elapsedSec < 30)) {
      return;
    }

    _idleLocationSyncInFlight = true;
    _lastServerSyncedIdlePos = newPos;
    _lastServerIdleSyncAt = now;
    try {
      final effectiveDriverId = widget.driverId.isNotEmpty && widget.driverId != 'current_driver'
          ? widget.driverId
          : (widget.user?.uid ?? fb.FirebaseAuth.instance.currentUser?.uid ?? widget.driverId);
      if (effectiveDriverId.isEmpty) return;
      final fix = DriverGpsFix(
        latitude: pos.latitude,
        longitude: pos.longitude,
        accuracyMeters: pos.accuracy > 0 ? pos.accuracy : 10.0,
        timestamp: now,
        isMocked: false,
      );
      final decision = await _status.requestGoOnline(
        driverId: effectiveDriverId,
        fix: fix,
        vehicleId: _activeVehicle?.id,
      );
      if (mounted && decision.granted && decision.sessionId != null) {
        _currentSessionId = decision.sessionId;
        _streaks.activeSessionId = decision.sessionId;
        unawaited(_persistOnlineSession(decision.sessionId));
      }
    } catch (e) {
      debugPrint('DriverDashboard idle GPS sync non-fatal error: $e');
    } finally {
      _idleLocationSyncInFlight = false;
    }
  }

  void _checkMovementAndAutoCollapse(Position pos) {
    final trip = _currentActiveTrip;
    if (trip == null) return;

    if (trip.tripId != _trackedTripId || trip.status != _lastTrackedStatus) {
      if (trip.status == TripStatus.inProgress &&
          _lastTrackedStatus != TripStatus.inProgress) {
        _hasAutoCollapsedForTrip = true;
        _tripStartLocation = LatLng(pos.latitude, pos.longitude);
        _collapseActiveTripSheet();
      }
      _trackedTripId = trip.tripId;
      _lastTrackedStatus = trip.status;
    }

    if (trip.status != TripStatus.inProgress || _hasAutoCollapsedForTrip) {
      return;
    }

    // Vehicle movement detection:
    // Speed threshold: speed > 1.2 m/s (~4.3 km/h, clear vehicle driving movement)
    // Distance threshold: moved > 10m from trip start location
    bool isMoving = pos.speed > 1.2;
    if (!isMoving && _tripStartLocation != null) {
      final movedM = const Distance().as(
        LengthUnit.Meter,
        _tripStartLocation!,
        LatLng(pos.latitude, pos.longitude),
      );
      if (movedM > 10.0) {
        isMoving = true;
      }
    }

    if (isMoving) {
      _hasAutoCollapsedForTrip = true;
      _collapseActiveTripSheet();
    }
  }

  static const double _sheetCollapsedSize = 0.18;
  static const double _sheetStandardSize = 0.44;

  void _collapseActiveTripSheet() {
    if (!_activeTripSheetController.isAttached) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_activeTripSheetController.isAttached) return;
        try {
          _activeTripSheetController.animateTo(
            _sheetCollapsedSize,
            duration: const Duration(milliseconds: 320),
            curve: Curves.easeOutCubic,
          );
        } catch (_) {}
      });
      return;
    }
    try {
      _activeTripSheetController.animateTo(
        _sheetCollapsedSize,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    } catch (_) {}
  }

  void _expandActiveTripSheetToStandard() {
    if (!_activeTripSheetController.isAttached) return;
    try {
      _activeTripSheetController.animateTo(
        _sheetStandardSize,
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeOutCubic,
      );
    } catch (_) {}
  }

  void _toggleActiveTripSheet() {
    if (!_activeTripSheetController.isAttached) return;
    try {
      final current = _activeTripSheetController.size;
      final target = current <= 0.22 ? _sheetStandardSize : _sheetCollapsedSize;
      _activeTripSheetController.animateTo(
        target,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
    } catch (_) {}
  }

  void _autoCollapseSheetOnActiveTrip() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _collapseActiveTripSheet();
    });
  }

  /// Calculates dynamic bottom offset for HUD buttons (like Navigate) so they
  /// stay anchored just above the top-right border of the draggable sheet.
  double _navigateButtonBottom(BuildContext context) {
    final screenH = MediaQuery.sizeOf(context).height;
    final sheetFraction = _activeTripSheetController.isAttached
        ? _activeTripSheetController.size
        : _activeSheetExtent;
    final targetBottom = screenH * sheetFraction + 12.0;
    // Top clamp ensures the button never collides with top turn banners, notch, or app bar
    final maxBottom = screenH - 120.0;
    const minBottom = 80.0;
    return targetBottom.clamp(minBottom, maxBottom);
  }

  /// Handles single-tap (daily default navigation) or long-press (picker reopen).
  void _handleNavigate(ActiveTrip active, {bool forceChooser = false}) {
    final isHeadingToPickup =
        active.status == TripStatus.driverAccepted ||
        active.status == TripStatus.driverArriving ||
        active.status == TripStatus.driverArrived;

    NavigationLauncherService.navigate(
      context: context,
      destinationLat:
          isHeadingToPickup ? active.pickupLat : active.dropoffLat,
      destinationLng:
          isHeadingToPickup ? active.pickupLng : active.dropoffLng,
      destinationAddress: isHeadingToPickup
          ? active.pickupAddress
          : active.dropoffAddress,
      isHeadingToPickup: isHeadingToPickup,
      driverPosition: _driverPosition,
      trip: active,
      forceChooser: forceChooser,
    );
  }


  /// Ensures location services are active and foreground (+ best-effort background)
  /// permissions are granted before proceeding with Go Online and before evaluating
  /// GPS accuracy.
  ///
  /// Conforms strictly to Google Play Prominent Disclosure guidelines:
  /// 1. Verifies location service (GPS hardware toggle) is enabled.
  /// 2. Verifies foreground location permission (`ACCESS_FINE_LOCATION`). If denied,
  ///    shows prominent foreground disclosure and requests permission.
  ///
  /// Background location (`locationAlways` / `ACCESS_BACKGROUND_LOCATION`) is NOT
  /// requested here: Google Play policy requires a burdensome declaration form for
  /// background location. Foreground-only GPS (`whileInUse`) is sufficient — the OS
  /// delivers fixes whenever the driver has the app open or in the overlay bubble,
  /// and the app refreshes the GPS stream on `AppLifecycleState.resumed`.
  /// 4. Logs diagnostic details in debug mode.
  Future<bool> _ensureLocationPermissionsAndServices({
    bool promptSettingsIfDenied = true,
  }) async {
    // In widget-test environments, real location services and Android OS
    // permission dialogs are not available. Pass through to allow test coverage
    // of fleet/profile verification and UI flows.
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return true;
    }

    try {
      // 1. Check if device location service (GPS) is turned on.
      // Wrap in its own try-catch: on test/CI platforms the Geolocator plugin
      // is not available and throws MissingPluginException.  Treat any
      // platform-channel error as "service available" so the downstream
      // vehicle-verification guard is not silently bypassed.
      bool serviceEnabled;
      try {
        serviceEnabled = await Geolocator.isLocationServiceEnabled();
      } catch (_) {
        serviceEnabled = true; // plugin unavailable — let server enforce
      }
      if (kDebugMode) {
        debugPrint('DriverDashboard: Location service enabled check: $serviceEnabled');
      }
      if (!serviceEnabled) {
        if (!mounted) return false;
        final openSettings = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.location_off_rounded, color: Colors.orange),
                SizedBox(width: 8),
                Text('Location Services Disabled'),
              ],
            ),
            content: const Text(
              'Location services (GPS) are turned off on your device. Please turn on Location in system settings to go online.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Turn On Location'),
              ),
            ],
          ),
        );
        if (openSettings == true) {
          await Geolocator.openLocationSettings();
        }
        return false;
      }

      // 2. Check foreground location permission.
      // Wrap in its own try-catch for test/CI parity where the plugin
      // platform-channel may not be registered.
      LocationPermission permission;
      try {
        permission = await Geolocator.checkPermission();
      } catch (_) {
        permission = LocationPermission.whileInUse; // plugin unavailable — treat as granted
      }
      if (kDebugMode) {
        debugPrint('DriverDashboard: Live foreground location permission: $permission');
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (!mounted) return false;
        final resolvedUser = widget.user ??
            AppUser(
              uid: widget.driverId,
              email: '',
              fullName: 'SeSe Driver',
              phoneNumber: '',
              role: UserRole.driver,
              createdAt: DateTime.now(),
            );
        await PermissionOnboardingScreen.showAsModal(
          context,
          user: resolvedUser,
          role: UserRole.driver,
        );
        if (!mounted) return false;
        permission = await Geolocator.checkPermission();
        if (permission == LocationPermission.always ||
            permission == LocationPermission.whileInUse) {
          PermissionOnboardingService.locationGrantedNotifier.value = true;
          if (!_hasLocationPermission) {
            setState(() => _hasLocationPermission = true);
          }
          unawaited(_resolvePosition());
          _startLivePositionTracking();
        }
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (mounted) {
          final resolvedUser = widget.user ??
              AppUser(
                uid: widget.driverId,
                email: '',
                fullName: 'SeSe Driver',
                phoneNumber: '',
                role: UserRole.driver,
                createdAt: DateTime.now(),
              );
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: const Text('Location permission is required to go online.'),
              action: SnackBarAction(
                label: 'Enable',
                onPressed: () {
                  unawaited(
                    PermissionOnboardingScreen.showAsModal(
                      context,
                      user: resolvedUser,
                      role: UserRole.driver,
                    ).then((granted) {
                      if (granted && mounted) {
                        unawaited(_resolvePosition());
                        _startLivePositionTracking();
                      }
                    }),
                  );
                },
              ),
            ),
          );
        }
        return false;
      }

      // Location permission is granted (whileInUse or always). Background location
      // (locationAlways / ACCESS_BACKGROUND_LOCATION) is intentionally not requested:
      // Google Play policy requires a declaration form for background location that
      // is not applicable to this use case. Foreground GPS is sufficient — the OS
      // delivers fixes whenever the app is active and the overlay bubble keeps it
      // in the foreground during active trips.

      if (kDebugMode) {
        debugPrint(
          'DriverDashboard: Location permission check completed successfully (perm: $permission)',
        );
      }
      return true;
    } catch (e) {
      debugPrint('DriverDashboard: _ensureLocationPermissionsAndServices error: $e');
      return true; // Let downstream handle gracefully in tests
    }
  }

  /// Collects the signed GPS fix for the zero-trust online handshake.
  /// Falls back to the last known position with unknown accuracy so the
  /// server — never the client — decides.
  Future<DriverGpsFix> _collectGpsFix() async {
    // In widget-test environments, avoid spawning Geolocator's 10-second timer
    // which remains pending after test tear-down.
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return DriverGpsFix(
        latitude: _driverPosition.latitude,
        longitude: _driverPosition.longitude,
        accuracyMeters: 5.0,
        timestamp: DateTime.now(),
        isMocked: false,
      );
    }

    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 10),
        ),
      );
      if (kDebugMode) {
        debugPrint(
          'DriverDashboard: Acquired GPS fix: lat=${pos.latitude}, lng=${pos.longitude}, '
          'accuracy=${pos.accuracy}m, isMocked=${pos.isMocked}',
        );
      }
      return DriverGpsFix(
        latitude: pos.latitude,
        longitude: pos.longitude,
        accuracyMeters: pos.accuracy,
        timestamp: DateTime.now(),
        isMocked: pos.isMocked,
      );
    } catch (e) {
      if (kDebugMode) {
        debugPrint(
          'DriverDashboard: getCurrentPosition error: $e. Checking lastKnownPosition...',
        );
      }
      try {
        final lastPos = await Geolocator.getLastKnownPosition();
        if (lastPos != null) {
          if (kDebugMode) {
            debugPrint(
              'DriverDashboard: Using lastKnownPosition: accuracy=${lastPos.accuracy}m',
            );
          }
          return DriverGpsFix(
            latitude: lastPos.latitude,
            longitude: lastPos.longitude,
            accuracyMeters: lastPos.accuracy,
            timestamp: DateTime.now(),
            isMocked: lastPos.isMocked,
          );
        }
      } catch (_) {}

      if (kDebugMode) {
        debugPrint('DriverDashboard: No valid GPS position acquired, fallback to 9999m');
      }
      return DriverGpsFix(
        latitude: _driverPosition.latitude,
        longitude: _driverPosition.longitude,
        accuracyMeters: 9999,
        timestamp: DateTime.now(),
      );
    }
  }

  Future<void> _loadFleet({bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    try {
      final vehicles =
          await widget.fleetService.getDriverFleet(widget.driverId);
      if (!mounted) return;
      setState(() {
        _fleet = vehicles;
        if (!silent) _loading = false;
        // If there's an active selected vehicle that is verified, keep it ready
        try {
          _activeVehicle =
              vehicles.firstWhere((v) => v.isActiveSelected && v.isApproved);
        } catch (_) {
          _activeVehicle = null;
        }
      });
    } catch (_) {
      // Fleet fetch must never wedge the home tab on a spinner: show the
      // dashboard with an empty fleet instead.
      if (!mounted) return;
      setState(() {
        if (!silent) _loading = false;
        _fleet = [];
        _activeVehicle = null;
      });
    }
  }

  /// One-tap go-online: no confirmation prompt. The strict verification
  /// guard (approved vehicle + live camera shield) and the server grant
  /// still apply — only the "Are you ready?" sheet is skipped.

  /// Server-gated offline transition. The UI flips to offline ONLY on
  /// backend confirmation (which also refuses while a trip is mid-ride).
  Future<void> _goOffline() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final decision =
          await _status.requestGoOffline(driverId: widget.driverId);
      if (!mounted) return;
      if (decision.granted) {
        setState(() {
          _isOnline = false;
          _currentSessionId = null;
          _streaks.activeSessionId = null;
          _sessionOverriddenOnOtherDevice = false;
        });
        // Audio feedback: offline double-tone.
        // ignore: discarded_futures
        AppSoundService.instance.playOfflineSound();
        // ignore: discarded_futures
        PushNotificationService.cancelOnlineAlert();
        // ignore: discarded_futures
        DriverPresenceService.instance.onDriverOffline();
    // ignore: discarded_futures
    DriverWakeService.instance.syncForegroundServiceState(
      isOnline: false,
      hasActiveTrip: _currentActiveTrip != null,
      driverUid: widget.driverId,
      activeTripId: _currentActiveTrip?.tripId,
    );
        // ignore: discarded_futures
        PushNotificationService.unsubscribe('driver_${widget.driverId}');
        unawaited(_persistOnlineSession(null));
        _dismissAndClearOfferState();
        // Clear fast-hydration cache so a subsequent cold start does not
        // mistakenly treat the driver as online and bypass the splash.
        DriverSessionCache.instance.saveSessionState(
          isOnline: false,
          driverUid: widget.driverId,
          sessionId: '',
          activeTripId: '',
        );
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('You are now OFFLINE.')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              decision.message.isEmpty
                  ? 'Cannot go offline right now.'
                  : decision.message,
            ),
          ),
        );
      }
    } on DriverStatusException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message)),
      );
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _showGoOfflineConfirmation() async {
    final confirm = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.85,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Go Offline?',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                Text(
                  _activeVehicle == null
                      ? "You won't receive trip requests or earn bonuses while offline."
                      : 'Online with ${_activeVehicle!.displayTitle}.\n'
                          "You won't receive trip requests or earn bonuses while offline.",
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.redAccent,
                    minimumSize: const Size(double.infinity, 50),
                  ),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text(
                    'Go Offline',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
                const SizedBox(height: 10),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(double.infinity, 50),
                  ),
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Stay Online and Keep Earning'),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );
    if (confirm == true && mounted) _goOffline();
  }

  void _goOnlineNow() async {
    if (_syncing) return;

    // 1. Live location services and permission check FIRST
    final locationOk = await _ensureLocationPermissionsAndServices();
    if (!locationOk || !mounted) return;

    // 2. Going Online is ALWAYS allowed for roadside/unverified/grace/pending/rejected
    //    drivers — enforcement happens strictly at Accept Order server-side.
    final profileCheck = await _checkProfileVerified();
    if (!mounted) return;
    final isVerifiedProfile = profileCheck?.isVerified ?? false;
    if (profileCheck != null && !isVerifiedProfile) {
      showUnverifiedOnlineNotice(context);
    }

    // Document expiry guard — only blocks verified drivers with hard-expired docs.
    if (isVerifiedProfile) {
      final expiredDoc = await _checkDocExpiry();
      if (!mounted) return;
      if (expiredDoc != null) {
        showDialog(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Row(
              children: [
                Icon(Icons.pause_circle_filled, color: Colors.red),
                SizedBox(width: 8),
                Expanded(child: Text('Orders Paused — Document Expired')),
              ],
            ),
            content: Text(
              'Your $expiredDoc has expired, so receiving new orders is paused. '
              'Upload a replacement document with a new expiry date to resume going online.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Dismiss'),
              ),
              FilledButton.icon(
                icon: const Icon(Icons.upload_file),
                label: const Text('Upload Replacement'),
                onPressed: () async {
                  Navigator.pop(ctx);
                  final docSnap = await FirebaseFirestore.instance
                      .collection('drivers')
                      .doc(widget.driverId)
                      .get();
                  final fleetSnap = await FirebaseFirestore.instance
                      .collection('drivers')
                      .doc(widget.driverId)
                      .collection('vehicles')
                      .limit(20)
                      .get();
                  if (!mounted) return;
                  final summary = DocumentComplianceSummary.evaluate(
                    driverData: docSnap.data() ?? const <String, dynamic>{},
                    vehicles: fleetSnap.docs
                        .map((d) => VehicleModel.fromMap(d.data(), id: d.id))
                        .toList(),
                  );
                  await showDocumentComplianceSheet(
                    context,
                    driverId: widget.driverId,
                    summary: summary,
                  );
                },
              ),
            ],
          ),
        );
        return;
      }
    }

    _goOnlineWithVerifiedProfile(allowUnverifiedVehicles: !isVerifiedProfile);
  }

  /// Reads the hub profile flag. Returns null when the read itself is
  /// unavailable (offline / uninitialized) so the caller falls through to
  /// the vehicle guard; the server handshake enforces authoritatively.
  Future<_ProfileVerificationCheck?> _checkProfileVerified() async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('drivers')
          .doc(widget.driverId)
          .get();
      if (!doc.exists) return null;
      final data = doc.data();
      final status = (data?[DriverVerification.fieldStatus] ?? '')
          .toString()
          .toLowerCase();
      final isVerified =
          data?[DriverVerification.fieldProfileVerified] == true ||
              status == DriverVerification.verified ||
              status == DriverVerification.approved;
      final isRejected = status == DriverVerification.rejected ||
          status == DriverVerification.rejectedAwaitingApproval;
      final reason = (data?[DriverVerification.fieldRejectionReason] ??
              data?[DriverVerification.fieldProfileRejectionReason] ??
              '')
          .toString();
      return _ProfileVerificationCheck(
        isVerified: isVerified,
        isRejected: isRejected,
        rejectionReason: reason,
      );
    } catch (_) {
      return null;
    }
  }

  /// Checks whether any mandatory document (license, inspection, insurance)
  /// is expired. Returns the document label if expired, null otherwise.
  ///
  /// A null field (not yet entered) is treated as *not* expired so a
  /// first-time driver is not wrongly blocked. The Cloud Functions
  /// `goOnline` handshake is the authoritative enforcement point; this
  /// provides the client-side UI signal only.
  Future<String?> _checkDocExpiry() async {
    try {
      final docSnap = await FirebaseFirestore.instance
          .collection('drivers')
          .doc(widget.driverId)
          .get();
      if (!docSnap.exists) return null;
      final fleetSnap = await FirebaseFirestore.instance
          .collection('drivers')
          .doc(widget.driverId)
          .collection('vehicles')
          .limit(20)
          .get();
      final vehicles = fleetSnap.docs
          .map((d) => VehicleModel.fromMap(d.data(), id: d.id))
          .toList(growable: false);
      final summary = DocumentComplianceSummary.evaluate(
        driverData: docSnap.data() ?? const <String, dynamic>{},
        vehicles: vehicles,
      );
      if (!summary.isOrderReceivingPaused || summary.expiredItems.isEmpty) {
        return null;
      }
      return summary.expiredItems.first.label;
    } catch (_) {
      // Offline or unavailable — allow through; server is authoritative.
      return null;
    }
  }

  void _goOnlineWithVerifiedProfile({bool allowUnverifiedVehicles = false}) async {
    // Risk-based instant face check (device switch, inactivity, unusual zone,
    // high unpaid balance, delivery delay) — respects Hub cooldownHours.
    final faceOk = await QuickFaceCheckScreen.checkAndPromptIfNeeded(
      context,
      driverId: widget.user?.uid ?? '',
      latitude: _lastGpsPosition?.latitude,
      longitude: _lastGpsPosition?.longitude,
    );
    if (!faceOk || !mounted) return;

    // Refresh the fleet right before the guard: the cached list is from
    // screen load, but hub approval may have landed after that — a stale
    // cache would wrongly block a verified driver here while the server
    // (and Fleet screen) already see the APPROVED vehicle.
    if (mounted) setState(() => _syncing = true);
    await _loadFleet(silent: true);
    if (!mounted) return;
    setState(() => _syncing = false);
    // For roadside/unverified/grace drivers, any registered vehicle can go online;
    // verified drivers select from their approved vehicles.
    final verifiedVehicles = allowUnverifiedVehicles
        ? _fleet.where((v) => !v.isDeletionRequested).toList()
        : _fleet.where((v) => v.isApproved).toList();

    if (verifiedVehicles.isEmpty) {
      final anyRejected = _fleet.any((v) => v.isRejected);
      final rejectedVehicle =
          anyRejected ? _fleet.firstWhere((v) => v.isRejected) : null;
      final reason = rejectedVehicle?.rejectionReason;

      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Row(
            children: [
              Icon(
                anyRejected ? Icons.error_outline : Icons.car_repair,
                color: anyRejected ? Colors.red : Colors.orange,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(anyRejected
                    ? 'Vehicle Rejected'
                    : 'Account Verification Required'),
              ),
            ],
          ),
          content: Text(
            anyRejected
                ? (reason != null && reason.isNotEmpty
                    ? 'Your vehicle "${rejectedVehicle!.displayTitle}" was rejected: "$reason".\n\nPlease update your vehicle documents in Fleet & Vehicles and resubmit.'
                    : 'Your vehicle "${rejectedVehicle!.displayTitle}" was rejected. Please review feedback in Fleet & Vehicles, make corrections, and resubmit.')
                : 'Register and verify your vehicle to go online and receive orders.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                _openFleetManagement();
              },
              child: const Text('Fleet & Vehicles'),
            ),
          ],
        ),
      );
      return;
    }

    // Trigger Pre-Online Selection & One-Time Live Camera Snapshot.
    //
    // Snapshot requirement is driven by the `require_multi_vehicle_snapshot`
    // Remote Config flag so support can relax the live plate check without an
    // app release:
    // - Exactly one approved vehicle: auto-selected, snapshot skipped, driver
    //   goes online in one tap regardless of the flag.
    // - Two or more approved vehicles + flag true: the driver picks the session
    //   vehicle inside the shield modal and passes the live plate snapshot.
    // - Two or more approved vehicles + flag false: the snapshot is skipped but
    //   the session vehicle is still chosen explicitly, so dispatch always
    //   resolves to an unambiguous vehicle.
    // The UI goes ONLINE only after the server grants the signed request
    // (see _finalizeGoOnline) — never on client assertion.
    if (verifiedVehicles.length == 1) {
      await _goOnlineWithSessionVehicle(verifiedVehicles.first);
      return;
    }

    if (RemoteConfigService.requireMultiVehicleSnapshot) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => OnlineVerificationShieldModal(
          verifiedVehicles: verifiedVehicles,
          fleetService: widget.fleetService,
          driverId: widget.driverId,
          onVerificationPassed: (selectedVehicle) {
            _finalizeGoOnline(selectedVehicle);
          },
        ),
      );
      return;
    }

    final picked = await _pickSessionVehicle(verifiedVehicles);
    if (picked == null || !mounted) return;
    await _goOnlineWithSessionVehicle(picked);
  }

  /// Snapshot-free entry point: persists the chosen session vehicle, then
  /// requests the online grant.
  ///
  /// The persistence is required because `submitLiveVerification` — which lives
  /// inside the shield modal — is what normally sets `isActiveSelected`. Without
  /// it, bypassing the modal would leave no record of which vehicle the driver
  /// is working, so a later launch could not restore the session.
  Future<void> _goOnlineWithSessionVehicle(VehicleModel vehicle) async {
    try {
      await widget.fleetService.setActiveSelectedVehicle(
        driverId: widget.driverId,
        vehicleId: vehicle.id,
      );
    } catch (e) {
      // Non-fatal: going online must not be blocked by an advisory write.
      debugPrint('DriverDashboard: could not persist session vehicle ($e)');
    }
    if (!mounted) return;
    await _finalizeGoOnline(vehicle);
  }

  /// Lightweight session-vehicle chooser requiring manual plate number confirmation.
  /// Returns null when the driver cancels or fails verification.
  Future<VehicleModel?> _pickSessionVehicle(List<VehicleModel> vehicles) {
    return showModalBottomSheet<VehicleModel>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _SessionVehiclePickerSheet(vehicles: vehicles),
    );
  }

  /// Zero-trust online grant: fires the authenticated `goOnline()` request
  /// (Bearer ID token + signed GPS fix) and transitions the UI to ONLINE
  /// only on success response.
  Future<void> _finalizeGoOnline(VehicleModel selectedVehicle) async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final locationOk = await _ensureLocationPermissionsAndServices(
        promptSettingsIfDenied: false,
      );
      if (!locationOk) {
        if (mounted) setState(() => _syncing = false);
        return;
      }

      if (DriverPresenceService.instance.isAndroidOverlaySupported) {
        final overlayOk = await DriverWakeService.instance.canDrawOverlays();
        if (!overlayOk) {
          if (mounted) setState(() => _syncing = false);
          _pendingGoOnlineVehicleAfterOverlay = selectedVehicle;
          if (!mounted) return;
          final resolvedUser = widget.user ??
              AppUser(
                uid: widget.driverId,
                email: '',
                fullName: 'SeSe Driver',
                phoneNumber: '',
                role: UserRole.driver,
                createdAt: DateTime.now(),
              );
          await PermissionOnboardingScreen.showAsModal(
            context,
            user: resolvedUser,
            role: UserRole.driver,
          );
          final rechecked = await DriverWakeService.instance.canDrawOverlays();
          if (!rechecked) {
            return;
          }
          _pendingGoOnlineVehicleAfterOverlay = null;
          if (mounted) setState(() => _syncing = true);
        }
      }

      final fix = await _collectGpsFix();
      final effectiveDriverId = widget.driverId.isNotEmpty && widget.driverId != 'current_driver'
          ? widget.driverId
          : (widget.user?.uid ?? fb.FirebaseAuth.instance.currentUser?.uid ?? widget.driverId);
      final decision = await _status.requestGoOnline(
        driverId: effectiveDriverId,
        fix: fix,
        vehicleId: selectedVehicle.id,
      );
      if (!mounted) return;
      if (decision.granted) {
        setState(() {
          _activeVehicle = selectedVehicle;
          _isOnline = true;
          _sessionOverriddenOnOtherDevice = false;
          _currentSessionId = decision.sessionId;
          _streaks.activeSessionId = decision.sessionId;
        });
        unawaited(_persistOnlineSession(decision.sessionId));
        // Persist session into DriverSessionCache for instant cold-start hydration.
        // This is the authoritative write path: executed only after the server
        // grants go-online, so the cache always reflects a verified online state.
        DriverSessionCache.instance.saveSessionState(
          isOnline: true,
          driverUid: effectiveDriverId,
          sessionId: decision.sessionId ?? '',
          activeTripId: _currentActiveTrip?.tripId ?? '',
        );
        // Audio feedback: online chime.
        // ignore: discarded_futures
        AppSoundService.instance.playOnlineSound();
        // Sticky foreground signal + driver-topic push subscription.
        // ignore: discarded_futures
        MediaPermissionService.ensureBackgroundLocation();
        // ignore: discarded_futures
        PushNotificationService.showOngoingOnlineAlert();
        // ignore: discarded_futures
        DriverPresenceService.instance.onDriverOnline(driverId: widget.driverId);
        // ignore: discarded_futures
        DriverWakeService.instance.syncForegroundServiceState(
          isOnline: true,
          hasActiveTrip: _currentActiveTrip != null,
          driverUid: effectiveDriverId,
          activeTripId: _currentActiveTrip?.tripId,
        );
        // ignore: discarded_futures
        DriverWakeService.instance.checkAndPromptGoOnlineReadiness(context);
        // ignore: discarded_futures
        PushNotificationService.subscribe('driver_${widget.driverId}');

        // First-time explicit disclosure for quick-return bubble (Android-only)
        if (DriverPresenceService.instance.isAndroidOverlaySupported) {
          unawaited(() async {
            final shouldDisclose = await DriverOverlayDisclosureDialog.shouldShowDisclosure();
            if (shouldDisclose && mounted) {
              final granted = await DriverPresenceService.instance.hasOverlayPermission();
              if (!granted && mounted) {
                await DriverPresenceService.instance.requestOverlayPermissionWithDisclosure(context);
              }
            }
          }());
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              decision.message.isEmpty
                  ? 'Unable to go online right now. Please try again.'
                  : decision.message,
            ),
          ),
        );
      }
    } on DriverStatusException catch (e) {
      if (!mounted) return;
      final rawMsg = e.message.trim();
      final isUnauth = e.code == 'unauthenticated' ||
          rawMsg.toLowerCase() == 'unauthenticated' ||
          rawMsg.toLowerCase().contains('unauthenticated');
      bool isSignedOut = false;
      try {
        isSignedOut = fb.FirebaseAuth.instance.currentUser == null;
      } catch (_) {}
      final userMsg = (isUnauth && isSignedOut)
          ? 'Session expired. Please sign in again to go online.'
          : (rawMsg.isNotEmpty ? rawMsg : 'Unable to go online. Please try again.');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(userMsg)),
      );
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  void _openFleetManagement() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DriverFleetScreen(
          fleetService: widget.fleetService,
          driverId: widget.driverId,
          isOnline: _isOnline,
          config: widget.config,
        ),
      ),
    );
    _loadFleet();
  }

  // ── Module 4: Driver Resting Break ──────────────────────────────────────────

  /// Displays the break-options bottom sheet and starts a countdown when the
  /// driver picks a duration. Duration values come from [RemoteKeysConfig] so
  /// hub admins can tune them without an app release.
  ///
  /// If the break feature is globally disabled via [RemoteKeysConfig.driverBreakEnabled]
  /// the sheet is skipped — the tap is treated as a no-op.
  ///
  /// If the driver is already on break, tapping the slider cancels the break
  /// immediately (sets Firestore `isOnBreak = false` and resets the timer).
  Future<void> _showBreakOptions() async {
    // Cancel an active break on tap while on break.
    if (_isOnBreak) {
      _endBreak();
      return;
    }

    // Fetch remote config for break durations.
    RemoteKeysConfig remoteKeys;
    try {
      remoteKeys = await RemoteKeysService().fetchRemoteKeys();
    } catch (_) {
      remoteKeys = const RemoteKeysConfig();
    }

    if (!remoteKeys.driverBreakEnabled) return; // feature flag off
    if (!mounted) return;

    final option1 = remoteKeys.driverBreakOption1Minutes;
    final option2 = remoteKeys.driverBreakOption2Minutes;

    final chosen = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.85,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    margin: const EdgeInsets.only(bottom: 16),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade400,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    alignment: Alignment.center,
                  ),
                ),
                const Text(
                  'Take a Break',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                const Text(
                  'How long do you need? Quick-Order pool stays open during your break.',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: Colors.grey),
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  key: const Key('break_option_1'),
                  icon: const Icon(Icons.coffee_outlined),
                  label: Text('$option1-Minute Break'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(double.infinity, 52),
                    backgroundColor: AppColors.seseGold,
                    foregroundColor: Colors.black,
                  ),
                  onPressed: () => Navigator.pop(ctx, option1),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  key: const Key('break_option_2'),
                  icon: const Icon(Icons.hotel_outlined),
                  label: Text('$option2-Minute Break (${option2 == 60 ? '1 Hour' : '$option2 min'})'),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(double.infinity, 52),
                    backgroundColor: AppColors.seseGold,
                    foregroundColor: Colors.black,
                  ),
                  onPressed: () => Navigator.pop(ctx, option2),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: () => Navigator.pop(ctx),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(double.infinity, 48),
                  ),
                  child: const Text('Stay Online'),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        ),
      ),
    );

    if (chosen == null || !mounted) return;
    _startBreak(chosen * 60);
  }

  /// Starts a break countdown of [durationSeconds]. Updates Firestore
  /// `drivers/{uid}.isOnBreak = true` best-effort (non-blocking).
  void _startBreak(int durationSeconds) {
    _breakTimer?.cancel();
    setState(() {
      _isOnBreak = true;
      _breakRemainingSeconds = durationSeconds;
    });
    // Best-effort Firestore write — never blocks the UI or throws.
    FirebaseFirestore.instance
        .collection('drivers')
        .doc(widget.driverId)
        .set({'isOnBreak': true}, SetOptions(merge: true))
        .catchError((_) {});

    _breakTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      setState(() {
        _breakRemainingSeconds--;
      });
      if (_breakRemainingSeconds <= 0) {
        t.cancel();
        _endBreak();
      }
    });
  }

  /// Ends the current break: resets state, cancels the timer, and updates
  /// Firestore `drivers/{uid}.isOnBreak = false`.
  void _endBreak() {
    _breakTimer?.cancel();
    _breakTimer = null;
    setState(() {
      _isOnBreak = false;
      _breakRemainingSeconds = 0;
    });
    FirebaseFirestore.instance
        .collection('drivers')
        .doc(widget.driverId)
        .set({'isOnBreak': false}, SetOptions(merge: true))
        .catchError((_) {});
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Break ended — you are back online.')),
      );
    }
  }

  /// Returns the compact timer label shown inside the [SlideToOffline] thumb
  /// during an active break. Shows minutes when > 60s remaining, seconds
  /// otherwise (so the driver can see the final countdown precisely).
  String? _breakThumbText() {
    if (!_isOnBreak) return null;
    if (_breakRemainingSeconds > 60) {
      return '${(_breakRemainingSeconds / 60).ceil()}m';
    }
    return '${_breakRemainingSeconds}s';
  }

  @override
  Widget build(BuildContext context) {
    // Scaffold color comes from AppTheme (light/dark variants) — never a
    // hardcoded hex, so the screen can never diverge from brightness.
    if (_loading) {
      return Scaffold(
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        body: const SeseProfileSkeleton(),
      );
    }

    // Full-screen map canvas base adapting to system theme.
    // System back navigation and backgrounding/exit gates are managed by DriverHomeShell.
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: SizedBox.expand(child: _buildMapStack()),
    );
  }

  /// Home map stack: tile canvas + floating pill, badge, radar, and cards.
  ///
  /// Layout contract —
  /// - map fills the screen, camera on the driver, marker on the driver;
  /// - top floats the GO ONLINE pill / slide control, then the pool badge
  ///   (online only), then the verification banner;
  /// - center shows the radar overlay while online with no live trip and an
  ///   empty pool (the pulsing badge already draws the eye otherwise);
  /// - bottom shows the live-trip card when a trip is active, else the
  ///   order pool badge while online, else nothing (offline is just the map —
  ///   there is deliberately no earnings/status overlay card). Tier 1/2
  ///   [_PingListener], never inline — the inline [OrderFeed] list is
  ///   superseded by the pool sheet and is no longer mounted here.
  Widget _buildMapStack() {
    return StreamBuilder<ActiveTrip?>(
      stream: _activeTripStream,
      builder: (context, tripSnap) {
        final active = tripSnap.data;
        _currentActiveTrip = active;
        // Keep fast-hydration cache in sync so a cold-start can display the
        // active trip card before the first Firestore event arrives.
        DriverSessionCache.instance.saveActiveTripJson(
          active == null
              ? null
              : <String, dynamic>{
                  'tripId': active.tripId,
                  'status': active.status.name,
                  'pickupAddress': active.pickupAddress,
                  'dropoffAddress': active.dropoffAddress,
                  'fareFormatted': active.fareFormatted,
                },
        );
        DriverSessionCache.instance.saveSessionState(
          isOnline: _isOnline,
          driverUid: widget.driverId,
          sessionId: _currentSessionId ?? '',
          activeTripId: active?.tripId ?? '',
        );
        if (active != null) {
          _lastActiveTripForRating = active;
          if (active.status == TripStatus.completed) {
            _checkAndShowPostTripRating(active);
          } else if (active.status == TripStatus.cancelledWaitingCashSettlement) {
            if (_activeRoutePoints.isNotEmpty) {
              _activeRoutePoints = [];
            }
          } else {
            _fetchActiveTripRoute(active);
          }
          if (active.tripId != _trackedTripId || active.status != _lastTrackedStatus) {
            final isNewTrip = active.tripId != _trackedTripId;
            final isJustStarted = active.status == TripStatus.inProgress &&
                _lastTrackedStatus != TripStatus.inProgress;

            final isNav = active.status == TripStatus.inProgress ||
                active.status == TripStatus.driverAccepted ||
                active.status == TripStatus.driverArriving;

            _trackedTripId = active.tripId;
            _lastTrackedStatus = active.status;

            // Keep Android foreground location service synchronized with the
            // live activeTripId across accepted -> arrived -> in_progress so
            // background navigation (Google Maps / Waze) continues publishing GPS.
            unawaited(
              DriverWakeService.instance.syncForegroundServiceState(
                isOnline: _isOnline,
                hasActiveTrip: active.status != TripStatus.completed &&
                    active.status != TripStatus.cancelled &&
                    active.status != TripStatus.cancelledWaitingCashSettlement,
                driverUid: widget.driverId,
                activeTripId: active.tripId,
              ),
            );

            if (isNewTrip || isJustStarted || isNav) {
              _hasAutoCollapsedForTrip = true;
              _tripStartLocation = _driverPosition;
              final shouldRecenter = isNav && _driverPosition.latitude != 0.0;
              if (shouldRecenter) {
                _isFollowingUser = true;
              }
              final targetPos = _driverPosition;
              // Run sheet collapse, map recenter, and modal dismissal safely after
              // build completes so setState()/controller calls never fire mid-build.
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                _autoCollapseSheetOnActiveTrip();
                if (shouldRecenter) {
                  try {
                    _mapController.recenterTo(targetPos, 16.5);
                  } catch (e) {
                    debugPrint('DriverDashboardScreen: recenterTo error: $e');
                  }
                }
                if (Navigator.of(context).canPop()) {
                  try {
                    Navigator.of(context).popUntil((route) => route.isFirst);
                  } catch (e) {
                    debugPrint('DriverDashboardScreen: popUntil error: $e');
                  }
                }
              });
            } else if (active.status == TripStatus.cancelledWaitingCashSettlement) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _expandActiveTripSheetToStandard();
              });
            }
          }
        } else {
          if (_lastActiveTripForRating != null) {
            final tripToRate = _lastActiveTripForRating!;
            _lastActiveTripForRating = null;
            if (tripToRate.status == TripStatus.completed) {
              _checkAndShowPostTripRating(tripToRate);
            }
          }
          if (_activeRoutePoints.isNotEmpty) {
            _activeRoutePoints = [];
          }
          if (TurnByTurnNavigationEngine.instance.isNavigating) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              TurnByTurnNavigationEngine.instance.reset();
            });
          }
        }
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final double screenH = MediaQuery.sizeOf(context).height;
        final double mapBottomInset = active != null
            ? (screenH * _activeSheetExtent).clamp(0.0, screenH * 0.70)
            : 0.0;
        return Stack(
          fit: StackFit.expand,
          children: [
            // 0. Flexible map canvas — dynamically withdraws upward above the
            // active trip bottom sheet so the Point A → Point B route never
            // hides underneath the sheet.
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              bottom: mapBottomInset,
              child: Listener(
                onPointerDown: (_) => _handleMapGestureStarted(),
                onPointerMove: (_) => _handleMapGestureStarted(),
                onPointerUp: (_) =>
                    _mapInteractionController.notifyInteractionEnded(),
                onPointerCancel: (_) =>
                    _mapInteractionController.notifyInteractionEnded(),
                child: _buildMapBase(active),
              ),
            ),
            // Zero-size listeners: incoming-offer page + grand-award
            // celebration modal (dialogs driven by Firestore streams).
            Positioned(
              top: 0,
              left: 0,
              width: 0,
              height: 0,
              child: _PingListener(
                service: _streaks,
                driverId: widget.driverId,
                currencySymbol: _currencySymbol,
                driverPosition: _driverPosition,
                isAppPaused: () => _appPaused,
                isOnBreak: () => _isOnBreak,
                isOnline: () => _isOnline,
                user: widget.user,
              ),
            ),
            // Live Order Pool watcher: auto-opens Order Pool sheet on any new
            // unseen order ID while online on Home with no active trip.
            Positioned(
              top: 0,
              left: 0,
              width: 0,
              height: 0,
              child: _PoolArrivalChime(
                streakService: _streaks,
                driverPosition: _driverPosition,
                driverId: widget.driverId,
                activeVehicleCategory: _activeVehicle?.category.name,
                enabled: _isOnline && active == null && widget.isHomeTabActive,
                onVisibleOrderIdsChanged: (ids) => _handlePoolOrdersUpdated(
                  ids,
                  hasActiveTrip: active != null,
                ),
              ),
            ),
            // Top Header Overlay (Wallet, Status Bar, Bell, Banners)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: AnimatedSlide(
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeInOut,
                offset: _isMapInteracting ? const Offset(0, -0.3) : Offset.zero,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 250),
                  opacity: _isMapInteracting ? 0.0 : 1.0,
                  child: IgnorePointer(
                    ignoring: _isMapInteracting,
                    child: SafeArea(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (_sessionOverriddenOnOtherDevice) ...[
                            _buildSessionTerminatedBanner(),
                          ],
                          const SizedBox(height: 8),
                          if (active != null &&
                              active.status ==
                                  TripStatus.cancelledWaitingCashSettlement) ...[
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 16),
                              child: _buildCashSettlementBanner(active),
                            ),
                          ] else if (active != null &&
                              active.status != TripStatus.completed &&
                              active.status != TripStatus.cancelled) ...[
                            const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 14),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  TurnByTurnBanner(),
                                  SizedBox(height: 8),
                                  NavigationSpeakerToggleButton(),
                                ],
                              ),
                            ),
                          ] else if (active == null) ...[
                            Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 12),
                              child: _buildOnlineHeader(),
                            ),
                            DriverReadinessBannerAndFlow(
                              driverId: widget.driverId.isNotEmpty &&
                                      widget.driverId != 'current_driver'
                                  ? widget.driverId
                                  : (widget.user?.uid ??
                                      fb.FirebaseAuth.instance.currentUser?.uid ??
                                      widget.driverId),
                              isOnline: _isOnline,
                              isHomeTabActive: widget.isHomeTabActive,
                              hasActiveTrip: active != null,
                              currentPosition: _lastGpsPosition ?? _driverPosition,
                              onOpenWallet: () async {
                                final effectiveUser = widget.user ??
                                    AppUser(
                                      uid: widget.driverId,
                                      fullName: 'Driver',
                                      email: '',
                                      phoneNumber: '',
                                      role: UserRole.driver,
                                      createdAt: DateTime.now(),
                                    );
                                await Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        EarningsScreen(user: effectiveUser),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(height: 6),
                            // Live document compliance HUD: circular 3-day countdown + banners
                            DocumentComplianceLiveBuilder(
                              driverId: widget.driverId,
                              builder: (ctx, summary) => Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (summary.shouldShowCountdownBadge)
                                    Padding(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 16),
                                      child: Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.end,
                                        children: [
                                          DocumentComplianceCountdownBadge(
                                            driverId: widget.driverId,
                                            summary: summary,
                                          ),
                                        ],
                                      ),
                                    ),
                                  const SizedBox(height: 6),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 12),
                                    child: VerificationBanner(
                                      driverId: widget.driverId,
                                      user: widget.user,
                                    ),
                                  ),
                                  DocumentCompliancePauseBanner(
                                    driverId: widget.driverId,
                                    summary: summary,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // Proactive RideCheck monitor during active in-progress trips
            if (active != null && active.status == TripStatus.inProgress)
              RideCheckTripWatcher(
                tripId: active.tripId,
                isInProgress: true,
                userUid: widget.user?.uid ?? widget.driverId,
                userName: widget.user?.fullName ?? active.driver?.fullName ?? 'SeSe Driver',
                userPhone: widget.user?.phoneNumber ?? '',
                role: 'driver',
                pickup: RideCheckPoint(active.pickupLat, active.pickupLng),
                dropoff: RideCheckPoint(active.dropoffLat, active.dropoffLng),
                routePolyline: _activeRoutePoints
                    .map((p) => RideCheckPoint(p.latitude, p.longitude))
                    .toList(),
                activeTripDriverUid: widget.user?.uid ?? widget.driverId,
                activeTripDriverName:
                    widget.user?.fullName ?? active.driver?.fullName,
                activeTripVehiclePlate: active.driver?.plateNumber,
              ),

            // Left Speed Limit / Current Speed indicator badge (active in_progress).
            // Positioned above the live bottom sheet + Google watermark clearance.
            if (active != null && active.status == TripStatus.inProgress)
              Positioned(
                left: 14,
                bottom: MediaQuery.sizeOf(context).height * _activeSheetExtent + 58,
                child: Container(
                  key: const Key('hud_speed_limit_badge'),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: isDark
                        ? const Color(0xFF1E1E24).withValues(alpha: 0.90)
                        : Colors.white.withValues(alpha: 0.90),
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.25),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: isDark
                              ? const Color(0xFF2C2C36)
                              : Colors.grey.shade200,
                          shape: BoxShape.circle,
                        ),
                        child: Center(
                          child: Icon(
                            Icons.location_on_rounded,
                            color: isDark ? Colors.white70 : Colors.black87,
                            size: 20,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _currentSpeedKmh > 0
                            ? '${_currentSpeedKmh.round()}'
                            : '0',
                        style: TextStyle(
                          fontWeight: FontWeight.w900,
                          fontSize: 18,
                          color: isDark ? Colors.white : Colors.black87,
                        ),
                      ),
                      Text(
                        'km/h',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          color: isDark
                              ? Colors.grey.shade400
                              : Colors.grey.shade600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

            // Floating "Navigate" button dynamically anchored just above the top-right
            // border of the draggable active trip sheet, moving seamlessly with the drag extent.
            if (active != null &&
                (active.status == TripStatus.driverAccepted ||
                    active.status == TripStatus.driverArriving ||
                    active.status == TripStatus.driverArrived ||
                    active.status == TripStatus.inProgress))
              Positioned(
                right: 14,
                bottom: _navigateButtonBottom(context),
                child: Material(
                  key: const Key('hud_navigate_button'),
                  color: AppColors.seseGold,
                  elevation: 6,
                  shadowColor: Colors.black.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(24),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(24),
                    onTap: () => _handleNavigate(active, forceChooser: false),
                    onLongPress: () =>
                        _handleNavigate(active, forceChooser: true),
                    child: const Padding(
                      padding:
                          EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.navigation_rounded,
                            color: Colors.black,
                            size: 20,
                          ),
                          SizedBox(width: 6),
                          Text(
                            'Navigate',
                            style: TextStyle(
                              color: Colors.black,
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

            // Primary Floating Recenter Pill Button (bottom-center):
            // Shown only when user panning or manual gesture paused live following.
            if (!_isFollowingUser)
              Positioned(
                left: 0,
                right: 0,
                bottom: active != null
                    ? (_navigateButtonBottom(context) + 12.0)
                    : 180,
                child: Center(
                  child: Material(
                    key: const Key('driver_recenter_pill_button'),
                    color: isDark ? const Color(0xFF2D2D38) : Colors.white,
                    elevation: 6,
                    shadowColor: Colors.black.withValues(alpha: 0.25),
                    borderRadius: BorderRadius.circular(28),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(28),
                      onTap: _recenterMap,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 20, vertical: 12),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Transform.rotate(
                              angle: -math.pi / 4,
                              child: Icon(
                                Icons.navigation_rounded,
                                size: 20,
                                color: isDark
                                    ? Colors.white
                                    : const Color(0xFF1E293B),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              'Recenter',
                              style: TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 15,
                                color: isDark
                                    ? Colors.white
                                    : const Color(0xFF1E293B),
                                letterSpacing: 0.2,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),

            // Bottom Area (Active Trip Sheet or Order Pool Badge)
            if (active != null) ...[
              if (MapProviderPolicy.resolve(MapContext.realtimeTracking) !=
                  MapProvider.googleMaps)
                Positioned(
                  left: 12,
                  bottom: (_navigateButtonBottom(context) - 24.0).clamp(40.0, 300.0),
                  child: const _RasterCredit(),
                ),
              // Full-width draggable bottom action sheet extending directly above the bottom nav bar.
              // Kept visible at its snap-to-edge size during map interaction so driver
              // can easily pull it back up; never hidden or dismissed with opacity 0.
              NotificationListener<DraggableScrollableNotification>(
                onNotification: (notification) {
                  if (mounted && _activeSheetExtent != notification.extent) {
                    setState(() {
                      _activeSheetExtent = notification.extent;
                    });
                  }
                  return false;
                },
                child: _buildActiveTripCard(active),
              ),
            ] else if (_isOnline) ...[
              Positioned(
                left: 12,
                right: 12,
                bottom: 12,
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                  offset:
                      _isMapInteracting ? const Offset(0, 0.3) : Offset.zero,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    opacity: _isMapInteracting ? 0.0 : 1.0,
                    child: IgnorePointer(
                      ignoring: _isMapInteracting,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (MapProviderPolicy.resolve(
                                  MapContext.idlePositioning) !=
                              MapProvider.googleMaps)
                            const Align(
                              alignment: Alignment.centerRight,
                              child: _RasterCredit(),
                            ),
                          const SizedBox(height: 4),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              PoolBadge(
                                streakService: _streaks,
                                driverPosition: _driverPosition,
                                driverId: widget.driverId,
                                onTap: _openPoolSheet,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  /// Tile canvas using the native blue-dot my-location indicator for the
  /// driver's current position. Routed through [SeSeMapView] so the map
  /// provider policy applies: idle positioning may use Google Maps once
  /// provisioned, live-trip tracking stays on OpenStreetMap.
  Widget _buildMapBase([ActiveTrip? activeTrip]) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hasActiveTrip = activeTrip != null;

    final markers = <MapPin>[];
    final polylines = <MapRoute>[];

    final vehicleLabel = MapMarkerIconCache.markerLabelForVehicle(
      _activeVehicle?.category.name ?? activeTrip?.vehicleCategory,
      serviceType: activeTrip?.serviceType,
    );

    if (hasActiveTrip) {
      final isDropoffStage = activeTrip.status == TripStatus.inProgress ||
          activeTrip.status == TripStatus.pendingCustomerApproval;
      final destLat =
          isDropoffStage ? activeTrip.dropoffLat : activeTrip.pickupLat;
      final destLng =
          isDropoffStage ? activeTrip.dropoffLng : activeTrip.pickupLng;

      if (destLat != 0.0 && destLng != 0.0) {
        final destPoint = LatLng(destLat, destLng);
        // Customer circular avatar badge at pickup, clean dropoff spot pin at dropoff
        markers.add(
          SeSeMapView.pin(
            id: isDropoffStage ? 'trip_dropoff' : 'trip_pickup_customer',
            point: destPoint,
            color: isDropoffStage
                ? const Color(0xFFEF4444)
                : const Color(0xFF10B981),
            label: isDropoffStage ? 'B' : 'CUSTOMER',
            avatarUrl: isDropoffStage ? null : _resolveCustomerPhotoUrl(activeTrip),
            avatarName: isDropoffStage ? null : activeTrip.customerName,
          ),
        );

        // Road-snapped turn-by-turn route polyline path (never draw a straight line).
        // Prefer live TurnByTurnNavigationEngine coordinates first so off-route
        // auto-reroutes immediately replace the polyline on the map.
        if (_driverPosition.latitude != 0.0 &&
            _driverPosition.longitude != 0.0) {
          final tbt = TurnByTurnNavigationEngine.instance;
          final tbtCoords = tbt.routeCoordinates;
          final List<LatLng> routePoints;
          if (tbt.isNavigating && tbtCoords.length >= 2) {
            routePoints = tbtCoords
                .map((c) => LatLng(c.lat, c.lng))
                .toList(growable: false);
          } else if (_activeRoutePoints.length >= 2 && !_activeRouteIsFallback) {
            routePoints = _activeRoutePoints;
          } else {
            routePoints = const [];
          }
          if (routePoints.length >= 2) {
            polylines.add(
              SeSeMapView.route(
                points: routePoints,
                color: AppColors.seseGold,
                width: 6,
                isDashed: false,
              ),
            );
          }
        }
      }
    }

    final resolvedNavBearing = hasActiveTrip &&
            TurnByTurnNavigationEngine.instance.isNavigating &&
            TurnByTurnNavigationEngine.instance.routeCoordinates.length >= 2
        ? TurnByTurnNavigationEngine.instance.activeRouteBearing
        : _driverBearing;

    // Always render the driver's custom rotated top-down vehicle icon (both
    // idle and during active trips — never a blue GPS dot or teardrop pin).
    if (_driverPosition.latitude != 0.0 && _driverPosition.longitude != 0.0) {
      final snapped = hasActiveTrip
          ? TurnByTurnNavigationEngine.instance.snappedDriverCoord
          : null;
      final markerPoint = snapped != null
          ? LatLng(snapped.lat, snapped.lng)
          : _driverPosition;
      markers.add(
        SeSeMapView.pin(
          id: 'driver_self',
          point: markerPoint,
          color: AppColors.seseGold,
          label: vehicleLabel,
          bearing: resolvedNavBearing,
        ),
      );
    }

    final screenHeight = MediaQuery.sizeOf(context).height;
    final topInset = MediaQuery.paddingOf(context).top;
    final visibleMapHeight = hasActiveTrip
        ? (screenHeight * (1.0 - _activeSheetExtent)).clamp(220.0, screenHeight)
        : screenHeight;
    // Dynamic top padding = top banner clearance + lower-third forward-framing
    // offset so the vehicle marker sits in the lower-third right above the
    // bottom sheet, maximizing visible road ahead.
    final navTopPadding = hasActiveTrip
        ? (topInset + 124.0 + (visibleMapHeight * 0.30))
            .clamp(topInset + 124.0, visibleMapHeight * 0.62)
        : 0.0;

    final mapWidget = SeSeMapView(
      mapContext: hasActiveTrip
          ? MapContext.realtimeTracking
          : MapContext.idlePositioning,
      mapController: _mapController,
      interactionController: _mapInteractionController,
      onInteractionStarted: _handleMapGestureStarted,
      onInteractionEnded: () => _mapInteractionController.notifyInteractionEnded(),
      initialCenter: _driverPosition,
      initialZoom: hasActiveTrip ? 17.6 : 15.0,
      isDarkOverride: isDark,
      showMyLocation: false,
      showRecenterFab: false,
      userLocation: _driverPosition,
      userBearing: resolvedNavBearing,
      isNavigationMode: hasActiveTrip,
      mapTopPadding: navTopPadding,
      markers: markers,
      polylines: polylines,
      // Bottom breathing margin above the active bottom sheet so Google's
      // watermark stays clearly visible and unclipped.
      mapBottomPadding: hasActiveTrip ? 24.0 : 0.0,
    );

    if (!_hasLocationPermission &&
        SeseUniversalMap.debugTileProviderOverride == null) {
      final resolvedUser = widget.user ??
          AppUser(
            uid: widget.driverId,
            email: '',
            fullName: 'SeSe Driver',
            phoneNumber: '',
            role: UserRole.driver,
            createdAt: DateTime.now(),
          );
      return Stack(
        children: [
          Positioned.fill(child: mapWidget),
          Positioned.fill(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 140),
              child: LocationPermissionMapOverlay(
                user: resolvedUser,
                role: UserRole.driver,
                onPermissionGranted: () {
                  unawaited(_resolvePosition());
                  _startLivePositionTracking();
                },
              ),
            ),
          ),
        ],
      );
    }

    return mapWidget;
  }

  /// Live daily net profit pill; the full earnings view is one tap away.
  Widget _buildBalancePill() {
    return StreamBuilder<DayEarnings>(
      stream: _earningsService.todayEarningsStream(widget.driverId),
      builder: (context, snapshot) {
        final day = snapshot.data;
        final dailyNetTotal = day?.net ?? 0.0;
        final formattedTotal = PaymentService.formatNaira(dailyNetTotal);

        return Material(
          color: Colors.transparent,
          child: InkWell(
            key: const Key('current_balance_pill'),
            borderRadius: BorderRadius.circular(20),
            onTap: () {
              final effectiveUser = widget.user ??
                  AppUser(
                    uid: widget.driverId,
                    fullName: 'Driver',
                    email: '',
                    phoneNumber: '',
                    role: UserRole.driver,
                    createdAt: DateTime.now(),
                  );
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => EarningsScreen(user: effectiveUser),
                ),
              );
            },
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surface.withValues(
                        alpha: 0.92,
                      ),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: AppColors.seseGold.withValues(alpha: 0.7),
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Colors.black26,
                      blurRadius: 5,
                      offset: Offset(0, 2),
                    ),
                  ],
                ),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  child: Text(
                    formattedTotal,
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.2,
                        ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }


  Widget _buildOnlineHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 10, 4, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: _isOnline
                    ? SlideToOffline(
                        key: const Key('slide_to_offline'),
                        enabled: !_syncing,
                        onSlideComplete: _showGoOfflineConfirmation,
                        onTapBreak: _showBreakOptions,
                        breakTimerText: _breakThumbText(),
                      )
                    : GestureDetector(
                        key: const Key('power_toggle'),
                        onTap: _syncing ? null : _goOnlineNow,
                        child: Container(
                          height: 52,
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.primary,
                            borderRadius: BorderRadius.circular(28),
                            boxShadow: const [
                              BoxShadow(
                                color: Colors.black26,
                                blurRadius: 8,
                                offset: Offset(0, 3),
                              ),
                            ],
                          ),
                          alignment: Alignment.center,
                          child: _syncing
                              ? SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color:
                                        Theme.of(context).colorScheme.onPrimary,
                                  ),
                                )
                              : Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.power_settings_new,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onPrimary,
                                      size: 22,
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      'GO ONLINE',
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium
                                          ?.copyWith(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onPrimary,
                                            fontWeight: FontWeight.bold,
                                            letterSpacing: 0.5,
                                          ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                        ),
                      ),
              ),
              const SizedBox(width: 10),
              Material(
                color: Theme.of(context)
                    .colorScheme
                    .surface
                    .withValues(alpha: 0.94),
                shape: const CircleBorder(),
                elevation: 3,
                shadowColor: Colors.black26,
                child: NotificationBellButton(uid: widget.driverId),
              ),
            ],
          ),
          _buildBalancePill(),
        ],
      ),
    );
  }

  Widget _buildSessionTerminatedBanner() {
    return Container(
      key: const ValueKey('session_terminated_banner'),
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF2C2411),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: const Color(0xFFE5A93C).withValues(alpha: 0.6),
          width: 1.2,
        ),
        boxShadow: const [
          BoxShadow(
            color: Colors.black26,
            blurRadius: 4,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          const Icon(
            Icons.devices_other_rounded,
            color: Color(0xFFE5A93C),
            size: 22,
          ),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              'You went online on another device. This session is now offline.',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 6),
          IconButton(
            icon: const Icon(Icons.close, size: 18, color: Colors.white70),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
            splashRadius: 16,
            onPressed: () {
              final ackId = _lastOverriddenBySessionId;
              setState(() {
                _sessionOverriddenOnOtherDevice = false;
                _lastOverriddenBySessionId = null;
              });
              if (ackId != null && ackId.isNotEmpty) {
                unawaited(_acknowledgeTakeoverSession(ackId));
              }
            },
          ),
        ],
      ),
    );
  }

  /// Floating top turn-by-turn banner shown while a driver has an active trip.
  /// Banner shown when a trip was cancelled with waiting fee cash settlement pending.
  Widget _buildCashSettlementBanner(ActiveTrip active) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fee = active.pendingCashFee > 0
        ? active.pendingCashFee
        : active.paidWaitingFee;
    final feeStr = fee > 0 ? '₦${fee.toStringAsFixed(0)}' : 'fee';

    return Container(
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF252530) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFF59E0B), width: 1.5),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.3 : 0.12),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: const Color(0xFFF59E0B),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Center(
              child: Icon(
                Icons.payments_rounded,
                color: Colors.white,
                size: 24,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      'Cancelled',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                        color: isDark
                            ? const Color(0xFFFCA5A5)
                            : Colors.red.shade700,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: isDark
                            ? const Color(0xFF78350F).withValues(alpha: 0.3)
                            : const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        'CASH DUE',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          color: isDark
                              ? const Color(0xFFFDE68A)
                              : const Color(0xFF92400E),
                          letterSpacing: 0.5,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  'Collect $feeStr cash waiting fee',
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark ? Colors.grey.shade300 : Colors.grey.shade800,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Live-trip action card for the map bottom slot. Takes the already-resolved
  /// trip (the map stack owns the single `activeTripStream` subscription) —
  /// no nested streams here.
  Widget _buildActiveTripCard(ActiveTrip active) {
    return StreamBuilder<DailyStreakConfig>(
      stream: _streaks.streakConfigStream(),
      builder: (context, cfgSnap) {
        final cfg = cfgSnap.data ?? const DailyStreakConfig();
        return StreamBuilder<RemoteKeysConfig>(
          stream: const RemoteKeysService().streamRemoteKeys(),
          builder: (context, keysSnap) {
            final keys = keysSnap.data ?? const RemoteKeysConfig();
            return DriverActiveTripCard(
              key: ValueKey(active.tripId),
              trip: active,
              streakService: _streaks,
              waitThresholdMinutes: cfg.noShowWaitMinutes,
              arrivalRadiusM: keys.arrivalProximityMeters,
              driverId: widget.driverId,
              driverPosition: _driverPosition,
              routePoints: _activeRoutePoints,
              currentSpeedKmh: _currentSpeedKmh,
              autoArrivalEnabled: cfg.autoArrivalEnabled,
              autoArrivalCountdownSeconds: cfg.autoArrivalCountdownSeconds,
              sheetController: _activeTripSheetController,
              onToggleCollapse: _toggleActiveTripSheet,
              onOrphanedTripPurge: () =>
                  _purgeStaleActiveTrip('Trip was cancelled or is no longer active.'),
            );
          },
        );
      },
    );
  }
}

/// Raster tile attribution rendered just above the bottom card.
class _RasterCredit extends StatelessWidget {
  const _RasterCredit();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<GlobalMapConfig>(
      valueListenable: MapConfigController.instance.configNotifier,
      builder: (context, _, _) {
        if (!MapConfigController.instance.isMapbox) {
          return const SizedBox.shrink();
        }
        return Text(
          '© Mapbox',
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        );
      },
    );
  }
}


/// One-shot chime on pool-count *increases* past the first snapshot: the
/// initial load never chimes. Gated by [enabled] (online + trip-free) at
/// fire time. Uses the short message chime — the 6s order loop belongs to
/// exclusive pings.
class _PoolArrivalChime extends StatefulWidget {
  final DriverStreakService streakService;
  final LatLng driverPosition;
  final String? driverId;
  final String? activeVehicleCategory;
  final bool enabled;
  final ValueChanged<Set<String>> onVisibleOrderIdsChanged;

  const _PoolArrivalChime({
    required this.streakService,
    required this.driverPosition,
    this.driverId,
    this.activeVehicleCategory,
    required this.enabled,
    required this.onVisibleOrderIdsChanged,
  });

  @override
  State<_PoolArrivalChime> createState() => _PoolArrivalChimeState();
}

class _PoolArrivalChimeState extends State<_PoolArrivalChime> {
  String _lastIdsSignature = '';
  Stream<List<ActiveTrip>>? _stream;

  @override
  void initState() {
    super.initState();
    if (widget.enabled) {
      _stream = widget.streakService.marketplaceStream(driverId: widget.driverId);
    }
  }

  @override
  void didUpdateWidget(covariant _PoolArrivalChime oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) {
      _stream = null;
      _lastIdsSignature = '';
    } else if (_stream == null ||
        oldWidget.driverId != widget.driverId ||
        oldWidget.streakService != widget.streakService) {
      _stream = widget.streakService.marketplaceStream(driverId: widget.driverId);
    }
  }

  bool _matchesActiveVehicle(ActiveTrip trip) {
    final activeCat = widget.activeVehicleCategory?.trim().toLowerCase() ?? '';
    final tripCat = trip.vehicleCategory.trim().toLowerCase();
    if (activeCat.isEmpty || tripCat.isEmpty) return true;
    return activeCat == tripCat;
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled || _stream == null) {
      return const SizedBox.shrink();
    }
    return StreamBuilder<List<ActiveTrip>>(
      stream: _stream,
      builder: (context, snap) {
        final trips = (snap.data ?? const <ActiveTrip>[])
            .where((t) =>
                t.status != TripStatus.returnedToCustomer &&
                t.status != TripStatus.expired)
            .where((t) =>
                widget.driverId == null ||
                widget.driverId!.isEmpty ||
                t.customerId != widget.driverId)
            .where((t) => OrderFeedState.withinPoolRadius(
                t, widget.driverPosition))
            .where((t) => !OrderPoolSession.isDismissed(t.tripId, t))
            .where(_matchesActiveVehicle)
            .toList();

        final visibleIds = trips.map((t) => t.tripId).toSet();
        final sorted = visibleIds.toList()..sort();
        final sig = '${widget.enabled}|${sorted.join(',')}';
        if (sig != _lastIdsSignature) {
          _lastIdsSignature = sig;
          widget.onVisibleOrderIdsChanged(visibleIds);
        }
        return const SizedBox.shrink();
      },
    );
  }
}



/// Invisible listener: opens the full-screen incoming offer page
/// ([IncomingOfferSheet]) whenever the backend pings this driver, with the
/// live streak commission tag and the OSM route preview. Exactly one offer
/// per ping; dismissing lets the ping expire (which the backend counts as
/// a streak break — the sheet says so).
class _PingListener extends StatefulWidget {
  final DriverStreakService service;
  final String driverId;
  final String currencySymbol;

  /// Driver's last known position (origin of the route preview leg).
  final LatLng driverPosition;

  /// True while the activity is backgrounded (overlay owns the UI).
  final bool Function() isAppPaused;

  /// True while the driver is on a rest break. When true, Stage 1
  /// exclusive pings are suppressed so the driver is not interrupted. The
  /// Quick-Order pool (Tier 3) remains visible and manually browseable.
  final bool Function() isOnBreak;

  /// Returns true when the driver is actively ONLINE.
  final bool Function() isOnline;

  final AppUser? user;

  const _PingListener({
    required this.service,
    required this.driverId,
    required this.currencySymbol,
    required this.driverPosition,
    required this.isAppPaused,
    required this.isOnBreak,
    required this.isOnline,
    this.user,
  });

  @override
  State<_PingListener> createState() => _PingListenerState();
}

class _PingListenerState extends State<_PingListener>
    with WidgetsBindingObserver {
  String? _sheetForTrip;
  String? _fetchingTripId;
  bool _sheetOpen = false;
  ModalRoute<void>? _activeOfferRoute;
  StreamSubscription? _pushOfferSub;
  StreamSubscription<String>? _nativeWakeSub;
  VoidCallback? _offerNotifierListener;
  bool _wasOnline = false;

  void _closeActiveOfferSheetIfAny() {
    final route = _activeOfferRoute;
    _activeOfferRoute = null;
    _sheetOpen = false;
    _sheetForTrip = null;
    if (route != null && route.isActive && mounted) {
      Navigator.of(context).removeRoute(route);
    }
  }

  Future<void> _checkPendingWakeAndStashedOffers() async {
    if (!mounted || !widget.isOnline() || _sheetOpen) return;
    final nativeWakeOrderId =
        await DriverWakeService.instance.consumeInitialWakeOrderId();
    if (nativeWakeOrderId != null &&
        nativeWakeOrderId.isNotEmpty &&
        nativeWakeOrderId != _sheetForTrip) {
      await _fetchAndShowOffer(nativeWakeOrderId);
      return;
    }
    final initialData = PushNotificationService.incomingOfferNotifier.value;
    if (initialData != null) {
      final tripId = initialData['tripId'] ?? '';
      final actionId = initialData['actionId'] ?? '';
      if (tripId.isNotEmpty && tripId != _sheetForTrip) {
        await _fetchAndShowOffer(
          tripId,
          autoAccept: actionId == 'accept_offer',
        );
        return;
      }
    }
    try {
      final stashed = await PushNotificationService.consumePendingOfferPayload();
      if (stashed != null && stashed.isNotEmpty) {
        final tripId = stashed['tripId'] ?? '';
        if (tripId.isNotEmpty && tripId != _sheetForTrip) {
          await _fetchAndShowOffer(tripId);
        }
      }
    } catch (_) {}
  }

  @override
  void didUpdateWidget(_PingListener oldWidget) {
    super.didUpdateWidget(oldWidget);
    final isNowOnline = widget.isOnline();
    if (!isNowOnline && (_sheetOpen || _activeOfferRoute != null)) {
      _closeActiveOfferSheetIfAny();
    } else if (isNowOnline && !_wasOnline) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_checkPendingWakeAndStashedOffers());
      });
    }
    _wasOnline = isNowOnline;
  }

  @override
  void initState() {
    super.initState();
    _wasOnline = widget.isOnline();
    WidgetsBinding.instance.addObserver(this);
    DriverWakeService.instance.initialize();
    _nativeWakeSub =
        DriverWakeService.instance.incomingOrderIdStream.listen((orderId) {
      if (!widget.isOnline()) return;
      if (!_sheetOpen && orderId.isNotEmpty && orderId != _sheetForTrip) {
        // ignore: discarded_futures
        _fetchAndShowOffer(orderId);
      }
    });
    _pushOfferSub =
        PushNotificationService.onMessageDataStream.stream.listen((data) {
      if (!widget.isOnline()) return;
      final type = data['type'] ?? '';
      final tripId = data['tripId'] ?? '';
      if (type == 'offer_cancelled' || type == 'trip_cancelled') {
        if ((_sheetOpen || _activeOfferRoute != null) && _sheetForTrip == tripId) {
          _closeActiveOfferSheetIfAny();
        }
      } else if (const {
        'incoming_order',
        'new_trip_offer',
        'trip_offer',
        'direct_ping',
        'tier_ping',
        'marketplace_broadcast',
      }.contains(type)) {
        final actionId = (data['actionId'] ?? '').toString();
        if (actionId == 'decline_offer' ||
            actionId == 'decline_order' ||
            actionId == 'decline') {
          return;
        }
        if (!_sheetOpen && tripId.isNotEmpty && tripId != _sheetForTrip) {
          // ignore: discarded_futures
          _fetchAndShowOffer(
            tripId,
            autoAccept: actionId == 'accept_offer',
          );
        }
      }
    });

    _offerNotifierListener = () {
      if (!widget.isOnline()) return;
      final data = PushNotificationService.incomingOfferNotifier.value;
      if (data != null) {
        final tripId = data['tripId'] ?? '';
        final actionId = data['actionId'] ?? '';
        if (tripId.isNotEmpty && !_sheetOpen && tripId != _sheetForTrip) {
          // ignore: discarded_futures
          _fetchAndShowOffer(
            tripId,
            autoAccept: actionId == 'accept_offer',
          );
        }
      }
    };
    PushNotificationService.incomingOfferNotifier.addListener(_offerNotifierListener!);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_checkPendingWakeAndStashedOffers());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nativeWakeSub?.cancel();
    _pushOfferSub?.cancel();
    if (_offerNotifierListener != null) {
      PushNotificationService.incomingOfferNotifier.removeListener(_offerNotifierListener!);
    }
    AppSoundService.instance.stopIncomingOrderAlert();
    _activeOfferRoute = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // ignore: discarded_futures
      _checkAndShowStashedOffer();
    }
  }

  Future<void> _checkAndShowStashedOffer() async {
    if (!widget.isOnline()) return;
    try {
      final initialData = PushNotificationService.incomingOfferNotifier.value;
      if (initialData != null) {
        final tripId = initialData['tripId'] ?? '';
        if (tripId.isNotEmpty && !_sheetOpen && tripId != _sheetForTrip) {
          await _fetchAndShowOffer(tripId);
          return;
        }
      }
      final stashed = await PushNotificationService.consumePendingOfferPayload();
      if (stashed != null && stashed.isNotEmpty) {
        final tripId = stashed['tripId'] ?? '';
        if (tripId.isNotEmpty && !_sheetOpen && tripId != _sheetForTrip) {
          await _fetchAndShowOffer(tripId);
        }
      }
    } catch (_) {}
  }

  Future<void> _fetchAndShowOffer(
    String tripId, {
    bool autoAccept = false,
  }) async {
    if (!widget.isOnline() || tripId.isEmpty || _sheetOpen || !mounted || widget.isOnBreak()) return;
    if (_sheetForTrip == tripId || _fetchingTripId == tripId) return;
    _fetchingTripId = tripId;

    try {
      // Attempt cache-first to avoid blocking on network during cold-start
      // wake-for-order; fall through to server if the document is not cached.
      DocumentSnapshot<Map<String, dynamic>> doc;
      try {
        doc = await FirebaseFirestore.instance
            .collection('trips')
            .doc(tripId)
            .get(const GetOptions(source: Source.cache));
      } catch (_) {
        doc = await FirebaseFirestore.instance
            .collection('trips')
            .doc(tripId)
            .get();
      }
      if (!doc.exists) return;
      final data = doc.data() ?? {};
      final trip = ActiveTrip.fromMap(doc.id, data);
      final isOfferActive = trip.status == TripStatus.waitingForAcceptance ||
          trip.status == TripStatus.marketplaceOpen ||
          trip.status == TripStatus.marketplaceList;
      if (!isOfferActive) return;

      if (autoAccept) {
        try {
          await widget.service.acceptTrip(tripId);
          return;
        } catch (e) {
          debugPrint('autoAccept from notification failed for $tripId: $e');
        }
      }

      if (mounted && !_sheetOpen) {
        await _showPing(trip);
      }
    } catch (e) {
      debugPrint('_fetchAndShowOffer failed for trip $tripId: $e');
    } finally {
      if (_fetchingTripId == tripId) {
        _fetchingTripId = null;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<ActiveTrip?>(
      stream: widget.service.pingStream(widget.driverId),
      builder: (context, pingSnap) {
        final ping = pingSnap.data;
        if (ping == null) {
          if (_sheetOpen || _activeOfferRoute != null) {
            // Ping resolved elsewhere (accepted/expired/cancelled).
            final route = _activeOfferRoute;
            _activeOfferRoute = null;
            _sheetOpen = false;
            _sheetForTrip = null;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && route != null && route.isActive) {
                Navigator.of(context).removeRoute(route);
              }
            });
          } else {
            _sheetForTrip = null;
          }
        } else if (_sheetForTrip != ping.tripId && !_sheetOpen && _activeOfferRoute == null) {
          // Gate: suppress exclusive ping popups while driver is on break.
          // The pool badge (Tier 3 marketplace) remains accessible.
          if (widget.isOnBreak()) {
            // Driver is resting — don't auto-popup the offer sheet.
          } else {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && !_sheetOpen && _activeOfferRoute == null) _showPing(ping);
            });
          }
        }
        return const SizedBox.shrink();
      },
    );
  }

  Future<void> _showPing(ActiveTrip ping) async {
    if (_sheetOpen || _activeOfferRoute != null || !mounted) return;
    _sheetForTrip = ping.tripId;
    _sheetOpen = true;
    setState(() => _sheetOpen = true);
    // Urgent order alert loop — enforces full configured countdown window.
    // ignore: discarded_futures
    AppSoundService.instance.playIncomingOrderAlert(
      minDuration: Duration(
        seconds: RemoteConfigService.stage1OfferCountdownSeconds > 0
            ? RemoteConfigService.stage1OfferCountdownSeconds
            : 20,
      ),
    );
    final route = MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => IncomingOfferSheet(
        trip: ping,
        currencySymbol: widget.currencySymbol,
        driverPosition: widget.driverPosition,
        streakService: widget.service,
        driverId: widget.driverId,
        user: widget.user,
      ),
    );
    _activeOfferRoute = route;
    await Navigator.of(context).push<void>(route);
    // Sheet dismissed (accepted / skipped / timed out) — stop alert and clear route.
    // ignore: discarded_futures
    AppSoundService.instance.stopIncomingOrderAlert();
    if (identical(_activeOfferRoute, route)) {
      _activeOfferRoute = null;
    }
    if (mounted) {
      setState(() => _sheetOpen = false);
    } else {
      _sheetOpen = false;
    }
  }
}

// ---------------------------------------------------------------------------
// Document Expiry Warning Banner
// ---------------------------------------------------------------------------

// Document compliance banners & 3-day countdown badge live in
// `widgets/document_compliance_countdown.dart`.

// ============================================================================
// _SessionVehiclePickerSheet — proper StatefulWidget so plateController is
// always disposed when the bottom sheet is dismissed (fixes the TextEditingController
// memory leak that the previous StatefulBuilder approach left unresolved).
// ============================================================================

class _SessionVehiclePickerSheet extends StatefulWidget {
  const _SessionVehiclePickerSheet({required this.vehicles});
  final List<VehicleModel> vehicles;

  @override
  State<_SessionVehiclePickerSheet> createState() =>
      _SessionVehiclePickerSheetState();
}

class _SessionVehiclePickerSheetState
    extends State<_SessionVehiclePickerSheet> {
  late VehicleModel _selected;
  final _plateController = TextEditingController();
  String? _plateError;

  @override
  void initState() {
    super.initState();
    final active = widget.vehicles.firstWhereOrNull((v) => v.isActiveSelected);
    _selected = active ??
        widget.vehicles.firstOrNull ??
        VehicleModel(
          id: '',
          driverId: '',
          category: VehicleCategory.car,
          make: '',
          model: '',
          year: 2020,
          licensePlate: '',
          color: '',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        );
  }

  @override
  void dispose() {
    _plateController.dispose();
    super.dispose();
  }

  void _onConfirm() {
    final typed = _plateController.text
        .trim()
        .replaceAll(RegExp(r'[\s\-]'), '')
        .toUpperCase();
    final expected = _selected.licensePlate
        .trim()
        .replaceAll(RegExp(r'[\s\-]'), '')
        .toUpperCase();
    if (typed != expected) {
      setState(() {
        _plateError =
            'Plate number does not match (${_selected.licensePlate})';
      });
      return;
    }
    Navigator.pop(context, _selected);
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.85,
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            20,
            16,
            20,
            MediaQuery.of(context).viewInsets.bottom + 16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: Colors.grey.shade400,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const Text(
            'Select Session Vehicle',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text(
            'Choose vehicle and type its exact plate number to confirm.',
            style: TextStyle(fontSize: 13, color: Colors.grey),
          ),
          const SizedBox(height: 12),
          Flexible(
            child: SingleChildScrollView(
              child: RadioGroup<VehicleModel>(
                groupValue: _selected,
                onChanged: (val) {
                  if (val != null) {
                    setState(() {
                      _selected = val;
                      _plateError = null;
                    });
                  }
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: widget.vehicles.map((veh) {
                    final isSelected = _selected.id == veh.id;
                    return RadioListTile<VehicleModel>(
                      value: veh,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        veh.displayTitle,
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      subtitle: Text(
                        'Category: ${veh.category.displayName} '
                        '${veh.tier != null ? "• ${veh.tier!.defaultDisplayName}" : ""}',
                        style: const TextStyle(fontSize: 12),
                      ),
                      secondary: Icon(
                        veh.category == VehicleCategory.car
                            ? Icons.directions_car
                            : Icons.two_wheeler,
                        color: isSelected
                            ? Theme.of(context).colorScheme.primary
                            : Colors.grey,
                      ),
                    );
                  }).toList(),
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'Confirm Plate Number:',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const Key('plate_verification_input'),
            controller: _plateController,
            autocorrect: false,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              hintText:
                  'Type plate number (e.g. ${_selected.licensePlate})',
              errorText: _plateError,
              border: const OutlineInputBorder(),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
            onChanged: (_) {
              if (_plateError != null) {
                setState(() => _plateError = null);
              }
            },
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  key: const Key('confirm_vehicle_online_button'),
                  onPressed: _onConfirm,
                  child: const Text('Confirm & Go Online'),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  ),
);
  }
}

