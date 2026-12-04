import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gmaps;
import 'package:google_maps_flutter_android/google_maps_flutter_android.dart'
    show AndroidMapRenderer, GoogleMapsFlutterAndroid;
import 'package:google_maps_flutter_platform_interface/google_maps_flutter_platform_interface.dart'
    show GoogleMapsFlutterPlatform;
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';

import 'osm_map_view.dart';
import 'google_style_map_overlay.dart';
import 'map_marker_icon_cache.dart';

// Re-export the shared data types so screens only need to import map_provider.dart.
export 'osm_map_view.dart' show SeSeMapController, MapPin, MapRoute, MapRecenterButton;
export 'map_marker_icon_cache.dart' show MapMarkerIconCache, MapVehicleKind;

/// Map rendering context. Documents surface intent across the app lifecycle.
enum MapContext {
  /// Address search, location selection, static previews, idle driver
  /// positioning, initial customer browsing.
  browsing,

  /// Driver home canvas while online but trip-free.
  idlePositioning,

  /// Customer real-time driver tracking after an order is placed.
  activeTrip,

  /// Live GPS marker movement during a trip.
  realtimeTracking,

  /// Driver in-app turn-by-turn cockpit.
  inAppNavigation,
}

/// Which tile renderer a surface uses.
///
/// Provider priority: [googleMaps] → [mapbox], or [unconfigured] when no
/// active API key/token is configured in SeseHub.
enum MapProvider {
  googleMaps,
  mapbox,
  unconfigured,
}

/// Map Provider Architecture Strategy.
///
/// Dynamically resolves renderer based on [MapConfigController] state.
/// Fallback chain: **Google Maps → Mapbox → Google Maps (PAYG)**.
///
/// Per-feature Hub pins ([MapFeature]) override the global chain for their
/// feature area: navigation cockpit, live tracking, geocoding (service
/// layer), and backend routing each resolve independently.
abstract final class MapProviderPolicy {
  /// Maps a rendering context to its Hub feature slot. Browsing/idle
  /// surfaces follow the global chain (`null`); trip surfaces resolve
  /// their dedicated slot.
  static MapFeature? featureForContext(MapContext context) {
    switch (context) {
      case MapContext.inAppNavigation:
        return MapFeature.navigation;
      case MapContext.activeTrip:
      case MapContext.realtimeTracking:
        return MapFeature.tracking;
      case MapContext.browsing:
      case MapContext.idlePositioning:
        return null;
    }
  }

  /// Resolves the renderer. Respects [MapConfigController.instance]
  /// active-key and forced-provider policy.
  static MapProvider resolve(
    MapContext context, {
    String? activeMapProvider,
    GlobalMapConfig? mapConfig,
    MapFeature? feature,
  }) {
    final slot = feature ?? featureForContext(context);
    final effectiveType = slot != null
        ? MapConfigController.instance.providerTypeForFeatureOrNull(slot)
        : MapConfigController.instance.effectiveProviderTypeOrNull;

    switch (effectiveType) {
      case MapProviderType.google:
        return MapProvider.googleMaps;
      case MapProviderType.mapbox:
        return MapProvider.mapbox;
      case null:
        return MapProvider.unconfigured;
    }
  }

  /// Resolves the best lightweight renderer for embedded map surfaces while
  /// respecting the active primary provider (Google Maps vs. Mapbox) and
  /// active-key availability.
  static MapProvider resolveEmbedded() {
    final effective = MapConfigController.instance.effectiveProviderTypeOrNull;
    switch (effective) {
      case MapProviderType.google:
        return MapProvider.googleMaps;
      case MapProviderType.mapbox:
        return MapProvider.mapbox;
      case null:
        return MapProvider.unconfigured;
    }
  }
}

/// Pre-warms the native Android Google Maps SDK renderer once per process.
///
/// Prevents a cold-start race where the very first [GoogleMap] AndroidViewSurface
/// mounts before Play Services finishes loading the dynamic maps renderer,
/// leaving the canvas cream/blank until an app restart.
abstract final class GoogleMapsRendererWarmup {
  static bool _ready = kIsWeb || defaultTargetPlatform != TargetPlatform.android;
  static Future<void>? _inFlight;

  /// Reactive readiness notifier so any mounted [_GoogleMapBranch] transitions
  /// immediately from the loading placeholder to the live native map canvas
  /// once the Play Services renderer initializes.
  static final ValueNotifier<bool> readyNotifier = ValueNotifier<bool>(_ready);

  /// Synchronous readiness flag; true once warmed or on non-Android/test hosts.
  static bool get isRendererReady =>
      _ready ||
      SeseUniversalMap.debugTileProviderOverride != null ||
      OsmMapView.debugTileProviderOverride != null;

  static Future<void> ensureInitialized() {
    if (isRendererReady) {
      if (!readyNotifier.value) readyNotifier.value = true;
      return Future<void>.value();
    }
    return _inFlight ??= _warm();
  }

  static Future<void> _warm() async {
    try {
      final mapsImplementation = GoogleMapsFlutterPlatform.instance;
      if (mapsImplementation is GoogleMapsFlutterAndroid) {
        mapsImplementation.useAndroidViewSurface = true;
        await mapsImplementation
            .initializeWithRenderer(AndroidMapRenderer.latest)
            .timeout(const Duration(milliseconds: 1800));
      }
    } catch (e) {
      // Throws PlatformException("Renderer already initialized") if already
      // active; either way the native renderer is safe to mount.
      debugPrint('GoogleMapsRendererWarmup info: $e');
    } finally {
      _ready = true;
      readyNotifier.value = true;
    }
  }
}

/// Google Play Services presence probe (Android only).
///
/// Backed by `MainActivity` (`GoogleApiAvailability` via reflection).
/// Cached per process; fail-open (`true`) on iOS, tests, and any channel
/// failure so GMS devices never change behavior.
abstract final class GmsAvailability {
  static const _channel =
      MethodChannel('com.sesetech.sese_ride/gms_availability');

  static Future<bool>? _cached;
  static bool? _cachedValue;

  /// Test seam: force a fixed answer.
  @visibleForTesting
  static bool? debugOverride;

