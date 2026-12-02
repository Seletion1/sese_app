import 'dart:async';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';

import '../features/customer/services/location_service.dart';
import '../features/permissions/permission_onboarding_screen.dart';
import '../features/permissions/permission_onboarding_service.dart';
import 'map_provider.dart';

/// Interactive Center Pin Map Widget driven by [SeseUniversalMap].
///
/// Features:
/// - Unifies Google Maps and Mapbox through the centralized
///   map engine configuration.
/// - The pin remains **fixed at the exact center of the map viewport** layered
///   directly above the map in a [Stack].
/// - Listens to `onCameraMove`/`onCameraIdle` across all map engines.
/// - On camera idle (debounced), triggers reverse geocoding via
///   [LocationService.reverseGeocode].
/// - Shows a clear **"Location permission needed"** overlay when Location
///   permission has not been granted, with a one-tap button that opens the
///   full [PermissionOnboardingScreen] board.  The overlay dismisses live
///   the moment permission is granted (no app restart needed).
class LocationPickerMap extends StatefulWidget {
  final LatLng initialCenter;
  final double initialZoom;
  final String? initialAddress;
  final void Function(LatLng position, String address)? onLocationChanged;

  /// Provide the signed-in user and their role so the permission overlay can
  /// open the full board.  When null the overlay falls back to directing the
  /// user to device Settings.
  final AppUser? user;
  final UserRole? role;

  const LocationPickerMap({
    super.key,
    required this.initialCenter,
    this.initialZoom = 15.0,
    this.initialAddress,
    this.onLocationChanged,
    this.user,
    this.role,
  });

  @override
  State<LocationPickerMap> createState() => _LocationPickerMapState();
}

