import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sese_core/sese_core.dart';
import 'package:share_plus/share_plus.dart';

import '../../../widgets/map_provider.dart';
import '../../address_request/incoming_pin_request_overlay.dart';
import '../../address_request/pin_request_confirmation_screen.dart';
import '../../address_request/pin_request_service.dart';
import '../../notifications/notification_inbox_screen.dart';
import '../../permissions/feature_permission_service.dart';
import '../../permissions/location_permission_map_overlay.dart';
import '../../permissions/permission_onboarding_service.dart';
import '../../trips/models/trip_models.dart';
import '../../trips/presentation/live_trip_screen.dart';
import '../../trips/services/trip_service.dart';
import '../services/location_service.dart';
import 'customer_dispatch_screen.dart';

/// Main customer home view: full-screen Google Maps view with a blue-dot
/// position marker, a re-center button, and a bottom action sheet with
/// Book Ride / Send Item / Receive Item entry cards.
///
/// Tapping a card pushes the booking flow ([CustomerDispatchScreen]) in the
/// matching mode; this widget itself stays a lightweight map entry point.
class CustomerHomeMapScreen extends StatefulWidget {
  final AppUser? user;
  final VoidCallback? onSignOut;
  final TripRepository? tripRepository;

  /// Test seam: seed map position without touching platform location APIs.
  final LatLng? initialPosition;

  const CustomerHomeMapScreen({
    super.key,
    this.user,
    this.onSignOut,
    this.tripRepository,
    this.initialPosition,
  });

  @override
  State<CustomerHomeMapScreen> createState() => _CustomerHomeMapScreenState();
}