  /// Synchronously returns whether GMS is available (defaults to true so Google Maps renders instantly).
  static bool? get isAvailableSync {
    if (debugOverride != null) return debugOverride;
    if (_cachedValue != null) return _cachedValue;
    return true; // Optimistic default for synchronous initial frame render
  }

  static Future<bool> isAvailable() {
    final forced = debugOverride;
    if (forced != null) return Future.value(forced);
    return _cached ??= _check();
  }

  /// Re-probes Play Services if a prior check has not resolved `true`.
  static Future<bool> recheckIfNeeded() {
    if (_cachedValue == true || debugOverride != null) {
      return isAvailable();
    }
    _cached = null;
    return isAvailable();
  }

  static Future<bool> _check() async {
    if (!Platform.isAndroid) {
      _cachedValue = true;
      return true;
    }

    try {
      final available = await _channel.invokeMethod<bool>('isAvailable') ?? true;
      _cachedValue = available;
      return available;
    } catch (e) {
      debugPrint('GmsAvailability check error: $e');
      _cachedValue = true; // Fail-open so standard Android devices default to true
      return true;
    }
  }
}

/// Non-intrusive warning banner displayed when a map provider degrades and
/// gracefully falls back to a secondary or tertiary provider.
class MapFallbackBanner extends StatelessWidget {
  final String message;
  final VoidCallback? onDismiss;

