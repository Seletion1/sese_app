import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart' as fm;
import 'package:google_maps_flutter/google_maps_flutter.dart' as gmaps;
import 'package:latlong2/latlong.dart';
import 'package:latlong2/latlong.dart' as base;
import 'package:sese_core/sese_core.dart';

/// Shared OpenStreetMap view for sese_ride's OSM-pinned surfaces.
///
/// Live-trip tracking, real-time movement, and the turn-by-turn cockpit
/// render here (see [MapProviderPolicy]); browsing/idle surfaces render
/// the Google branch of `SeSeMapView` instead. Geocoding stays OSM
/// Nominatim and routing OSRM (see `LocationService`) on every surface —
/// only the browsing TILES are Google.
///
/// Thin wrapper around [fm.FlutterMap] that keeps the rest of the app on
/// the plain [base.LatLng] data type: positions convert at this boundary.
/// Camera moves go through [SeSeMapController] so screens never touch the
/// map controller directly.
///
/// OSM tile usage requires attribution — rendered by the built-in
/// attribution widget (bottom-right). Do not overlay anything on the
/// bottom corners of this widget.
class OsmMapView extends StatefulWidget {
  /// Camera controller. Create one per screen and keep it in state.
  /// Later position updates must call `move`/`fitPoints` — the initial
  /// center applies at creation.
  final SeSeMapController mapController;

  /// Initial camera center. Applies once, at creation.
  final base.LatLng initialCenter;

  /// Initial zoom level (~0–19 for OSM tiles).
  final double initialZoom;

  /// Point markers (build with [OsmMapView.pin]).
  final List<MapPin> markers;

  /// Route lines (build with [OsmMapView.route]).
  final List<MapRoute> polylines;

  /// Optional override for dark map tiles (e.g. for driver cockpit view).
  final bool? isDarkOverride;

  /// Test seam: when set, a plain placeholder renders instead of the real
  /// tile map (network tiles stall `flutter_test`).
  /// Set to [BlankTileProvider()] in test setup.
  static Object? _debugTileProviderOverride;
  static Object? get debugTileProviderOverride {
    assert(!kReleaseMode || _debugTileProviderOverride == null, 'FATAL: debugTileProviderOverride active in release build');
    return kReleaseMode ? null : _debugTileProviderOverride;
  }
  static set debugTileProviderOverride(Object? val) {
    assert(!kReleaseMode || val == null, 'FATAL: debugTileProviderOverride active in release build');
    if (kReleaseMode && val != null) return;
    _debugTileProviderOverride = val;
  }

  /// Optional path to a local `.mbtiles` SQLite file.
  final String? localMbtilePath;

  /// Optional custom tile server URL template from RemoteKeysConfig.
  final String? customTileUrlTemplate;

  /// Optional callback invoked when tile loading fails/times out.
  final VoidCallback? onTileError;

  /// When true, indicates live user location is displayed.
  final bool showMyLocation;

  /// Live user fix driving the blue-dot marker on raster engines. When null
  /// the dot falls back to [initialCenter] (legacy static behavior). Screens
  /// holding a `Geolocator.getPositionStream` subscription pass each fix
  /// here so the dot tracks the ground truth instead of a stale coordinate.
  final base.LatLng? userLocation;

  /// Optional camera move listener (for pin-drop modals and dragging).
  final void Function(base.LatLng center)? onCameraMove;

  /// Optional debounced camera idle listener.
  final void Function(base.LatLng center)? onCameraIdle;

  /// Optional map tap listener.
  final void Function(base.LatLng point)? onTap;

  /// Optional active engine identifier (e.g. 'mapbox') used to enforce
  /// clean unmounting and disposal of tile caches on switch.
  final String? providerKey;

  const OsmMapView({
    super.key,
    required this.mapController,
    required this.initialCenter,
    this.initialZoom = 15.0,
    this.markers = const [],
    this.polylines = const [],
    this.isDarkOverride,
    this.localMbtilePath,
    this.customTileUrlTemplate,
    this.showMyLocation = false,
    this.userLocation,
    this.onTileError,
    this.onCameraMove,
    this.onCameraIdle,
    this.onTap,
    this.providerKey,
  });