class _LocationPickerMapState extends State<LocationPickerMap>
    with WidgetsBindingObserver {
  late final SeSeMapController _mapController;
  late LatLng _currentCenter;
  String _address = '';
  bool _isGeocoding = false;
  Timer? _debounceTimer;
  int _geocodeSeq = 0;

  /// Whether the OS has granted Location permission.
  /// Reactive: updated by [PermissionOnboardingService.locationGrantedNotifier]
  /// so the overlay dismisses the instant permission is granted.
  bool _hasLocationPermission = false;
  VoidCallback? _locationPermListener;

  @override
  void initState() {
    super.initState();
    _mapController = SeSeMapController();
    _currentCenter = widget.initialCenter;
    _address = widget.initialAddress ?? '';

    // Seed from the global notifier (may already be true if granted earlier).
    _hasLocationPermission =
        PermissionOnboardingService.locationGrantedNotifier.value;

    // Listen for live permission changes (e.g. user grants from the board).
    _locationPermListener = () {
      final granted =
          PermissionOnboardingService.locationGrantedNotifier.value;
      if (!mounted) return;
      if (granted != _hasLocationPermission) {
        setState(() => _hasLocationPermission = granted);
        if (granted) {
          _initializeUserLocation();
        }
      }
    };
    PermissionOnboardingService.locationGrantedNotifier
        .addListener(_locationPermListener!);

    // Refresh real OS status (updates the notifier → triggers listener above).
    PermissionOnboardingService.refreshLocationStatus().then((_) {
      if (mounted) {
        _initializeUserLocation();
      }
    });
  }

  Future<void> _initializeUserLocation() async {
    if (!_hasLocationPermission) return;
    try {
      final fastPos = LocationService.lastKnownPosition;
      if (fastPos != null && mounted) {
        _currentCenter = fastPos;
        // ignore: discarded_futures
        _mapController.move(fastPos, widget.initialZoom);
        if (_address.isEmpty || LocationService.isRawCoordinateString(_address)) {
          _reverseGeocode(fastPos);
        }
      }
      final userLatLng = await LocationService.getCurrentLatLng();
      if (userLatLng != null && mounted) {
        final movedFar = fastPos == null ||
            const Distance().as(LengthUnit.Meter, fastPos, userLatLng) > 20;
        _currentCenter = userLatLng;
        // ignore: discarded_futures
        _mapController.move(userLatLng, widget.initialZoom);
        if (_address.isEmpty ||
            LocationService.isRawCoordinateString(_address) ||
            movedFar) {
          _reverseGeocode(userLatLng);
        } else {
          widget.onLocationChanged?.call(userLatLng, _address);
        }
      } else if (_address.isEmpty ||
          LocationService.isRawCoordinateString(_address)) {
        _reverseGeocode(_currentCenter);
      }
    } catch (e) {
      debugPrint('Location initialization error: $e');
      if (_address.isEmpty) {
        _reverseGeocode(_currentCenter);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      PermissionOnboardingService.refreshLocationStatus();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_locationPermListener != null) {
      PermissionOnboardingService.locationGrantedNotifier
          .removeListener(_locationPermListener!);
    }
    _debounceTimer?.cancel();
    super.dispose();
  }

  void _onCameraMove(LatLng center) {
    _currentCenter = center;
  }

  void _onCameraIdle(LatLng center) {
    _currentCenter = center;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(milliseconds: 600), () {
      _reverseGeocode(_currentCenter);
    });
  }

  Future<void> _reverseGeocode(LatLng target) async {
    if (!mounted) return;
    final seq = ++_geocodeSeq;
    setState(() => _isGeocoding = true);
    try {
      final addr = await LocationService.reverseGeocode(
        target.latitude,
        target.longitude,
        allowPublicFallback: SeseUniversalMap.debugTileProviderOverride == null,
      );
      if (!mounted || seq != _geocodeSeq) return;
      setState(() {
        _address = addr;
        _isGeocoding = false;
      });
      widget.onLocationChanged?.call(target, addr);
    } catch (e) {
      if (!mounted || seq != _geocodeSeq) return;
      setState(() => _isGeocoding = false);
    }
  }

  /// Opens the full [PermissionOnboardingScreen] board.  Returns true when
  /// Location permission was granted before the board was dismissed.
  Future<void> _openPermissionBoard() async {
    if (widget.user == null) {
      // No user context — open OS app settings directly.
      await PermissionOnboardingService.openSettings();
      await PermissionOnboardingService.refreshLocationStatus();
      return;
    }
    final granted = await PermissionOnboardingScreen.showAsModal(
      context,
      user: widget.user!,
      role: widget.role ?? widget.user!.role,
    );
    if (granted && mounted) {
      setState(() => _hasLocationPermission = true);
      _initializeUserLocation();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    final Widget mapCanvas = SeseUniversalMap(
      // LocationPickerMap uses resolveEmbedded() to pick Mapbox or Google Maps.
      preferredProvider: MapProviderPolicy.resolveEmbedded(),
      mapController: _mapController,
      initialCenter: widget.initialCenter,
      initialZoom: widget.initialZoom,
      showMyLocation: _hasLocationPermission,
      myLocationButtonEnabled: false,
      showRecenterFab: true,
      onRecenterTap: () =>
          _mapController.move(widget.initialCenter, widget.initialZoom),
      onCameraMove: _onCameraMove,
      onCameraIdle: _onCameraIdle,
    );

    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: Stack(
        children: [
          mapCanvas,

          // ── Permission-denied overlay ─────────────────────────────────────
          // Shown instead of a misleading "initializing / check connection"
          // message.  Dismisses live when permission is granted.
          if (!_hasLocationPermission &&
              SeseUniversalMap.debugTileProviderOverride == null)
            Positioned.fill(
              child: Container(
                decoration: BoxDecoration(
                  color: (isDark ? Colors.black : Colors.white)
                      .withValues(alpha: 0.88),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.location_off_rounded,
                      size: 32,
                      color: AppColors.seseGold,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Location access not allowed',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 4),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Text(
                        'The map cannot detect your position.\nTap below to enable Location access.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          height: 1.4,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      key: const Key('location_picker_enable_permission'),
                      onPressed: _openPermissionBoard,
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.seseGold,
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 10,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      icon: const Icon(Icons.verified_user_rounded, size: 16),
                      label: const Text(
                        'Enable Location',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                ),
              ),
            ),

          // ── Center Pin ────────────────────────────────────────────────────
          if (_hasLocationPermission ||
              SeseUniversalMap.debugTileProviderOverride != null)
            IgnorePointer(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 24.0),
                  child: Icon(
                    Icons.location_pin,
                    size: 40,
                    color: Colors.red.shade700,
                  ),
                ),
              ),
            ),

          // ── Address banner overlay ────────────────────────────────────────
          if (_hasLocationPermission ||
              SeseUniversalMap.debugTileProviderOverride != null)
            Positioned(
              left: 12,
              right: 12,
              bottom: 12,
              child: Material(
                color: theme.colorScheme.surface.withValues(alpha: 0.92),
                borderRadius: BorderRadius.circular(8),
                elevation: 4,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      if (_isGeocoding)
                        const Padding(
                          padding: EdgeInsets.only(right: 8),
                          child: SizedBox(
                            width: 14,
                            height: 14,
                            child:
                                CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      else
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: Icon(
                            Icons.place,
                            size: 16,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                      Expanded(
                        child: Text(
                          _isGeocoding
                              ? 'Locating address...'
                              : _address.isEmpty
                                  ? '${_currentCenter.latitude.toStringAsFixed(4)}, ${_currentCenter.longitude.toStringAsFixed(4)}'
                                  : _address,
                          style: const TextStyle(
                              fontSize: 12, fontWeight: FontWeight.w500),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