  const MapFallbackBanner({
    super.key,
    required this.message,
    this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 12,
      left: 12,
      right: 12,
      child: Material(
        key: const Key('map_fallback_banner'),
        color: Colors.amber.shade900.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(8),
        elevation: 4,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              const Icon(Icons.warning_amber_rounded, color: Colors.white, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (onDismiss != null)
                InkWell(
                  onTap: onDismiss,
                  borderRadius: BorderRadius.circular(12),
                  child: const Padding(
                    padding: EdgeInsets.all(4),
                    child: Icon(Icons.close, color: Colors.white70, size: 16),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Unified, policy-aware map view: the single reusable wrapper widget that
/// 100% of screens, modals, search sheets, and pin-drop pickers must use.
///
/// Dynamically synchronizes with [MapConfigController.instance].
/// Seamlessly handles Google Maps and Mapbox engines with automatic
/// cascading degradation and graceful fallbacks.
///
/// ## Provider fallback chain
/// **Google Maps (Free Tier) → Mapbox (Free Buffer) → Google Maps (PAYG)**
///
/// ## Cold-start & mid-trip protection
/// Trip contexts ([MapContext.activeTrip], [MapContext.realtimeTracking],
/// [MapContext.inAppNavigation]) snapshot the map config at widget creation
/// and resolve their renderer from that snapshot for their whole lifetime —
/// Hub edits, fallback trips, and circuit events never tear down or swap
/// the engine mid-trip. Provider changes take effect on those surfaces at
/// the next fresh widget creation (cold start of the trip screen).
///
/// ## Mandatory features present on every map surface
/// - Live blue dot GPS indicator ([showMyLocation] = true recommended).
/// - One-touch camera recenter FAB ([showRecenterFab] + [onRecenterTap]).
/// - Optional Google-style overlay ([showCenterBlueDot] + recenter FAB):
///   fixed center blue-dot indicator with a bottom-right target button.
/// - Full gesture controls: pinch-zoom, pan, 360° rotation on both renderers.
class SeseUniversalMap extends StatefulWidget {
  /// Host hook registered by `main.dart` to re-fetch & inject map credentials
  /// after authentication or when retrying from an unconfigured map state.
  static Future<void> Function({bool force})? onRefreshCredentials;

  /// Rendering context driving [MapProviderPolicy.resolve].
  final MapContext mapContext;

  /// Explicit Hub feature slot override. Defaults to the slot for
  /// [mapContext] ([MapProviderPolicy.featureForContext]): navigation for
  /// the cockpit, tracking for live-trip surfaces, global chain otherwise.
  final MapFeature? feature;

  /// Camera controller. Create one per screen and keep it in state.
  final SeSeMapController mapController;

  /// Initial camera center. Applies once, at creation.
  final LatLng initialCenter;

  /// Initial zoom level (~0–21 for Google, ~0–19 for tile providers).
  final double initialZoom;

  /// Point markers (build with [OsmMapView.pin]).
  final List<MapPin> markers;

  /// Route lines (build with [OsmMapView.route]).
  final List<MapRoute> polylines;

  /// Optional override for dark map tiles / dark style.
  final bool? isDarkOverride;

  /// Optional path to a local `.mbtiles` file for offline tile serving.
  final String? localMbtilePath;

  /// When true, renders the native blue-dot GPS indicator on Google Maps and
  /// passes the flag to tile-based renderers so the parent can supply a
  /// [Colors.blue]-coloured [MapPin] at the user's GPS position.
  final bool showMyLocation;

  /// Live user fix for the raster-engine blue dot (see `OsmMapView`
  /// `userLocation`). The native Google dot tracks the OS location on its
  /// own; Mapbox needs this fix per GPS tick or the dot sits on a
  /// stale coordinate while the camera moves. Null falls back to
  /// [initialCenter] (previous behavior).
  final LatLng? userLocation;

  /// When true, Google's built-in recenter button is enabled.
  /// Prefer [showRecenterFab] for cross-provider consistency.
  final bool myLocationButtonEnabled;

  /// When true, overlays the unified [MapRecenterButton] FAB at bottom-right.
  /// [onRecenterTap] must be provided for the button to function.
  final bool showRecenterFab;

  /// Callback for the recenter FAB tap. Typically calls [mapController.move]
  /// with the user's current GPS position.
  final VoidCallback? onRecenterTap;

  /// Optional bottom positioning offset for the recenter FAB (defaults to 16).
  final double? recenterBottom;

  /// Optional right positioning offset for the recenter FAB (defaults to 16).
  final double? recenterRight;

  /// Optional Key for testing the recenter FAB (defaults to const Key('recenter_button')).
  final Key? recenterKey;

  /// Camera move callback (called continuously during panning/zooming).
  final void Function(LatLng center)? onCameraMove;

  /// Debounced camera idle callback (called after movement settles).
  final void Function(LatLng center)? onCameraIdle;

  /// Map tap listener.
  final void Function(LatLng point)? onTap;

  /// When true, displays an exact fixed center-pin overlay for location picking.
  final bool showCenterPin;

  /// Color of the center-pin overlay (defaults to red).
  final Color? centerPinColor;

  /// Optional label badge displayed above the center pin (e.g. "Pickup Point").
  final String? centerPinLabel;

  /// Whether to show the graceful fallback warning banner if the primary provider fails.
  final bool showFallbackBanner;

  /// When true, renders the Google-style overlay center blue-dot indicator
  /// (fixed at the map center; see [GoogleStyleMapOverlay]). Pair with
  /// [showRecenterFab] for the full Google Maps overlay standard.
  final bool showCenterBlueDot;

  /// Optional interaction controller for immersive full-screen map autohide and sheet collapse.
  final MapInteractionController? interactionController;

  /// Optional callback invoked when user interaction begins on any active map canvas.
  final VoidCallback? onInteractionStarted;

  /// Optional callback invoked when user interaction ends on any active map canvas.
  final VoidCallback? onInteractionEnded;

  /// When non-null, explicitly overrides provider selection.
  /// Used by preview sheets and nested modals to prevent creating duplicate
  /// native Google Map PlatformViews on top of the background map canvas.
  final MapProvider? preferredProvider;

  /// Bottom padding applied to the Google Maps viewport so camera operations
  /// (follow, fit-points, recenter) treat the visible area above the bottom
  /// sheet as the usable map canvas. Set this to the current bottom sheet
  /// height in pixels so the driver's position marker stays centered in the
  /// visible region rather than hidden behind the sheet.
  ///
  /// Only applied to the Google Maps branch; OSM/raster engines use the
  /// [SeSeMapController] camera helpers which accept explicit padding.
  final double mapBottomPadding;

  /// Top padding applied to the viewport so the camera and map controls clear
  /// the top navigation instruction banner.
  final double mapTopPadding;

  /// Driver's real-time heading/bearing (0–360° clockwise from north).
  /// Passed to navigation camera updates and NAV arrow rotation.
  final double? userBearing;

  /// Whether turn-by-turn navigation mode (Heading-Up tracking and lower-middle
  /// camera anchor) is active.
  final bool isNavigationMode;

  /// Test seam: when set, renders a placeholder map without network tiles.
  static Object? get debugTileProviderOverride {
    assert(!kReleaseMode || OsmMapView.debugTileProviderOverride == null, 'FATAL: debugTileProviderOverride active in release build');
    return OsmMapView.debugTileProviderOverride;
  }
  static set debugTileProviderOverride(Object? val) {
    assert(!kReleaseMode || val == null, 'FATAL: debugTileProviderOverride active in release build');
    OsmMapView.debugTileProviderOverride = val;
  }

  const SeseUniversalMap({
    super.key,
    this.mapContext = MapContext.browsing,
    this.feature,
    required this.mapController,
    required this.initialCenter,
    this.initialZoom = 15.0,
    this.markers = const [],
    this.polylines = const [],
    this.isDarkOverride,
    this.localMbtilePath,
    this.showMyLocation = false,
    this.userLocation,
    this.myLocationButtonEnabled = false,
    this.showRecenterFab = false,
    this.onRecenterTap,
    this.recenterBottom,
    this.recenterRight,
    this.recenterKey,
    this.onCameraMove,
    this.onCameraIdle,
    this.onTap,
    this.showCenterPin = false,
    this.centerPinColor,
    this.centerPinLabel,
    this.showFallbackBanner = false,
    this.showCenterBlueDot = false,
    this.interactionController,
    this.onInteractionStarted,
    this.onInteractionEnded,
    this.preferredProvider,
    this.mapBottomPadding = 0.0,
    this.mapTopPadding = 0.0,
    this.userBearing,
    this.isNavigationMode = false,
  });

  /// Builds a colored map pin marker at [point].
  static MapPin pin({
    required LatLng point,
    required Color color,
    String? id,
    String? label,
    String? avatarUrl,
    String? avatarName,
    double? bearing,
  }) {
    return OsmMapView.pin(
      point: point,
      color: color,
      id: id,
      label: label,
      avatarUrl: avatarUrl,
      avatarName: avatarName,
      bearing: bearing,
    );
  }

  /// Builds a route polyline through [points].
  static MapRoute route({
    required List<LatLng> points,
    Color color = Colors.orangeAccent,
    int width = 4,
    String id = 'route',
    bool isDashed = false,
  }) {
    return OsmMapView.route(
      points: points,
      color: color,
      width: width,
      id: id,
      isDashed: isDashed,
    );
  }

  @override
  State<SeseUniversalMap> createState() => _SeseUniversalMapState();
}

/// Backwards-compatible alias for [SeseUniversalMap].
typedef SeSeMapView = SeseUniversalMap;

class _SeseUniversalMapState extends State<SeseUniversalMap>
    with WidgetsBindingObserver {
  bool _bannerDismissed = false;

  /// Cold-start snapshot: trip contexts freeze the engine config at creation
  /// so Hub edits can never tear down the native view mid-trip. Non-trip
  /// surfaces stay live (null snapshot → resolve from the notifier).
  GlobalMapConfig? _frozenConfig;

  /// Tracks the last provider recorded for this map session so we increment
  /// live Firestore usage counters once per session/engine switch.
  MapProvider? _lastRecordedProvider;

  bool get _isInTestEnv =>
      SeseUniversalMap.debugTileProviderOverride != null ||
      OsmMapView.debugTileProviderOverride != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.interactionController != null) {
      widget.mapController.interactionController = widget.interactionController;
    }
    if (_isTripContext(widget.mapContext)) {
      _frozenConfig = MapConfigController.instance.snapshotConfig();
    }
    if (GmsAvailability.isAvailableSync == null) {
      // ignore: discarded_futures
      GmsAvailability.isAvailable().then((_) {
        if (mounted) setState(() {});
      });
    }
    if (!MapConfigController.instance.currentConfig.hasAnyValidProvider &&
        !_isInTestEnv) {
      // ignore: discarded_futures
      _triggerCredentialsRefresh(force: false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        !MapConfigController.instance.currentConfig.hasAnyValidProvider &&
        !_isInTestEnv) {
      // ignore: discarded_futures
      _triggerCredentialsRefresh(force: true);
    }
  }

  Future<void> _triggerCredentialsRefresh({bool force = true}) async {
    if (_isInTestEnv) return;
    if (GmsAvailability.isAvailableSync != true) {
      await GmsAvailability.recheckIfNeeded();
    }
    final hostRefresh = SeseUniversalMap.onRefreshCredentials;
    if (hostRefresh != null) {
      await hostRefresh(force: force);
    } else {
      await MapConfigController.instance.refreshCredentials(force: force);
    }
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant SeseUniversalMap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.interactionController != oldWidget.interactionController) {
      widget.mapController.interactionController = widget.interactionController;
    }
    if (!oldWidget.showMyLocation && widget.showMyLocation) {
      // Location permission was just granted: ensure renderer & credentials are ready,
      // then immediately recenter on live position without requiring restart.
      if (!_isInTestEnv) {
        // ignore: discarded_futures
        GoogleMapsRendererWarmup.ensureInitialized();
        if (!MapConfigController.instance.currentConfig.hasAnyValidProvider) {
          // ignore: discarded_futures
          _triggerCredentialsRefresh(force: true);
        }
      }
      // Defer recenterTo until after build/didUpdateWidget so onFollowingChanged
      // listeners never call setState() during the build phase.
      final recenterTarget = widget.userLocation ?? widget.initialCenter;
      final recenterZoom = widget.initialZoom;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        // ignore: discarded_futures
        widget.mapController.recenterTo(recenterTarget, recenterZoom);
      });
    }
    // GPS follow: while the user hasn't grabbed the map, each fresh fix
    // re-centers the camera on the live dot (zoom untouched). A manual pan
    // clears `isFollowingUser` (see gesture hooks below), so tracking
    // resumes only via the recenter button — exploration never fights GPS.
    final fix = widget.userLocation;
    if (fix != null &&
        fix != oldWidget.userLocation &&
        widget.mapController.isFollowingUser) {
      if (widget.isNavigationMode ||
          widget.mapContext == MapContext.realtimeTracking ||
          widget.mapContext == MapContext.inAppNavigation) {
        // ignore: discarded_futures
        widget.mapController.followToBottomCenter(
          fix,
          zoom: 17.8,
          bearing: widget.userBearing,
          tilt: 48.0,
        );
      } else {
        // ignore: discarded_futures
        widget.mapController.followTo(fix);
      }
    }
  }

  /// Camera-move fan-out for the native Google branch. `google_maps_flutter`
  /// reports no gesture flag, so moves landing inside a programmatic window
  /// (recenter / fit / follow animations) are programmatic; anything else is
  /// the user's hand — which frees the camera from the GPS stream.
  void _handleGoogleCameraMove(LatLng center) {
    if (widget.mapController.isUserTouching &&
        !widget.mapController.isInProgrammaticWindow) {
      widget.mapController.handleUserGesture(
        lat: center.latitude,
        lng: center.longitude,
      );
      widget.onInteractionStarted?.call();
    }
    widget.onCameraMove?.call(center);
  }

  /// Trip contexts whose engine must never swap mid-session.
  static bool _isTripContext(MapContext context) =>
      context == MapContext.activeTrip ||
      context == MapContext.realtimeTracking ||
      context == MapContext.inAppNavigation;

  void _handleTileError() {
    // Tile errors on raster branches are logged.
    debugPrint('SeseUniversalMap: Tile load error on raster branch.');
  }

  void _handleGoogleTileError() {
    // Forwards each Google tile error to the circuit breaker.
    // After 10 consecutive errors the circuit trips and Google is bypassed.
    MapConfigController.instance.recordGoogleTileError();
  }

  @override
  Widget build(BuildContext context) {
    final gmsOk = GmsAvailability.isAvailableSync ?? (!Platform.isAndroid);
    return ListenableBuilder(
      listenable: Listenable.merge([
        MapConfigController.instance.configNotifier,
        MapConfigController.instance.isRefreshingCredentialsNotifier,
        GoogleMapsRendererWarmup.readyNotifier,
      ]),
      builder: (context, _) {
        final liveConfig = MapConfigController.instance.configNotifier.value;
        final isDark = widget.isDarkOverride ??
            Theme.of(context).brightness == Brightness.dark;

        // Frozen trip snapshot wins when present; everything else
        // follows the live Hub config. Markers/camera always come from
        // widget props, so freezing the ENGINE never freezes the data.
        final mapConfig = _frozenConfig ?? liveConfig;

            var targetProvider = widget.preferredProvider ??
                MapProviderPolicy.resolve(
                  widget.mapContext,
                  mapConfig: mapConfig,
                  feature: widget.feature,
                );

            bool isFallbackActive = false;
            String fallbackMessage = 'Connecting map service...';
            String unconfiguredReason =
                'Map service is initializing. Please check your connection.';
            final ctrl = MapConfigController.instance;
            final isForced = mapConfig.isForcedMode;

            // ── Strict Forced / Active-Key Guard ─────────────────────────────
            if (targetProvider == MapProvider.googleMaps) {
              if (!mapConfig.hasValidGoogleKey) {
                if (!isForced &&
                    mapConfig.hasValidMapboxToken &&
                    !ctrl.isMapboxFallbackActive) {
                  targetProvider = MapProvider.mapbox;
                  isFallbackActive = true;
                  fallbackMessage = 'Connecting map service...';
                } else {
                  targetProvider = MapProvider.unconfigured;
                  unconfiguredReason =
                      'Map service is initializing. Please check your connection.';
                }
              } else if (!gmsOk) {
                if (!isForced &&
                    mapConfig.hasValidMapboxToken &&
                    !ctrl.isMapboxFallbackActive) {
                  targetProvider = MapProvider.mapbox;
                  isFallbackActive = true;
                  fallbackMessage = 'Connecting map service...';
                } else {
                  targetProvider = MapProvider.unconfigured;
                  unconfiguredReason =
                      'Map service is initializing. Please check your connection.';
                }
              } else if (!isForced &&
                  ctrl.isGoogleFallbackActive &&
                  mapConfig.hasValidMapboxToken &&
                  !ctrl.isMapboxFallbackActive) {
                targetProvider = MapProvider.mapbox;
                isFallbackActive = true;
                fallbackMessage = 'Connecting map service...';
              }
            } else if (targetProvider == MapProvider.mapbox) {
              if (!mapConfig.hasValidMapboxToken) {
                if (!isForced && mapConfig.hasValidGoogleKey && gmsOk) {
                  targetProvider = MapProvider.googleMaps;
                  isFallbackActive = true;
                  fallbackMessage = 'Connecting map service...';
                } else {
                  targetProvider = MapProvider.unconfigured;
                  unconfiguredReason =
                      'Map service is initializing. Please check your connection.';
                }
              } else if (!isForced &&
                  ctrl.isMapboxFallbackActive &&
                  mapConfig.hasValidGoogleKey &&
                  gmsOk) {
                targetProvider = MapProvider.googleMaps;
                isFallbackActive = true;
                fallbackMessage = 'Connecting map service...';
              }
            }

            final currentEngine = targetProvider.name;
            final providerKey = targetProvider == MapProvider.googleMaps
                ? 'google_maps_${mapConfig.normalizedProvider}'
                : currentEngine;

            final Widget mapCanvas;

            // Deduplicate markers to prevent collision and overlapping blue-dot markers
            final isGoogleBranch = targetProvider == MapProvider.googleMaps;
            final baseMarkers = widget.markers.where((m) {
              final id = m.id.toLowerCase();
              final isUserLocationId = id == 'live_user_blue_dot' ||
                  id == 'user_location' ||
                  id == 'my_location' ||
                  id == 'current_location';
              if (isGoogleBranch && widget.showMyLocation && isUserLocationId) {
                return false;
              }
              if (!isGoogleBranch && isUserLocationId) {
                return false;
              }
              return true;
            }).toList();

            if (targetProvider == MapProvider.unconfigured) {
              if ((!ctrl.hasReceivedSnapshot ||
                      ctrl.isRefreshingCredentialsNotifier.value) &&
                  !_isInTestEnv) {
                mapCanvas = _MapInitializingView(isDark: isDark);
              } else {
                mapCanvas = _MapUnconfiguredView(
                  isDark: isDark,
                  reason: unconfiguredReason,
                  onRetry: _isInTestEnv
                      ? null
                      : () => _triggerCredentialsRefresh(force: true),
                );
              }
            } else if (OsmMapView.debugTileProviderOverride != null) {
              mapCanvas = Container(
                color:
                    isDark ? const Color(0xFF1E1E1E) : const Color(0xFFE5E3DF),
              );
            } else {
              if (_lastRecordedProvider != targetProvider) {
                _lastRecordedProvider = targetProvider;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted) return;
                  MapConfigController.instance.incrementUsage(
                    targetProvider == MapProvider.googleMaps
                        ? MapProviderType.google
                        : MapProviderType.mapbox,
                  );
                });
              }
              if (targetProvider == MapProvider.googleMaps) {
                mapCanvas = _GoogleMapBranch(
                  key: ValueKey('map_branch_$providerKey'),
                  providerKey: providerKey,
                  mapController: widget.mapController,
                  initialCenter: widget.initialCenter,
                  initialZoom: widget.initialZoom,
                  markers: baseMarkers,
                  polylines: widget.polylines,
                  isDarkOverride: widget.isDarkOverride,
                  showMyLocation: widget.showMyLocation,
                  myLocationButtonEnabled: widget.myLocationButtonEnabled,
                  onTileError: _handleGoogleTileError,
                  onCameraMove: _handleGoogleCameraMove,
                  onCameraIdle: widget.onCameraIdle,
                  onTap: widget.onTap,
                  mapBottomPadding: widget.mapBottomPadding,
                  mapTopPadding: widget.mapTopPadding,
                );
              } else {
                // Mapbox rendered via OsmMapView (flutter_map TileLayer)
                final tileUrl = mapConfig.resolveMapboxTileUrl(isDark: isDark);
                if (tileUrl.isEmpty) {
                  mapCanvas = _MapUnconfiguredView(
                    isDark: isDark,
                    reason:
                        'Map service is initializing. Please check your connection.',
                    onRetry: _isInTestEnv
                        ? null
                        : () => _triggerCredentialsRefresh(force: true),
                  );
                } else {
                  // Never inject default blue-dot markers; callers supply custom
                  // customer avatar or driver vehicle markers directly.
                  mapCanvas = OsmMapView(
                    key: ValueKey('map_raster_$currentEngine'),
                    providerKey: currentEngine,
                    mapController: widget.mapController,
                    initialCenter: widget.initialCenter,
                    initialZoom: widget.initialZoom,
                    markers: baseMarkers,
                    polylines: widget.polylines,
                    isDarkOverride: widget.isDarkOverride,
                    localMbtilePath: widget.localMbtilePath,
                    customTileUrlTemplate: tileUrl,
                    showMyLocation: widget.showMyLocation,
                    userLocation: widget.userLocation,
                    onTileError: _handleTileError,
                    onCameraMove: widget.onCameraMove,
                    onCameraIdle: widget.onCameraIdle,
                    onTap: widget.onTap,
                  );
                }
              }
            }

            return Stack(
              children: [
                Positioned.fill(
                  child: Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (_) {
                      widget.mapController.handleInteractionStarted(
                        lat: widget.userLocation?.latitude ??
                            widget.initialCenter.latitude,
                        lng: widget.userLocation?.longitude ??
                            widget.initialCenter.longitude,
                      );
                      widget.onInteractionStarted?.call();
                    },
                    onPointerUp: (_) {
                      widget.mapController.handleInteractionEnded();
                      widget.onInteractionEnded?.call();
                    },
                    onPointerCancel: (_) {
                      widget.mapController.handleInteractionEnded();
                      widget.onInteractionEnded?.call();
                    },
                    child: mapCanvas,
                  ),
                ),

                // ── Center pin overlay ─────────────────────────────────────
                if (widget.showCenterPin)
                  IgnorePointer(
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 24.0),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.centerPinLabel != null &&
                                widget.centerPinLabel!.isNotEmpty)
                              Container(
                                margin: const EdgeInsets.only(bottom: 4),
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: widget.centerPinColor ??
                                      Colors.red.shade700,
                                  borderRadius: BorderRadius.circular(12),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Colors.black26,
                                      blurRadius: 4,
                                      offset: Offset(0, 2),
                                    ),
                                  ],
                                ),
                                child: Text(
                                  widget.centerPinLabel!,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            Icon(
                              Icons.location_pin,
                              size: 40,
                              color:
                                  widget.centerPinColor ?? Colors.red.shade700,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),

                // ── Google-style center blue dot ─────────────────────────────
                // Fixed positional indicator (not the GPS dot).
                // Guard: Only render when showCenterBlueDot is explicitly requested
                // AND showMyLocation is false, preventing duplicate overlapping blue dots
                // with the authoritative GPS tracking dot.
                if (widget.showCenterBlueDot && !widget.showMyLocation)
                  const IgnorePointer(
                    child: GoogleStyleMapOverlay(),
                  ),

                // ── Recenter FAB ───────────────────────────────────────────
                // Shown when [showRecenterFab] is true. Unified across all
                // three providers so the UX is identical regardless of
                // which engine is active.
                if (widget.showRecenterFab && widget.onRecenterTap != null)
                  Positioned(
                    bottom: widget.recenterBottom ?? 180,
                    right: widget.recenterRight ?? 16,
                    child: MapRecenterButton(
                      key: widget.recenterKey ?? const Key('recenter_button'),
                      onTap: widget.onRecenterTap!,
                    ),
                  ),

                // ── Fallback banner ────────────────────────────────────────
                if (widget.showFallbackBanner &&
                    isFallbackActive &&
                    !_bannerDismissed)
                  MapFallbackBanner(
                    message: fallbackMessage,
                    onDismiss: () => setState(() => _bannerDismissed = true),
                  ),
              ],
            );
          },
        );
  }
}