  /// Builds a colored map pin marker at [point].
  static MapPin pin({
    required base.LatLng point,
    required Color color,
    String? id,
    String? label,
    String? avatarUrl,
    double? bearing,
  }) {
    return MapPin(
      id: id ?? '${point.latitude},${point.longitude},${color.toARGB32()}',
      point: point,
      color: color,
      label: label,
      avatarUrl: avatarUrl,
      bearing: bearing,
    );
  }

  /// Builds a route polyline through [points].
  static MapRoute route({
    required List<base.LatLng> points,
    Color color = Colors.orangeAccent,
    int width = 4,
    String id = 'route',
    bool isDashed = false,
  }) {
    return MapRoute(
      id: id,
      points: points,
      color: color,
      width: width,
      isDashed: isDashed,
    );
  }

  @override
  State<OsmMapView> createState() => _OsmMapViewState();
}

class _OsmMapViewState extends State<OsmMapView> {
  Timer? _idleDebounce;
  base.LatLng? _lastCenter;

  @override
  void didUpdateWidget(covariant OsmMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Note: Live camera tracking is managed authoritatively by [SeseUniversalMapState]
    // via [followTo] to avoid redundant method calls and animation queue collisions.
  }

  @override
  void dispose() {
    _idleDebounce?.cancel();
    super.dispose();
  }

  void _onPositionChanged(fm.MapCamera camera, bool hasGesture) {
    // Genuine user pan/zoom frees the camera from the GPS stream. The
    // flag is authoritative here (flutter_map reports it per event), so no
    // programmatic-window check is needed on this branch.
    if (hasGesture) {
      widget.mapController.handleUserGesture(
        lat: camera.center.latitude,
        lng: camera.center.longitude,
      );
    }
    final center = base.LatLng(camera.center.latitude, camera.center.longitude);
    _lastCenter = center;
    widget.onCameraMove?.call(center);
    if (widget.onCameraIdle != null ||
        widget.mapController.interactionController != null) {
      _idleDebounce?.cancel();
      _idleDebounce = Timer(const Duration(milliseconds: 500), () {
        if (mounted) {
          widget.mapController.handleInteractionEnded();
          if (_lastCenter != null) {
            widget.onCameraIdle?.call(_lastCenter!);
          }
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark =
        widget.isDarkOverride ?? (Theme.of(context).brightness == Brightness.dark);

    if (OsmMapView.debugTileProviderOverride != null) {
      // Widget tests: no network tiles — render a map-colored placeholder.
      return Container(
        color: isDark ? const Color(0xFF1E1E1E) : const Color(0xFFE5E3DF),
      );
    }

    final rawUrl = widget.customTileUrlTemplate?.trim() ?? '';
    if (rawUrl.isEmpty ||
        rawUrl.contains('light_all') ||
        rawUrl.contains('tile.openstreetmap.org')) {
      return Container(
        key: const Key('osm_map_unconfigured_state'),
        color: isDark ? const Color(0xFF1A1D21) : const Color(0xFFF3F4F6),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.map_outlined,
              size: 40,
              color: isDark ? Colors.white38 : Colors.black38,
            ),
            const SizedBox(height: 10),
            Text(
              'Map Temporarily Unavailable',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
            ),
            const SizedBox(height: 4),
            Text(
              'Map service is initializing. Please check your connection.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: isDark ? Colors.white54 : Colors.black54,
                  ),
            ),
          ],
        ),
      );
    }
    final tileUrl = rawUrl;

    final effectiveKey = widget.providerKey ?? 'mapbox';

    return fm.FlutterMap(
      key: ValueKey('flutter_map_$effectiveKey'),
      mapController: widget.mapController.native,
      options: fm.MapOptions(
        initialCenter: _toFm(widget.initialCenter),
        initialZoom: widget.initialZoom,
        minZoom: 3,
        maxZoom: 19,
        interactionOptions: const fm.InteractionOptions(
          flags: fm.InteractiveFlag.all,
        ),
        onMapReady: widget.mapController.markReady,
        onPositionChanged: _onPositionChanged,
        onTap: (tapPos, point) {
          final pt = base.LatLng(point.latitude, point.longitude);
          widget.mapController.handleUserTap(pt);
          widget.onTap?.call(pt);
        },
      ),
      children: [
        fm.TileLayer(
          key: ValueKey('tile_layer_${effectiveKey}_${tileUrl.hashCode}'),
          urlTemplate: tileUrl,
          subdomains: const ['a', 'b', 'c', 'd'],
          userAgentPackageName: 'com.sesetech.sese_ride',
          maxNativeZoom: 18,
          maxZoom: 19,
          tileDisplay: const fm.TileDisplay.instantaneous(),
          evictErrorTileStrategy: fm.EvictErrorTileStrategy.dispose,
          retinaMode: tileUrl.contains('{r}') || tileUrl.contains('mapbox'),
          errorTileCallback: (fm.TileImage tile, Object error, StackTrace? stackTrace) {
            widget.onTileError?.call();
          },
        ),
        fm.PolylineLayer(
          polylines: [
            for (final r in widget.polylines)
              if (r.points.length >= 2)
                fm.Polyline(
                  points: r.points.map(_toFm).toList(),
                  color: r.isDashed ? r.color.withValues(alpha: 0.7) : r.color,
                  strokeWidth: r.isDashed
                      ? math.max(3.0, r.width.toDouble())
                      : (r.width < 5 ? 5.0 : r.width.toDouble()),
                  pattern: r.isDashed
                      ? fm.StrokePattern.dashed(segments: const [10, 8])
                      : const fm.StrokePattern.solid(),
                  borderStrokeWidth: r.isDashed ? 0.0 : 1.5,
                  borderColor: isDark
                      ? const Color(0x99000000)
                      : const Color(0xCCFFFFFF),
                ),
          ],
        ),
        fm.MarkerLayer(
          markers: [
            for (final m in widget.markers)
              fm.Marker(
                point: _toFm(m.point),
                width: 52,
                height: 52,
                child: m.bearing != null &&
                        (m.label == 'NAV' || m.label == 'NAVIGATION_ARROW')
                    ? Transform.rotate(
                        angle: (m.bearing! * math.pi) / 180.0,
                        child: _PinGlyph(
                          color: m.color,
                          label: m.label,
                          avatarUrl: m.avatarUrl,
                        ),
                      )
                    : _PinGlyph(
                        color: m.color,
                        label: m.label,
                        avatarUrl: m.avatarUrl,
                      ),
              ),
          ],
        ),
        fm.RichAttributionWidget(
          attributions: [
            fm.TextSourceAttribution(
              tileUrl.contains('mapbox')
                  ? '© Mapbox © OpenStreetMap'
                  : '© OpenStreetMap contributors',
            ),
          ],
        ),
      ],
    );
  }