class _CustomerHomeMapScreenState extends State<CustomerHomeMapScreen>
    with WidgetsBindingObserver {
  static const Color _brandAmber = Color(0xFFFFB800);

  TripRepository get _tripRepo =>
      widget.tripRepository ?? FirestoreTripRepository();

  late LatLng _position;
  bool _hasLocationPermission = false;
  VoidCallback? _locationPermListener;
  final SeSeMapController _mapController = SeSeMapController();
  bool _hasShownMockWarning = false;

  /// Unified controller for immersive map interaction, UI autohide, and snap-to-edge sheet collapse.
  late final MapInteractionController _mapInteractionController =
      MapInteractionController(
    inactivityDuration: const Duration(milliseconds: 2000),
    onRecenter: () => _mapController.recenterTo(_position, 16.0),
    onImmersiveChanged: (val) {
      if (mounted) setState(() {});
    },
  );

  /// Live GPS subscription feeding the blue dot + camera follow. Cancelled
  /// in dispose; never throws (platform absence keeps the seeded default).
  StreamSubscription<Position>? _positionSub;

  /// Peer-to-Peer Request Address feature toggle state & live admin config.
  bool _isRequestAddressMode = false;
  RequestAddressConfig _reqAddrConfig = const RequestAddressConfig();
  StreamSubscription<RequestAddressConfig>? _reqAddrConfigSub;
  StreamSubscription<List<PendingPinRequest>>? _incomingPinSub;
  StreamSubscription<List<PendingPinRequest>>? _outboundPinSub;
  final Map<String, StreamSubscription<PendingPinRequest?>> _watchedAwaitingDocs = {};
  List<PendingPinRequest> _outboundPinRequests = const [];
  final Set<String> _busyPinRequestIds = {};
  Timer? _outboundCountdownTimer;
  final Set<String> _shownIncomingPinIds = {};
  bool _showingIncomingPinSheet = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
      }
    };
    PermissionOnboardingService.locationGrantedNotifier
        .addListener(_locationPermListener!);
    if (widget.initialPosition != null) {
      _position = widget.initialPosition!;
    } else {
      final fast = LocationService.lastKnownPosition;
      _position = fast ?? const LatLng(6.5244, 3.3792); // Fast cache or Lagos fallback
      unawaited(PermissionOnboardingService.refreshLocationStatus());
      _resolvePosition();
    }
    // Ensure any zombie/stale incoming call audio or overlays are cleared when arriving on Home,
    // and precache service & vehicle icons so Home and booking screens render instantaneously.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        CallServiceManager.instance.endTripCalls('', reason: 'home_screen_active');
        IconCacheService.instance.retryMissing();
        unawaited(IconCacheService.instance.precacheAll(context));
      }
    });

    // Subscribe to admin Request Address config (`system_configs/request_address`)
    _reqAddrConfigSub = PinRequestService.instance.watchConfig().listen((cfg) {
      if (!mounted) return;
      setState(() {
        _reqAddrConfig = cfg;
        if (!cfg.enabled) _isRequestAddressMode = false;
      });
    });

    // Listen for incoming Peer-to-Peer location requests targeting this registered user
    final uid = widget.user?.uid ?? '';
    if (uid.isNotEmpty) {
      _incomingPinSub =
          PinRequestService.instance.watchIncomingForUser(uid).listen((reqs) {
        if (!mounted || reqs.isEmpty || _showingIncomingPinSheet) return;
        final next = reqs.firstWhere(
          (r) => !_shownIncomingPinIds.contains(r.requestId),
          orElse: () => reqs.first,
        );
        if (_shownIncomingPinIds.contains(next.requestId)) return;
        _shownIncomingPinIds.add(next.requestId);
        _presentIncomingPinRequest(next);
      });

      // Stream persistent outbound requests (awaiting confirmation / timed out)
      // so the sender always sees a Home banner + countdown + Cancel/Retry controls
      // even after leaving ConfirmationScreen or restarting the app.
      _outboundPinSub =
          PinRequestService.instance.watchOutboundForUser(uid).listen((reqs) {
        if (!mounted) return;
        setState(() {
          _outboundPinRequests = reqs;
        });
        _syncOutboundCountdownTimer();
        _syncWatchedAwaitingDocs(reqs);
      });
    }
  }

  void _syncOutboundCountdownTimer() {
    if (_outboundPinRequests.isEmpty) {
      _outboundCountdownTimer?.cancel();
      _outboundCountdownTimer = null;
      return;
    }
    _outboundCountdownTimer ??=
        Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _outboundPinRequests.isNotEmpty) {
        setState(() {});
      }
    });
  }

  void _syncWatchedAwaitingDocs(List<PendingPinRequest> activeReqs) {
    final activeIds = activeReqs.map((r) => r.requestId).toSet();
    for (final req in activeReqs) {
      if (_watchedAwaitingDocs.containsKey(req.requestId)) continue;
      _watchedAwaitingDocs[req.requestId] =
          PinRequestService.instance.watchRequest(req.requestId).listen((live) {
        if (!mounted || live == null) return;
        if (live.isAcceptedOrBroadcasted && (live.tripId ?? '').isNotEmpty) {
          final tripId = live.tripId!;
          _watchedAwaitingDocs.remove(req.requestId)?.cancel();
          if (PinRequestService.instance.claimTripNavigation(tripId)) {
            Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => LiveTripScreen(
                  tripId: tripId,
                  repository: _tripRepo,
                ),
              ),
            );
          }
        } else if (live.status == 'cancelled' || live.status == 'declined') {
          _watchedAwaitingDocs.remove(req.requestId)?.cancel();
          if (live.status == 'declined' && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  '${live.targetPhone} declined your address request.',
                ),
              ),
            );
          }
        }
      });
    }
    // Keep watchers for newly removed awaiting IDs only briefly? Notice when
    // accepted -> broadcasted happens, `watchOutboundForUser` drops it from
    // `activeReqs` simultaneously, so leave existing watchers until terminal.
    _watchedAwaitingDocs.removeWhere((id, sub) {
      if (activeIds.contains(id)) return false;
      return false;
    });
  }

  Future<void> _presentIncomingPinRequest(PendingPinRequest req) async {
    final user = widget.user;
    if (user == null || !mounted) return;
    _showingIncomingPinSheet = true;
    try {
      await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        isDismissible: false,
        enableDrag: false,
        backgroundColor: Colors.transparent,
        builder: (_) => IncomingPinRequestSheet(
          request: req,
          recipientUserId: user.uid,
          recipientName: user.fullName,
          initialPosition: LocationService.lastKnownPosition ?? _position,
        ),
      );
    } finally {
      _showingIncomingPinSheet = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_locationPermListener != null) {
      PermissionOnboardingService.locationGrantedNotifier
          .removeListener(_locationPermListener!);
    }
    _mapInteractionController.dispose();
    _positionSub?.cancel();
    _reqAddrConfigSub?.cancel();
    _incomingPinSub?.cancel();
    _outboundPinSub?.cancel();
    _outboundCountdownTimer?.cancel();
    for (final sub in _watchedAwaitingDocs.values) {
      sub.cancel();
    }
    _watchedAwaitingDocs.clear();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(PermissionOnboardingService.refreshLocationStatus());
    }
  }

  /// Best-effort platform fix for map centering. Never throws: falls back
  /// to the seeded default when location is unavailable.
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
      // Kick off stream + fast lastKnown lookup concurrently so map centering
      // and live tracking start without blocking on a cold GPS fix.
      _startPositionStream();
      try {
        final lastKnown = await Geolocator.getLastKnownPosition();
        if (lastKnown != null && !lastKnown.isMocked && mounted) {
          final fastPos = LatLng(lastKnown.latitude, lastKnown.longitude);
          LocationService.recordKnownPosition(fastPos);
          setState(() => _position = fastPos);
          _mapController.recenterTo(fastPos, 16.0);
          if (SeseUniversalMap.debugTileProviderOverride == null &&
              LocationService.peekCachedAddress(fastPos.latitude, fastPos.longitude) ==
                  null) {
            unawaited(
              LocationService.reverseGeocode(
                fastPos.latitude,
                fastPos.longitude,
                allowPublicFallback: true,
              ),
            );
          }
        }
      } catch (_) {}

      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          timeLimit: Duration(seconds: 8),
        ),
      );
      if (!mounted) return;
      if (pos.isMocked) return;
      final newPos = LatLng(pos.latitude, pos.longitude);
      LocationService.recordKnownPosition(newPos);
      if (SeseUniversalMap.debugTileProviderOverride == null &&
          LocationService.peekCachedAddress(newPos.latitude, newPos.longitude) ==
              null) {
        unawaited(
          LocationService.reverseGeocode(
            newPos.latitude,
            newPos.longitude,
            allowPublicFallback: true,
          ),
        );
      }
      setState(() {
        _position = newPos;
      });
      // Force initial camera animation to the acquired live GPS position.
      // Zoom 16 shows roughly 200 m per side — tight enough to confirm the
      // pin is on the correct building, not just the correct street block.
      _mapController.recenterTo(newPos, 16.0);
    } catch (_) {
      // No platform location (e.g. widget tests) — keep seeded default.
    }
  }

  void _startPositionStream() {
    try {
      _positionSub?.cancel();
      _positionSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          distanceFilter: 5,
        ),
      ).listen(
        (fix) {
          if (!mounted) return;
          if (fix.isMocked) {
            debugPrint('CustomerHomeMapScreen: Mock Location / Fake GPS detected!');
            if (!_hasShownMockWarning) {
              _hasShownMockWarning = true;
              // ignore: discarded_futures
              FakeGpsGuard.instance.showMockLocationWarning(context).then((_) {
                _hasShownMockWarning = false;
              });
            }
            return;
          }
          final updatedPos = LatLng(fix.latitude, fix.longitude);
          LocationService.recordKnownPosition(updatedPos);
          final wasDefault =
              _position.latitude == 6.5244 && _position.longitude == 3.3792;
          setState(() {
            _position = updatedPos;
          });
          if (_mapController.isFollowingUser || wasDefault) {
            _mapController.recenterTo(updatedPos, 16.0);
          }
          _mapInteractionController.onLocationUpdate(
            fix.latitude,
            fix.longitude,
            speed: fix.speed,
          );
        },
        onError: (Object error, StackTrace _) {
          // Gracefully absorb LocationServiceDisabledException / permission
          // changes so turning off device GPS never crashes via PlatformDispatcher.
          debugPrint('CustomerHomeMapScreen: position stream paused ($error)');
        },
        cancelOnError: false,
      );
    } catch (_) {}
  }

  /// Contextual Just-In-Time recenter handler. If location permission was
  /// skipped during onboarding, prompts the user contextually before recentering.
  Future<void> _handleRecenterTap() async {
    final status = await Permission.locationWhenInUse.status;
    if (!status.isGranted && !status.isLimited) {
      if (!mounted) return;
      final granted = await FeaturePermissionService.ensureLocation(
        context: context,
        featureName: 'My Location',
        rationale:
            'SeSe needs location access to center the map where you are and show nearby drivers and routes.',
        user: widget.user,
        role: UserRole.customer,
      );
      if (granted) {
        await _resolvePosition();
      }
    } else {
      if (_position.latitude == 6.5244 && _position.longitude == 3.3792) {
        await _resolvePosition();
      }
    }
    _mapController.recenterTo(_position, 16.0);
  }

  void _openBooking(
      {required int modeIndex, required String title, bool isReceiving = false}) {
    // Every card opens a focused page without the mode toggle:
    // Book Ride -> ride-hailing only; Send/Receive Item -> delivery only.
    // Always supply the user's actual live GPS fix (LocationService cache or live _position).
    final liveFix = LocationService.lastKnownPosition ?? _position;
    final requestAddressMode = _reqAddrConfig.enabled && _isRequestAddressMode;
    Navigator.of(context)
        .push(
      MaterialPageRoute(
        builder: (_) => CustomerDispatchScreen(
          user: widget.user,
          initialModeIndex: modeIndex,
          showModeSelector: false,
          focusedTitle: title,
          isReceiving: isReceiving,
          initialPickupLatLng: liveFix,
          initialDropoffLatLng:
              (isReceiving && requestAddressMode) ? liveFix : null,
          initialStep: requestAddressMode ? 1 : 0,
          isAddressRequestMode: requestAddressMode,
          requestAddressHoldMinutes: _reqAddrConfig.holdTimeoutMinutes,
          requestAddressAllowWebPinAdjust:
              _reqAddrConfig.allowWebPinAdjustment,
        ),
      ),
    )
        .then((_) {
      if (mounted && _isRequestAddressMode) {
        setState(() => _isRequestAddressMode = false);
      }
    });
  }

  /// Top pill toggle modeled directly after the Driver Home `GO ONLINE` pill
  /// (height 52, radius 28, elevation shadow, strictly Theme.of(context) colors).
  Widget _buildRequestAddressTopPill() {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isOn = _isRequestAddressMode;

    return GestureDetector(
      key: const Key('request_address_top_pill'),
      onTap: () {
        setState(() => _isRequestAddressMode = !_isRequestAddressMode);
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        height: 52,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: isOn ? cs.primary : cs.surface,
          borderRadius: BorderRadius.circular(28),
          border: Border.all(
            color: isOn ? cs.primary : cs.outlineVariant,
            width: 1.2,
          ),
          boxShadow: const [
            BoxShadow(
              color: Colors.black26,
              blurRadius: 8,
              offset: Offset(0, 3),
            ),
          ],
        ),
        child: Row(
          children: [
            Icon(
              isOn ? Icons.pin_drop_rounded : Icons.add_location_alt_outlined,
              color: isOn ? cs.onPrimary : cs.primary,
              size: 20,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                isOn
                    ? 'Request Address ON — Choose Ride, Send, or Receive'
                    : "Don't Know Address? Request Pin",
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: isOn ? cs.onPrimary : cs.onSurface,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            const SizedBox(width: 6),
            Switch.adaptive(
              value: isOn,
              onChanged: (v) => setState(() => _isRequestAddressMode = v),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    // No drawer / hamburger menu: Trips, Home, and Profile live in the
    // shell's bottom navigation bar; account actions moved to Profile.
    return Scaffold(
      body: Stack(
        children: [
          Positioned.fill(
            child: SeSeMapView(
              // Initial customer browsing: Google Maps with native blue dot.
              mapContext: MapContext.browsing,
              mapController: _mapController,
              interactionController: _mapInteractionController,
              onInteractionStarted: () =>
                  _mapInteractionController.notifyInteractionStarted(
                currentLat: _position.latitude,
                currentLng: _position.longitude,
              ),
              onInteractionEnded: () =>
                  _mapInteractionController.notifyInteractionEnded(),
              initialCenter: _position,
              // 16.0 matches the zoom used after the high-accuracy GPS
              // fix lands, so the map never jumps when re-centering.
              initialZoom: 16.0,
              showMyLocation: false,
              myLocationButtonEnabled: false,
              showRecenterFab: true,
              showCenterBlueDot: false,
              recenterBottom: _mapInteractionController.isImmersive ? 40 : 240,
              recenterRight: 16,
              // Re-engages GPS follow AND snaps back (bare move() would
              // track once without restoring follow state).
              userLocation: _position,
              onRecenterTap: _handleRecenterTap,
              markers: [
                SeSeMapView.pin(
                  id: 'customer_self',
                  point: _position,
                  color: const Color(0xFF10B981),
                  label: 'CUSTOMER',
                  avatarUrl: () {
                    final uPhoto = (widget.user?.photoUrl ?? '').trim();
                    if (uPhoto.isNotEmpty) return uPhoto;
                    try {
                      final authPhoto =
                          (FirebaseAuth.instance.currentUser?.photoURL ?? '')
                              .trim();
                      return authPhoto.isNotEmpty ? authPhoto : null;
                    } catch (_) {
                      return null;
                    }
                  }(),
                  avatarName: widget.user?.fullName,
                ),
              ],
            ),
          ),
          if (!_hasLocationPermission &&
              SeseUniversalMap.debugTileProviderOverride == null &&
              widget.user != null)
            Positioned.fill(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 180),
                child: LocationPermissionMapOverlay(
                  user: widget.user!,
                  role: UserRole.customer,
                  onPermissionGranted: () {
                    unawaited(_resolvePosition());
                  },
                ),
              ),
            ),
          // Top floating Request Address pill + real-time active order sync pills.
          Positioned(
            top: 0,
            left: 16,
            right: 68, // Leave clearance for notification bell button on the right
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                  offset: _mapInteractionController.isImmersive
                      ? const Offset(0, -1.2)
                      : Offset.zero,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    opacity:
                        _mapInteractionController.isImmersive ? 0.0 : 1.0,
                    child: IgnorePointer(
                      ignoring: _mapInteractionController.isImmersive,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_reqAddrConfig.enabled)
                            _buildRequestAddressTopPill(),
                          if (widget.user != null)
                            StreamBuilder<List<ActiveTrip>>(
                              stream: _tripRepo
                                  .activeTripsStream(widget.user!.uid),
                              builder: (context, snapshot) {
                                final activeTrips = (snapshot.data ?? [])
                                    .where((t) => t.isCustomerLive)
                                    .toList();
                                if (activeTrips.isEmpty) {
                                  return const SizedBox.shrink();
                                }
                                return Padding(
                                  padding: EdgeInsets.only(
                                    top: _reqAddrConfig.enabled ? 8 : 0,
                                  ),
                                  child: activeTrips.length > 1
                                      ? _buildMultiActiveTripFloatingPills(
                                          activeTrips)
                                      : _buildActiveTripFloatingPill(
                                          activeTrips.first),
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Notification bell: top-right over the map canvas.
          Positioned(
            top: 0,
            right: 8,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: AnimatedSlide(
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                  offset: _mapInteractionController.isImmersive
                      ? const Offset(0, -1.2)
                      : Offset.zero,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 250),
                    opacity:
                        _mapInteractionController.isImmersive ? 0.0 : 1.0,
                    child: IgnorePointer(
                      ignoring: _mapInteractionController.isImmersive,
                      child: Material(
                        shape: const CircleBorder(),
                        elevation: 4,
                        color: isDark ? const Color(0xFF252530) : Colors.white,
                        child: NotificationBellButton(
                            uid: widget.user?.uid ?? ''),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_outboundPinRequests.isNotEmpty)
                  _buildOutboundPinRequestBanner(_outboundPinRequests.first),
                _buildActionSheet(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _formatPinCountdown(PendingPinRequest req) {
    final exp = req.expiresAt;
    if (exp == null) return '${req.holdTimeoutMinutes}m left';
    final diff = exp.difference(DateTime.now());
    if (diff.isNegative) return '00:00';
    final mins = diff.inMinutes.toString().padLeft(2, '0');
    final secs = (diff.inSeconds % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  Future<void> _handleHomeCancelPinRequest(PendingPinRequest req) async {
    if (_busyPinRequestIds.contains(req.requestId)) return;
    setState(() => _busyPinRequestIds.add(req.requestId));
    try {
      await PinRequestService.instance.cancelPinRequest(req.requestId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Address request cancelled.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not cancel request: $e')),
      );
    } finally {
      if (mounted) setState(() => _busyPinRequestIds.remove(req.requestId));
    }
  }

  Future<void> _handleHomeRetryPinRequest(PendingPinRequest req) async {
    if (_busyPinRequestIds.contains(req.requestId)) return;
    setState(() => _busyPinRequestIds.add(req.requestId));
    try {
      await PinRequestService.instance.retryPinRequest(req.requestId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Address request re-sent!')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not retry request: $e')),
      );
    } finally {
      if (mounted) setState(() => _busyPinRequestIds.remove(req.requestId));
    }
  }

  Widget _buildOutboundPinRequestBanner(PendingPinRequest req) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isTimedOut = req.isTimedOut;
    final isBusy = _busyPinRequestIds.contains(req.requestId);
    final isImmersive = _mapInteractionController.isImmersive;

    return AnimatedSlide(
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
      offset: isImmersive ? const Offset(0, 1.5) : Offset.zero,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 220),
        opacity: isImmersive ? 0.0 : 1.0,
        child: IgnorePointer(
          ignoring: isImmersive,
          child: Container(
            key: Key('home_pending_pin_card_${req.requestId}'),
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: cs.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isTimedOut
                    ? cs.error.withValues(alpha: 0.45)
                    : _brandAmber.withValues(alpha: 0.65),
                width: 1.4,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.10),
                  blurRadius: 12,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: isTimedOut
                            ? cs.errorContainer
                            : _brandAmber.withValues(alpha: 0.16),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        isTimedOut
                            ? Icons.timer_off_rounded
                            : Icons.pin_drop_rounded,
                        size: 18,
                        color: isTimedOut
                            ? cs.onErrorContainer
                            : const Color(0xFFB78103),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            isTimedOut
                                ? 'Address Request Timed Out'
                                : 'Waiting for ${req.targetPhone} to confirm address...',
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.bold,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            isTimedOut
                                ? 'Your receiver/sender could not confirm the address request in time.'
                                : '${req.orderTypeLabel} • ${_outboundPinRequests.length > 1 ? "${_outboundPinRequests.length} active • " : ""}Tap to track or share link',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!isTimedOut)
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: _brandAmber.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          _formatPinCountdown(req),
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF9A6700),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                if (isTimedOut)
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          key: const Key('home_pin_timeout_cancel_btn'),
                          onPressed: isBusy
                              ? null
                              : () => _handleHomeCancelPinRequest(req),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: cs.error,
                          ),
                          child: const Text('Cancel'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: FilledButton.icon(
                          key: const Key('home_pin_timeout_retry_btn'),
                          onPressed: isBusy
                              ? null
                              : () => _handleHomeRetryPinRequest(req),
                          icon: isBusy
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.refresh_rounded, size: 18),
                          label: const Text('Retry Request'),
                        ),
                      ),
                    ],
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      FilledButton.tonalIcon(
                        key: const Key('home_pin_share_btn'),
                        onPressed: isBusy
                            ? null
                            : () {
                                final msg =
                                    'Hi! I requested your location on SeSe Ride so a driver can be dispatched automatically. '
                                    'Tap this link within ${req.holdTimeoutMinutes} minutes to share your pin: ${req.shareUrl}';
                                Share.share(msg,
                                    subject: 'Share your SeSe location');
                              },
                        icon: const Icon(Icons.share_rounded, size: 16),
                        label: const Text('Share Link'),
                      ),
                      OutlinedButton(
                        key: const Key('home_pin_details_btn'),
                        onPressed: isBusy
                            ? null
                            : () {
                                Navigator.of(context).push(
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        PinRequestConfirmationScreen(
                                      requestId: req.requestId,
                                      shareUrl: req.shareUrl,
                                      targetPhone: req.targetPhone,
                                      holdTimeoutMinutes:
                                          req.holdTimeoutMinutes,
                                      recipientRegistered:
                                          (req.targetUserId ?? '').isNotEmpty,
                                    ),
                                  ),
                                );
                              },
                        child: const Text('View Details'),
                      ),
                      TextButton(
                        key: const Key('home_pin_cancel_btn'),
                        onPressed: isBusy
                            ? null
                            : () => _handleHomeCancelPinRequest(req),
                        style: TextButton.styleFrom(foregroundColor: cs.error),
                        child: Text(isBusy ? 'Cancelling…' : 'Cancel Request'),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  int _activePillIndex = 0;

  Widget _buildMultiActiveTripFloatingPills(List<ActiveTrip> activeTrips) {
    if (_activePillIndex >= activeTrips.length) {
      _activePillIndex = 0;
    }
    final currentTrip = activeTrips[_activePillIndex];
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildActiveTripFloatingPill(currentTrip),
        const SizedBox(height: 4),
        Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: (isDark ? Colors.black : Colors.white).withValues(alpha: 0.85),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.amber.shade700.withValues(alpha: 0.5)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  onTap: () {
                    setState(() {
                      _activePillIndex =
                          (_activePillIndex - 1 + activeTrips.length) %
                              activeTrips.length;
                    });
                  },
                  child: const Icon(Icons.arrow_left, size: 18),
                ),
                Text(
                  '${_activePillIndex + 1} of ${activeTrips.length} active',
                  style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold),
                ),
                GestureDetector(
                  onTap: () {
                    setState(() {
                      _activePillIndex =
                          (_activePillIndex + 1) % activeTrips.length;
                    });
                  },
                  child: const Icon(Icons.arrow_right, size: 18),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildActiveTripFloatingPill(ActiveTrip trip) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    final isSearching = trip.status == TripStatus.searchingDriver ||
        trip.status == TripStatus.waitingForAcceptance ||
        trip.status == TripStatus.bidding ||
        trip.status == TripStatus.marketplaceOpen ||
        trip.status == TripStatus.driverPinged;

    final String statusText;
    final Color badgeColor;
    if (trip.isDropoffApprovalPending ||
        trip.status == TripStatus.pendingCustomerApproval) {
      statusText = 'Confirmation Needed';
      badgeColor = const Color(0xFFD97706);
    } else {
      switch (trip.status) {
        case TripStatus.driverAccepted:
        case TripStatus.driverArriving:
          statusText = 'Driver En Route';
          badgeColor = const Color(0xFF2E7D32); // green
          break;
        case TripStatus.driverArrived:
          statusText = 'Driver Arrived';
          badgeColor = const Color(0xFF2E7D32);
          break;
        case TripStatus.inProgress:
          statusText = 'Trip In Progress';
          badgeColor = const Color(0xFF1976D2); // blue
          break;
        case TripStatus.returnedToCustomer:
        case TripStatus.expired:
          statusText = 'Order Returned • Tap to recover';
          badgeColor = const Color(0xFFF59E0B);
          break;
        case TripStatus.needsCustomerAction:
          statusText = 'Action Needed: Boost Fare';
          badgeColor = Colors.orange.shade800;
          break;
        case TripStatus.cancelledWaitingCashSettlement:
          statusText = 'Trip Cancelled • Cash Due';
          badgeColor = Colors.red.shade700;
          break;
        case TripStatus.searchingDriver:
        default:
          statusText = 'Searching for driver...';
          badgeColor = const Color(0xFFE5A93C); // gold/amber
          break;
      }
    }

    return Material(
      key: const Key('active_trip_sync_pill'),
      elevation: 6,
      borderRadius: BorderRadius.circular(30),
      color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
      child: InkWell(
        borderRadius: BorderRadius.circular(30),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => LiveTripScreen(
                tripId: trip.tripId,
                repository: _tripRepo,
              ),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isSearching) ...[
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFE5A93C)),
                  ),
                ),
                const SizedBox(width: 8),
              ] else ...[
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: badgeColor,
                    boxShadow: [
                      BoxShadow(
                        color: badgeColor.withValues(alpha: 0.5),
                        blurRadius: 6,
                        spreadRadius: 2,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Icon(
                trip.serviceType == 'send_item' ||
                        trip.serviceType == 'receive_item'
                    ? Icons.local_shipping
                    : Icons.directions_car,
                size: 16,
                color: _brandAmber,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  statusText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                    fontSize: 12.5,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                'Track',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  color: isDark
                      ? const Color(0xFFFFD54F)
                      : const Color(0xFFB78103),
                ),
              ),
              const Icon(
                Icons.arrow_forward_ios_rounded,
                size: 12,
                color: Color(0xFFB78103),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActionSheet() {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final sheetBg = theme.colorScheme.surface;
    final handleColor = isDark ? Colors.grey.shade700 : Colors.grey.shade300;
    final isImmersive = _mapInteractionController.isImmersive;

    return AnimatedSlide(
      duration: const Duration(milliseconds: 320),
      curve: Curves.easeOutCubic,
      offset: isImmersive ? const Offset(0, 0.78) : Offset.zero,
      child: GestureDetector(
        onVerticalDragUpdate: (details) {
          if (details.primaryDelta != null && details.primaryDelta! < -5) {
            _mapInteractionController.restoreUI();
          } else if (details.primaryDelta != null && details.primaryDelta! > 5) {
            _mapInteractionController.notifyInteractionStarted(
              currentLat: _position.latitude,
              currentLng: _position.longitude,
            );
          }
        },
        child: Container(
          decoration: BoxDecoration(
            color: sheetBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            boxShadow: [
              BoxShadow(
                color: isDark ? Colors.black54 : Colors.black12,
                blurRadius: 12,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          // 16px gutters so the action cards span edge-to-edge on phones.
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                onTap: () {
                  if (isImmersive) {
                    _mapInteractionController.restoreUI();
                  } else {
                    _mapInteractionController.notifyInteractionStarted(
                      currentLat: _position.latitude,
                      currentLng: _position.longitude,
                    );
                  }
                },
                child: Container(
                  color: Colors.transparent,
                  padding:
                      const EdgeInsets.symmetric(vertical: 4, horizontal: 24),
                  child: Center(
                    child: Container(
                      width: 56,
                      height: 5,
                      decoration: BoxDecoration(
                        color: handleColor,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: _ActionCard(
                        icon: const VehicleIllustration(
                          art: VehicleArt.bookRide,
                          height: 44,
                        ),
                        title: 'Book Ride',
                        subtitle: "Let's get moving",
                        onTap: () =>
                            _openBooking(modeIndex: 1, title: 'Book a Ride'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _ActionCard(
                        icon: const VehicleIllustration(
                          art: VehicleArt.packageSend,
                          height: 44,
                        ),
                        title: 'Send Item',
                        subtitle: 'Courier delivery',
                        onTap: () =>
                            _openBooking(modeIndex: 0, title: 'Send Item'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _ActionCard(
                        icon: const VehicleIllustration(
                          art: VehicleArt.packageReceive,
                          height: 44,
                        ),
                        title: 'Receive Item',
                        subtitle: 'Package pickup',
                        onTap: () => _openBooking(
                          modeIndex: 0,
                          title: 'Receive Item',
                          isReceiving: true,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    ),
  ),
);
  }
}

class _ActionCard extends StatelessWidget {
  final Widget icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _ActionCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final cardBg = isDark
        ? theme.colorScheme.surfaceContainerHighest
        : const Color(0xFFF1F5F9);
    final textColor = theme.colorScheme.onSurface;
    final subtitleColor = theme.textTheme.bodySmall?.color ?? Colors.grey;

    return Material(
      color: cardBg,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 8),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              icon,
              const SizedBox(height: 12),
              Text(
                title,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: textColor,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 12,
                  color: subtitleColor,
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