/// Google Maps renderer for [SeseUniversalMap].
class _GoogleMapBranch extends StatefulWidget {
  final SeSeMapController mapController;
  final LatLng initialCenter;
  final double initialZoom;
  final List<MapPin> markers;
  final List<MapRoute> polylines;
  final bool? isDarkOverride;
  final bool showMyLocation;
  final bool myLocationButtonEnabled;

  /// Called on each Google Maps tile load error. Forwarded to the circuit breaker.
  final VoidCallback? onTileError;

  final void Function(LatLng center)? onCameraMove;
  final void Function(LatLng center)? onCameraIdle;
  final void Function(LatLng point)? onTap;

  /// Active provider identifier used to assign unique platform view keys.
  final String? providerKey;

  /// Bottom inset applied to the Google Maps viewport via [GoogleMap.padding].
  /// Keeps the visible camera area above the active bottom sheet so that
  /// [GoogleMap] camera operations (animate, fit-bounds, follow) centre
  /// on the driver's position in the visible strip above the sheet.
  final double mapBottomPadding;

  /// Top inset applied to the Google Maps viewport via [GoogleMap.padding].
  /// Keeps camera operations clear of the top turn-by-turn guidance banner.
  final double mapTopPadding;

  const _GoogleMapBranch({
    super.key,
    required this.mapController,
    required this.initialCenter,
    required this.initialZoom,
    required this.markers,
    required this.polylines,
    required this.isDarkOverride,
    this.showMyLocation = false,
    this.myLocationButtonEnabled = false,
    this.onTileError,
    this.onCameraMove,
    this.onCameraIdle,
    this.onTap,
    this.providerKey,
    this.mapBottomPadding = 0.0,
    this.mapTopPadding = 0.0,
  });