  static LatLng _toFm(base.LatLng point) =>
      LatLng(point.latitude, point.longitude);
}

/// App-level pin description (rendered as an OSM marker by [OsmMapView]).
class MapPin {
  final String id;
  final base.LatLng point;
  final Color color;

  /// Optional letter badge drawn inside the pin (`'A'`/`'B'`) or vehicle tag.
  final String? label;

  /// Optional profile image URL for rendering customer avatar pin.
  final String? avatarUrl;

  /// Compass bearing in degrees (0–360, clockwise from north) used to rotate
  /// the navigation arrow marker (`label == 'NAV'`). Ignored for all other
  /// pin types. Defaults to 0 (north-facing) when null.
  final double? bearing;

  const MapPin({
    required this.id,
    required this.point,
    required this.color,
    this.label,
    this.avatarUrl,
    this.bearing,
  });
}

/// App-level route description (rendered as an OSM polyline by [OsmMapView]).
class MapRoute {
  final String id;
  final List<base.LatLng> points;
  final Color color;
  final int width;

  /// True only for genuine routing-failure straight-line fallbacks so the
  /// renderer can style them distinctly as subtle dashed connectors.
  final bool isDashed;

  const MapRoute({
    required this.id,
    required this.points,
    required this.color,
    required this.width,
    this.isDashed = false,
  });
}

/// Teardrop-ish pin glyph with an optional letter badge, glowing blue dot,
/// customer circular photo avatar, or vehicle-differentiated icon.
class _PinGlyph extends StatelessWidget {
  final Color color;
  final String? label;
  final String? avatarUrl;

  const _PinGlyph({
    required this.color,
    this.label,
    this.avatarUrl,
  });