  @override
  State<_GoogleMapBranch> createState() => _GoogleMapBranchState();
}

class _GoogleMapBranchState extends State<_GoogleMapBranch> {
  late LatLng _currentCenter;
  static gmaps.BitmapDescriptor? _navArrowDescriptor;

  @override
  void initState() {
    super.initState();
    _currentCenter = widget.initialCenter;
    _ensureAndroidHybridComposition();
    MapMarkerIconCache.instance.addListener(_onMarkerIconsUpdated);
    final dpr = (ui.PlatformDispatcher.instance.views.firstOrNull?.devicePixelRatio ?? 2.0)
        .clamp(1.0, 3.0);
    unawaited(MapMarkerIconCache.instance.prewarm(dpr));
    if (!GoogleMapsRendererWarmup.isRendererReady) {
      // ignore: discarded_futures
      GoogleMapsRendererWarmup.ensureInitialized().then((_) {
        if (mounted) setState(() {});
      });
    }
    _initNavArrowDescriptor();
  }

  void _onMarkerIconsUpdated() {
    if (mounted) setState(() {});
  }

  Future<void> _initNavArrowDescriptor() async {
    if (_navArrowDescriptor != null) return;
    try {
      // Target: 40 logical pixels on screen.
      // Render at the actual device pixel ratio so the bitmap is crisp on
      // high-DPI displays. Supply imagePixelRatio so Google Maps SDK scales
      // the PNG back to exactly 40 dp regardless of screen density.
      const logicalSize = 40.0;
      final dpr = (ui.PlatformDispatcher.instance.views.firstOrNull?.devicePixelRatio ?? 2.0).clamp(1.0, 3.0);
      final physSize = logicalSize * dpr;

      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final center = Offset(physSize / 2, physSize / 2);
      final radius = physSize / 2 - physSize * 0.08;

      // Drop shadow
      final shadowPaint = Paint()
        ..color = Colors.black38
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, physSize * 0.06);
      canvas.drawCircle(center.translate(0, physSize * 0.03), radius, shadowPaint);

      // Outer white rim
      final borderPaint = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.fill;
      canvas.drawCircle(center, radius, borderPaint);

      // Inner electric blue disc
      final innerPaint = Paint()
        ..color = const Color(0xFF2563EB)
        ..style = PaintingStyle.fill;
      canvas.drawCircle(center, radius - physSize * 0.06, innerPaint);

      // Forward-pointing white navigation arrow (points north / up in the bitmap)
      final path = ui.Path();
      path.moveTo(center.dx, center.dy - radius * 0.55);
      path.lineTo(center.dx + radius * 0.42, center.dy + radius * 0.42);
      path.lineTo(center.dx, center.dy + radius * 0.14);
      path.lineTo(center.dx - radius * 0.42, center.dy + radius * 0.42);
      path.close();

      final arrowPaint = Paint()
        ..color = Colors.white
        ..style = PaintingStyle.fill;
      canvas.drawPath(path, arrowPaint);

      final picture = recorder.endRecording();
      final imgSize = physSize.round();
      final image = await picture.toImage(imgSize, imgSize);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData != null) {
        // imagePixelRatio tells the SDK the logical→physical mapping so the
        // marker renders at exactly logicalSize×logicalSize dp on screen.
        _navArrowDescriptor = gmaps.BitmapDescriptor.bytes(
          byteData.buffer.asUint8List(),
          imagePixelRatio: dpr,
        );
        if (mounted) setState(() {});
      }
    } catch (e) {
      debugPrint('Failed to create nav arrow descriptor: $e');
    }
  }

  @override
  void didUpdateWidget(covariant _GoogleMapBranch oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Note: Live camera tracking is managed authoritatively by [SeseUniversalMapState]
    // via [followTo] to avoid redundant method channel calls and animation queue collisions.
  }

  /// Configures Android Platform View composition mode.
  /// Uses AndroidViewSurface (Hybrid Composition) on Android so Google Maps renders
  /// directly through Android's window surface compositor. This eliminates OpenGL
  /// dequeueBuffer timeouts (-110) on Kirin/Mali devices (e.g. Huawei Mate 20 Pro),
  /// guarantees touch event delivery on the very first frame, and prevents cold-start UI freezes.
  void _ensureAndroidHybridComposition() {
    final mapsPlatform = GoogleMapsFlutterPlatform.instance;
    if (mapsPlatform is GoogleMapsFlutterAndroid) {
      mapsPlatform.useAndroidViewSurface = true;
    }
  }

  @override
  void dispose() {
    MapMarkerIconCache.instance.removeListener(_onMarkerIconsUpdated);
    widget.mapController.detachGoogle();
    super.dispose();
  }

  static double _hueFor(Color color, String? label) {
    if (label == 'NAV' || label == 'NAVIGATION_ARROW') {
      return gmaps.BitmapDescriptor.hueAzure;
    }
    if (label == 'BIKE' ||
        label == 'MOTORCYCLE' ||
        label == 'COURIER' ||
        label == 'DELIVERY' ||
        label == 'KEKE' ||
        label == '🏍️') {
      return gmaps.BitmapDescriptor.hueAzure;
    }
    if (label == 'CAR' ||
        label == 'RIDE' ||
        label == 'DRIVER' ||
        label == 'NEARBY_DRIVER' ||
        label == 'VEHICLE' ||
        label == '🚗' ||
        label == '🚙') {
      return gmaps.BitmapDescriptor.hueOrange;
    }
    return HSVColor.fromColor(color).hue;
  }

  void _logMapCreated(gmaps.GoogleMapController controller) {
    final pendingTarget = widget.mapController.lastTarget;
    final pendingZoom = widget.mapController.lastZoom;
    widget.mapController.attachGoogle(controller);
    debugPrint(
      'SeseUniversalMap: Google map created '
      '(${widget.initialCenter.latitude.toStringAsFixed(4)}, '
      '${widget.initialCenter.longitude.toStringAsFixed(4)}) '
      'zoom ${widget.initialZoom}',
    );
    // Mark controller ready on post-frame once the native view layout has resolved,
    // avoiding premature method channel calls that could stall the native render thread.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.mapController.markReady();
      // On Android Hybrid Composition, explicitly sync the camera target on the
      // first layout frame so Play Services commits tile fetches immediately.
      if (defaultTargetPlatform == TargetPlatform.android) {
        final target = pendingTarget ?? widget.initialCenter;
        final zoom = (pendingTarget != null
                ? pendingZoom
                : widget.initialZoom)
            .clamp(3.0, 21.0);
        // ignore: discarded_futures
        controller
            .moveCamera(gmaps.CameraUpdate.newLatLngZoom(_toG(target), zoom))
            .catchError((_) {});
      }
    });
  }

  static gmaps.LatLng _toG(LatLng point) =>
      gmaps.LatLng(point.latitude, point.longitude);

  @override
  Widget build(BuildContext context) {
    final isDark =
        widget.isDarkOverride ?? Theme.of(context).brightness == Brightness.dark;
    if (!GoogleMapsRendererWarmup.isRendererReady) {
      return _MapInitializingView(isDark: isDark);
    }
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ??
        (ui.PlatformDispatcher.instance.views.firstOrNull?.devicePixelRatio ?? 2.0);
    final providerKey = widget.providerKey ?? 'google_maps';
    return gmaps.GoogleMap(
      key: ValueKey('google_maps_$providerKey'),
      mapType: gmaps.MapType.normal,
      initialCameraPosition: gmaps.CameraPosition(
        target: _toG(widget.initialCenter),
        zoom: widget.initialZoom.clamp(3.0, 21.0),
      ),
      markers: {
        for (final m in widget.markers)
          () {
            final isCustomer =
                MapMarkerIconCache.isCustomerLabel(m.label, m.avatarUrl);
            final isVehicle =
                MapMarkerIconCache.isVehicleOrNavLabel(m.label);
            final customIcon = MapMarkerIconCache.instance.resolveDescriptor(
              label: m.label,
              color: m.color,
              avatarUrl: m.avatarUrl,
              avatarName: m.avatarName,
              devicePixelRatio: dpr,
            );
            final resolvedIcon = customIcon ??
                (isVehicle && _navArrowDescriptor != null
                    ? _navArrowDescriptor!
                    : gmaps.BitmapDescriptor.defaultMarkerWithHue(
                        _hueFor(m.color, m.label),
                      ));
            return gmaps.Marker(
              markerId: gmaps.MarkerId(m.id),
              position: _toG(m.point),
              icon: resolvedIcon,
              anchor: isCustomer
                  ? const Offset(0.5, 0.90)
                  : const Offset(0.5, 0.5),
              rotation: isVehicle ? (m.bearing ?? 0.0) : 0.0,
              flat: isVehicle,
              zIndexInt: isVehicle ? 20 : (isCustomer ? 15 : 10),
              infoWindow: (!isVehicle &&
                      !isCustomer &&
                      m.label != null &&
                      m.label!.isNotEmpty)
                  ? gmaps.InfoWindow(title: m.label)
                  : gmaps.InfoWindow.noText,
            );
          }(),
      },
      polylines: {
        for (final r in widget.polylines)
          if (r.points.length >= 2)
            gmaps.Polyline(
              polylineId: gmaps.PolylineId(r.id),
              points: r.points.map(_toG).toList(),
              color: r.isDashed ? r.color.withValues(alpha: 0.7) : r.color,
              width: r.isDashed
                  ? (r.width < 3 ? 3 : r.width)
                  : (r.width < 5 ? 5 : r.width),
              patterns: r.isDashed
                  ? <gmaps.PatternItem>[
                      gmaps.PatternItem.dash(18),
                      gmaps.PatternItem.gap(12),
                    ]
                  : const <gmaps.PatternItem>[],
              jointType: gmaps.JointType.round,
              startCap: gmaps.Cap.roundCap,
              endCap: gmaps.Cap.roundCap,
              geodesic: true,
              zIndex: 5,
            ),
      },
      // Never show stock OS blue GPS dot — customer avatar / driver vehicle
      // custom markers represent live user positions across all map states.
      myLocationEnabled: false,
      myLocationButtonEnabled: widget.myLocationButtonEnabled,
      zoomGesturesEnabled: true,
      scrollGesturesEnabled: true,
      rotateGesturesEnabled: true,
      tiltGesturesEnabled: true,
      zoomControlsEnabled: false,
      gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
        Factory<OneSequenceGestureRecognizer>(
          () => EagerGestureRecognizer(),
        ),
      },
      mapToolbarEnabled: false,
      compassEnabled: true,
      style: isDark ? _darkMapStyle : null,
      // Inset the viewport so the camera treats the visible strip between the
      // top guidance banner and the bottom sheet as the usable canvas.
      // The driver's position is then positioned cleanly in that visible area.
      padding: EdgeInsets.only(
        top: widget.mapTopPadding,
        bottom: widget.mapBottomPadding,
      ),
      onMapCreated: (controller) {
        // ignore: discarded_futures
        _logMapCreated(controller);
      },
      onCameraMove: (pos) {
        _currentCenter = LatLng(pos.target.latitude, pos.target.longitude);
        if (widget.mapController.isUserTouching &&
            !widget.mapController.isInProgrammaticWindow) {
          widget.mapController.handleUserGesture(
            lat: pos.target.latitude,
            lng: pos.target.longitude,
          );
        }
        widget.onCameraMove?.call(_currentCenter);
      },
      onCameraIdle: () {
        widget.mapController.handleInteractionEnded();
        widget.onCameraIdle?.call(_currentCenter);
      },
      onTap: (target) {
        final pt = LatLng(target.latitude, target.longitude);
        widget.mapController.handleUserTap(pt);
        widget.onTap?.call(pt);
      },
    );
  }
}

/// Dark style for the Google branch.
const String _darkMapStyle = '''
[
  {"elementType": "geometry", "stylers": [{"color": "#212121"}]},
  {"elementType": "labels.text.fill", "stylers": [{"color": "#757575"}]},
  {"elementType": "labels.text.stroke", "stylers": [{"color": "#212121"}]},
  {"featureType": "administrative", "elementType": "geometry", "stylers": [{"color": "#757575"}]},
  {"featureType": "administrative.country", "elementType": "labels.text.fill", "stylers": [{"color": "#9e9e9e"}]},
  {"featureType": "poi", "elementType": "labels.text.fill", "stylers": [{"color": "#757575"}]},
  {"featureType": "poi.park", "elementType": "geometry", "stylers": [{"color": "#181818"}]},
  {"featureType": "road", "elementType": "geometry.fill", "stylers": [{"color": "#2c2c2c"}]},
  {"featureType": "road", "elementType": "labels.text.fill", "stylers": [{"color": "#8a8a8a"}]},
  {"featureType": "road.arterial", "elementType": "geometry", "stylers": [{"color": "#373737"}]},
  {"featureType": "road.highway", "elementType": "geometry", "stylers": [{"color": "#3c3c3c"}]},
  {"featureType": "transit", "elementType": "geometry", "stylers": [{"color": "#2f2f2f"}]},
  {"featureType": "water", "elementType": "geometry", "stylers": [{"color": "#000000"}]},
  {"featureType": "water", "elementType": "labels.text.fill", "stylers": [{"color": "#3d3d3d"}]}
]
''';