  @override
  Widget build(BuildContext context) {
    final isCustomerAvatar = (avatarUrl != null && avatarUrl!.trim().isNotEmpty) ||
        label == 'CUSTOMER' ||
        label == 'PICKUP_AVATAR';
    if (isCustomerAvatar) {
      final ringColor = (color != Colors.red && color != Colors.green)
          ? color
          : const Color(0xFF10B981);
      final hasUrl = avatarUrl != null && avatarUrl!.trim().isNotEmpty;
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: ringColor.withValues(alpha: 0.35),
              border: Border.all(color: ringColor, width: 2.8),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black26,
                  blurRadius: 6,
                  offset: Offset(0, 3),
                ),
              ],
            ),
            child: Padding(
              padding: const EdgeInsets.all(2.5),
              child: Container(
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white,
                ),
                clipBehavior: Clip.antiAlias,
                child: hasUrl
                    ? Image.network(
                        avatarUrl!,
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => const Icon(
                          Icons.person,
                          color: Color(0xFF10B981),
                          size: 24,
                        ),
                      )
                    : const Icon(
                        Icons.person,
                        color: Color(0xFF10B981),
                        size: 24,
                      ),
              ),
            ),
          ),
          Container(
            width: 5,
            height: 5,
            margin: const EdgeInsets.only(top: 1),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: ringColor,
              border: Border.all(color: Colors.white, width: 1.0),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black26,
                  blurRadius: 2,
                  offset: Offset(0, 1),
                ),
              ],
            ),
          ),
        ],
      );
    }
    final isNavArrow =
        label == 'NAV' || label == 'NAVIGATION_ARROW';
    if (isNavArrow) {
      final navColor = (color != Colors.red && color != Colors.green)
          ? color
          : const Color(0xFF2563EB);
      return Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: navColor,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 2.8),
          boxShadow: const [
            BoxShadow(
              color: Colors.black38,
              blurRadius: 6,
              offset: Offset(0, 3),
            ),
          ],
        ),
        child: const Center(
          child: Icon(
            Icons.navigation_rounded,
            color: Colors.white,
            size: 26,
          ),
        ),
      );
    }

    final isBike = label == 'BIKE' ||
        label == 'MOTORCYCLE' ||
        label == 'COURIER' ||
        label == 'DELIVERY' ||
        label == 'KEKE' ||
        label == '🏍️';
    if (isBike) {
      return Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: Colors.white,
          shape: BoxShape.circle,
          border: Border.all(color: color, width: 2.2),
          boxShadow: const [
            BoxShadow(
              color: Colors.black26,
              blurRadius: 5,
              offset: Offset(0, 2),
            ),
          ],
        ),
        child: Center(
          child: Icon(
            Icons.two_wheeler_rounded,
            color: color,
            size: 22,
          ),
        ),
      );
    }

    final isCar = label == 'CAR' ||
        label == 'RIDE' ||
        label == 'DRIVER' ||
        label == 'NEARBY_DRIVER' ||
        label == 'VEHICLE' ||
        label == '🚗' ||
        label == '🚙';
    if (isCar) {
      return Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: Colors.white,
          shape: BoxShape.circle,
          border: Border.all(color: color, width: 2.2),
          boxShadow: const [
            BoxShadow(
              color: Colors.black26,
              blurRadius: 5,
              offset: Offset(0, 2),
            ),
          ],
        ),
        child: Center(
          child: Icon(
            Icons.directions_car_filled_rounded,
            color: color,
            size: 20,
          ),
        ),
      );
    }

    final isBlueDot = color == Colors.blue && (label == null || label!.isEmpty);
    if (isBlueDot) {
      return Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: const Color(0xFF4285F4).withValues(alpha: 0.22),
          border: Border.all(color: const Color(0xFF4285F4).withValues(alpha: 0.45), width: 1.5),
        ),
        child: Center(
          child: Container(
            width: 18,
            height: 18,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF4285F4),
              border: Border.all(color: Colors.white, width: 2.5),
              boxShadow: const [
                BoxShadow(
                  color: Colors.black38,
                  blurRadius: 4,
                  offset: Offset(0, 2),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Stack(
      alignment: Alignment.center,
      children: [
        Icon(Icons.location_on, color: color, size: 44),
        if (label != null && label!.isNotEmpty)
          Positioned(
            top: 7,
            child: Text(
              label!,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
      ],
    );
  }
}

/// Camera handle for [OsmMapView] (and the Google branch of [SeSeMapView]).
///
/// Queues moves until a renderer reports ready ([markReady] for OSM,
/// [attachGoogle] for Google) instead of throwing — every method is safe
/// to call unconditionally, including from widget tests rendering the
/// placeholder.
///
/// When a Google controller is attached, camera ops drive it; otherwise
/// they drive the OSM controller. Screens never need to know which
/// renderer is live — that is [MapProviderPolicy]'s decision.
class SeSeMapController {
  final fm.MapController _native = fm.MapController();
  final List<void Function()> _pending = [];
  bool _ready = false;

  /// Attached Google renderer (set by the Google branch of [SeSeMapView]
  /// via `onMapCreated`). Null on OSM surfaces and in widget tests.
  gmaps.GoogleMapController? _google;

  base.LatLng? _lastTarget;
  double _lastZoom = 17.0;
  double _lastBearing = 0.0;
  double _lastTilt = 0.0;

  /// Returns the most recently commanded camera target, or `null` if none yet.
  base.LatLng? get lastTarget => _lastTarget;

  /// Returns the most recently commanded zoom level.
  double get lastZoom => _lastZoom;

  /// Returns the most recently commanded camera bearing (in degrees, 0..360).
  double get lastBearing => _lastBearing;

  /// Direct access for advanced camera ops (zoom in/out buttons).
  /// Prefer [move]/[fitPoints]; guard with try/catch — the controller
  /// throws while no map is bound.
  fm.MapController get native => _native;

  // ── GPS follow state ────────────────────────────────────────────────────
  //
  // When true, fresh GPS fixes drive the camera ([SeseUniversalMap] calls
  // [followTo] on each fix). Any manual pan clears it; the recenter button
  // restores it via [recenterTo]. Defaults to true so a freshly opened map
  // tracks until the user first grabs it.
  bool isFollowingUser = true;

  /// Marks the start of a programmatic camera animation. Moves issued
  /// through [move]/[fitPoints]/[zoomBy]/[followTo]/[recenterTo] set a
  /// short window during which camera callbacks are NOT treated as user
  /// gestures (native animations report a stream of moves with no gesture
  /// flag — without the window every recenter would instantly un-follow).
  DateTime? _programmaticUntil;
  /// 2 500 ms covers Google Maps' slower animation frames on mid-range
  /// devices; 1 200 ms was occasionally expired before animateCamera
  /// finished, letting the next onCameraMove fire as a "user gesture" and
  /// prematurely unhide the Recenter pill during active navigation.
  static const _programmaticWindow = Duration(milliseconds: 2500);

  void _noteProgrammatic() {
    _programmaticUntil = DateTime.now().add(_programmaticWindow);
  }

  // ── Immersive map interaction controller & hooks ───────────────────────
  /// Optional interaction controller managing immersive autohide and bottom sheet snap.
  MapInteractionController? interactionController;

  /// Fired whenever user interaction (tap, pan, zoom) begins on the active map canvas.
  VoidCallback? onUserInteractionStarted;

  /// Fired whenever user interaction ends or camera goes idle.
  VoidCallback? onUserInteractionEnded;

  /// Whether the user is actively touching/panning the map canvas.
  bool get isInteracting => interactionController?.isInteracting ?? false;

  /// Direct touch-state tracking on the map canvas.
  bool _isUserTouching = false;
  bool get isUserTouching => _isUserTouching || isInteracting;

  /// True while inside a programmatic animation window.
  bool get isInProgrammaticWindow =>
      _programmaticUntil?.isAfter(DateTime.now()) ?? false;

  /// Called by map views when the USER pans/zooms (never for programmatic
  /// moves). Frees the camera so exploration never fights the GPS stream,
  /// and notifies the interaction controller.
  void handleUserGesture({double? lat, double? lng}) {
    if (isFollowingUser) {
      isFollowingUser = false;
      onFollowingChanged?.call();
    }
    interactionController?.notifyInteractionStarted(
      currentLat: lat,
      currentLng: lng,
    );
    onUserInteractionStarted?.call();
  }

  /// Called when the user taps anywhere on the active map canvas surface.
  void handleUserTap(base.LatLng point) {
    interactionController?.notifyInteractionStarted(
      currentLat: point.latitude,
      currentLng: point.longitude,
    );
    onUserInteractionStarted?.call();
    interactionController?.notifyInteractionEnded();
    onUserInteractionEnded?.call();
  }

  /// Called when a pointer down/touch begins on the map canvas.
  void handleInteractionStarted({double? lat, double? lng}) {
    _isUserTouching = true;
    interactionController?.notifyInteractionStarted(
      currentLat: lat,
      currentLng: lng,
    );
    onUserInteractionStarted?.call();
  }

  /// Called when pointer interaction ends or camera goes idle.
  void handleInteractionEnded() {
    _isUserTouching = false;
    interactionController?.notifyInteractionEnded();
    onUserInteractionEnded?.call();
  }

  /// Fired whenever [isFollowingUser] flips (manual pan or recenter), so
  /// screens with follow-dependent UI (e.g. cockpit tracking tint) can
  /// rebuild. Screens own setting/clearing this hook in init/dispose.
  VoidCallback? onFollowingChanged;

  /// Re-center action: re-engages follow AND animates to the live fix.
  /// Screens must route their recenter buttons here (not bare [move]) or
  /// the camera will track once and then stop on the next pan state.
  Future<void> recenterTo(base.LatLng target, double zoom) {
    if (!isFollowingUser) {
      isFollowingUser = true;
      onFollowingChanged?.call();
    } else {
      isFollowingUser = true;
    }
    return move(target, zoom);
  }

  /// Follows the live fix WITHOUT touching the zoom (recenter owns zoom).
  /// Called per GPS tick while [isFollowingUser] is true.
  Future<void> followTo(base.LatLng target) {
    void run() {
      final google = _google;
      if (google != null) {
        // newLatLng keeps the current zoom — follow never re-zooms.
        google.animateCamera(
          gmaps.CameraUpdate.newLatLng(_toG(target)),
        );
        return;
      }
      _native.move(
        LatLng(target.latitude, target.longitude),
        _native.camera.zoom,
      );
    }

    if (!_ready && _google == null) {
      _pending.add(run);
      return Future.value();
    }
    try {
      _noteProgrammatic();
      run();
    } catch (e) {
      debugPrint('SeSeMapController.followTo failed: $e');
    }
    return Future.value();
  }

  /// Offset calculation to anchor [target] at the lower-middle section of the visible viewport.
  /// Uses travel heading/bearing so the camera target is placed ahead of the vehicle along its
  /// direction of travel vector (Heading-Up mode), ensuring the road ahead stretches toward the
  /// top of the screen and the vehicle marker sits comfortably in the lower-middle section.
  static base.LatLng computeBottomCenterTarget(
    base.LatLng target,
    double zoom, {
    double bearing = 0.0,
  }) {
    final zoomFactor = math.pow(2.0, (17.0 - zoom).clamp(-3.0, 3.0));
    // Forward distance offset in degrees (~85 meters at zoom 17)
    final offsetDist = 0.00085 * zoomFactor;
    final rad = (bearing * math.pi) / 180.0;
    final latOffset = offsetDist * math.cos(rad);
    final cosLat = math.cos((target.latitude * math.pi) / 180.0);
    final safeCosLat = cosLat.abs() < 0.01 ? 0.01 : cosLat;
    final lngOffset = offsetDist * (math.sin(rad) / safeCosLat);
    return base.LatLng(target.latitude + latOffset, target.longitude + lngOffset);
  }

  /// Follows live fix with lower-middle camera locking and dynamic Heading-Up bearing rotation.
  Future<void> followToBottomCenter(
    base.LatLng target, {
    double? zoom,
    double? bearing,
    double? tilt,
  }) {
    final currentZoom = zoom ?? (_ready ? _native.camera.zoom : 17.0);
    final currentBearing = ((bearing ?? 0.0) % 360.0 + 360.0) % 360.0;
    final currentTilt = tilt ?? 38.0;
    final offsetTarget = computeBottomCenterTarget(
      target,
      currentZoom,
      bearing: currentBearing,
    );
    _lastTarget = offsetTarget;
    _lastZoom = currentZoom;
    _lastBearing = currentBearing;
    _lastTilt = currentTilt;
    void run() {
      final google = _google;
      if (google != null) {
        google.animateCamera(
          gmaps.CameraUpdate.newCameraPosition(
            gmaps.CameraPosition(
              target: _toG(offsetTarget),
              zoom: currentZoom,
              bearing: currentBearing,
              tilt: currentTilt,
            ),
          ),
        );
        return;
      }
      _native.move(
        LatLng(offsetTarget.latitude, offsetTarget.longitude),
        currentZoom,
      );
      if (currentBearing != 0.0) {
        _native.rotate(currentBearing);
      }
    }

    if (!_ready && _google == null) {
      _pending.add(run);
      return Future.value();
    }
    try {
      _noteProgrammatic();
      run();
    } catch (e) {
      debugPrint('SeSeMapController.followToBottomCenter failed: $e');
    }
    return Future.value();
  }

  /// Re-center action with lower-middle camera locking and dynamic Heading-Up rotation.
  Future<void> recenterToBottomCenter(
    base.LatLng target, {
    double zoom = 17.0,
    double? bearing,
    double? tilt,
  }) {
    if (!isFollowingUser) {
      isFollowingUser = true;
      onFollowingChanged?.call();
    } else {
      isFollowingUser = true;
    }
    return followToBottomCenter(
      target,
      zoom: zoom,
      bearing: bearing,
      tilt: tilt,
    );
  }

  /// Rotates camera bearing directly to [bearing] degrees (Heading-Up mode).
  Future<void> rotateTo(double bearing) {
    final effectiveBearing = (bearing % 360.0 + 360.0) % 360.0;
    _lastBearing = effectiveBearing;
    void run() {
      final google = _google;
      if (google != null) {
        final target = _lastTarget ?? const base.LatLng(6.5244, 3.3792);
        google.animateCamera(
          gmaps.CameraUpdate.newCameraPosition(
            gmaps.CameraPosition(
              target: _toG(target),
              zoom: _lastZoom,
              bearing: effectiveBearing,
              tilt: _lastTilt,
            ),
          ),
        );
        return;
      }
      _native.rotate(effectiveBearing);
    }

    if (!_ready && _google == null) {
      _pending.add(run);
      return Future.value();
    }
    try {
      _noteProgrammatic();
      run();
    } catch (e) {
      debugPrint('SeSeMapController.rotateTo failed: $e');
    }
    return Future.value();
  }

  /// Called by [OsmMapView] once the tile map is ready; flushes queued moves.
  void markReady() {
    _ready = true;
    _flushPending();
  }

  /// Called by the Google branch of [SeSeMapView] once the native map is
  /// created; flushes queued moves onto Google.
  void attachGoogle(gmaps.GoogleMapController controller) {
    _google = controller;
    _flushPending();
  }

  /// Called when the Google branch disposes so later moves fall back to
  /// the OSM path instead of hitting a dead controller.
  void detachGoogle() {
    _google = null;
  }

  void _flushPending() {
    final queued = List<void Function()>.of(_pending);
    _pending.clear();
    for (final fn in queued) {
      try {
        fn();
      } catch (e) {
        debugPrint('SeSeMapController: pending camera update failed: $e');
      }
    }
  }

  static gmaps.LatLng _toG(base.LatLng point) =>
      gmaps.LatLng(point.latitude, point.longitude);

  /// Centers the camera on [target] at [zoom].
  Future<void> move(base.LatLng target, double zoom) async {
    _lastTarget = target;
    _lastZoom = zoom;
    void run() {
      _noteProgrammatic();
      final google = _google;
      if (google != null) {
        google.animateCamera(
          gmaps.CameraUpdate.newLatLngZoom(_toG(target), zoom),
        );
        return;
      }
      _native.move(LatLng(target.latitude, target.longitude), zoom);
    }

    if (!_ready && _google == null) {
      _pending.add(run);
      return;
    }
    try {
      run();
    } catch (e) {
      debugPrint('SeSeMapController.move failed: $e');
    }
  }

  /// Adjusts zoom relative to the current level (custom +/- buttons).
  Future<void> zoomBy(double delta) async {
    void run() {
      _noteProgrammatic();
      final google = _google;
      if (google != null) {
        google.animateCamera(gmaps.CameraUpdate.zoomBy(delta));
        return;
      }
      final cam = _native.camera;
      _native.move(
        cam.center,
        (cam.zoom + delta).clamp(3.0, 19.0),
      );
    }

    if (!_ready && _google == null) {
      _pending.add(run);
      return;
    }
    try {
      run();
    } catch (e) {
      debugPrint('SeSeMapController.zoomBy failed: $e');
    }
  }

  /// Fits the camera to contain both [a] and [b] with [padding] insets.
  /// When both points coincide, centers on [a] at street zoom instead.
  Future<void> fitPoints(
    base.LatLng a,
    base.LatLng b, {
    double padding = 56,
  }) async {
    if (a.latitude == b.latitude && a.longitude == b.longitude) {
      return move(a, 15.0);
    }
    void run() {
      _noteProgrammatic();
      final google = _google;
      if (google != null) {
        // May throw if the native view has no size yet (called pre-layout);
        // the caller-facing try/catch below swallows it — the next
        // interaction re-fits.
        google.animateCamera(
          gmaps.CameraUpdate.newLatLngBounds(
            gmaps.LatLngBounds(
              southwest: gmaps.LatLng(
                math.min(a.latitude, b.latitude),
                math.min(a.longitude, b.longitude),
              ),
              northeast: gmaps.LatLng(
                math.max(a.latitude, b.latitude),
                math.max(a.longitude, b.longitude),
              ),
            ),
            padding,
          ),
        );
        return;
      }
      final bounds = fm.LatLngBounds(
        LatLng(
          math.min(a.latitude, b.latitude),
          math.min(a.longitude, b.longitude),
        ),
        LatLng(
          math.max(a.latitude, b.latitude),
          math.max(a.longitude, b.longitude),
        ),
      );
      _native.fitCamera(
        fm.CameraFit.bounds(
          bounds: bounds,
          padding: EdgeInsets.all(padding),
        ),
      );
    }

    if (!_ready && _google == null) {
      _pending.add(run);
      return;
    }
    try {
      run();
    } catch (e) {
      debugPrint('SeSeMapController.fitPoints failed: $e');
    }
  }

  /// Fits the camera to contain every valid coordinate in [points] with [padding] insets.
  /// Useful for fitting full curved road polylines cleanly instead of only endpoints.
  Future<void> fitPolyline(
    List<base.LatLng> points, {
    double padding = 56,
  }) async {
    final valid = points
        .where((p) => p.latitude != 0.0 || p.longitude != 0.0)
        .toList(growable: false);
    if (valid.isEmpty) return;
    if (valid.length == 1) {
      return move(valid.first, 15.0);
    }

    var minLat = valid.first.latitude;
    var maxLat = valid.first.latitude;
    var minLng = valid.first.longitude;
    var maxLng = valid.first.longitude;
    for (final p in valid.skip(1)) {
      if (p.latitude < minLat) minLat = p.latitude;
      if (p.latitude > maxLat) maxLat = p.latitude;
      if (p.longitude < minLng) minLng = p.longitude;
      if (p.longitude > maxLng) maxLng = p.longitude;
    }
    if (minLat == maxLat && minLng == maxLng) {
      return move(valid.first, 15.0);
    }

    void run() {
      _noteProgrammatic();
      final google = _google;
      if (google != null) {
        google.animateCamera(
          gmaps.CameraUpdate.newLatLngBounds(
            gmaps.LatLngBounds(
              southwest: gmaps.LatLng(minLat, minLng),
              northeast: gmaps.LatLng(maxLat, maxLng),
            ),
            padding,
          ),
        );
        return;
      }
      final bounds = fm.LatLngBounds(
        LatLng(minLat, minLng),
        LatLng(maxLat, maxLng),
      );
      _native.fitCamera(
        fm.CameraFit.bounds(
          bounds: bounds,
          padding: EdgeInsets.all(padding),
        ),
      );
    }

    if (!_ready && _google == null) {
      _pending.add(run);
      return;
    }
    try {
      run();
    } catch (e) {
      debugPrint('SeSeMapController.fitPolyline failed: $e');
    }
  }
}

/// Test seam placeholder (kept for the `debugTileProviderOverride` API used
/// in widget-test setup). The OSM map renders no network tiles in tests.
class BlankTileProvider {
  const BlankTileProvider();
}

/// Shared circular recenter/fit floating action button overlaid on every map view.
///
/// Clean floating white card with elevation and standard target/crosshairs icon.
class MapRecenterButton extends StatelessWidget {
  final VoidCallback onTap;
  final IconData icon;
  final Color? color;

  const MapRecenterButton({
    super.key,
    required this.onTap,
    this.icon = Icons.my_location,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final iconColor = color ?? (isDark ? Colors.white : const Color(0xFF4285F4));
    return Material(
      shape: const CircleBorder(),
      elevation: 4,
      shadowColor: Colors.black26,
      color: isDark ? const Color(0xFF2C2C2C) : Colors.white,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Icon(icon, color: iconColor, size: 24),
        ),
      ),
    );
  }
}