/// Soft neutral loading placeholder while map renderer / credentials finish
/// initial hydration on cold boot, avoiding false "unavailable" flashes.
class _MapInitializingView extends StatelessWidget {
  final bool isDark;

  const _MapInitializingView({required this.isDark});

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('map_initializing_state'),
      color: isDark ? const Color(0xFF1E1E1E) : const Color(0xFFECE9E2),
      alignment: Alignment.center,
      child: const SizedBox(
        width: 24,
        height: 24,
        child: CircularProgressIndicator(strokeWidth: 2.4),
      ),
    );
  }
}

/// Clean, crash-free placeholder rendered when no map provider has an active
/// API key/token configured in SeseHub (or when the forced provider lacks a key).
class _MapUnconfiguredView extends StatelessWidget {
  final bool isDark;
  final String reason;
  final VoidCallback? onRetry;

  const _MapUnconfiguredView({
    required this.isDark,
    required this.reason,
    this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('map_unconfigured_state'),
      color: isDark ? const Color(0xFF1A1D21) : const Color(0xFFF3F4F6),
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.map_outlined,
            size: 44,
            color: isDark ? Colors.white38 : Colors.black38,
          ),
          const SizedBox(height: 12),
          Text(
            'Map Temporarily Unavailable',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: isDark ? Colors.white70 : Colors.black87,
                ),
          ),
          const SizedBox(height: 6),
          Text(
            reason.isNotEmpty
                ? reason
                : 'Map service is initializing. Please check your connection.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: isDark ? Colors.white54 : Colors.black54,
                ),
          ),
          if (onRetry != null) ...[
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const Key('map_retry_button'),
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('Retry'),
            ),
          ],
        ],
      ),
    );
  }
}
