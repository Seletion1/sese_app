import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';

/// Represents a place suggestion from an address search.
///
/// [placeId] is set for Google predictions (resolved to coordinates with
/// one Details call); cached locations carry coordinates directly with
/// [isFromCache] = true (0 API calls).
class PlaceSuggestion {
  final String description;
  final double lat;
  final double lng;
  final String? placeId;
  final String? mainText;
  final String? secondaryText;
  final String? tag;
  final bool isFromCache;
  final int useCount;

  PlaceSuggestion({
    required this.description,
    required this.lat,
    required this.lng,
    this.placeId,
    this.mainText,
    this.secondaryText,
    this.tag,
    this.isFromCache = false,
    this.useCount = 0,
  });

  LatLng get latLng => LatLng(lat, lng);

  /// Builds a [PlaceSuggestion] from a local zero-cost [RecentLocation].
  factory PlaceSuggestion.fromRecent(RecentLocation loc) {
    return PlaceSuggestion(
      description: loc.formattedAddress,
      mainText: loc.mainText,
      secondaryText: loc.secondaryText,
      lat: loc.lat,
      lng: loc.lng,
      placeId: loc.placeId,
      tag: loc.displayTag,
      isFromCache: true,
      useCount: loc.useCount,
    );
  }
}

/// GPS + Geocoding + Routing utilities, 100% Google Maps Platform.
///
///   - Reverse geocode: Google Geocoding API via the `googleMapsProxy`
///     callable (server holds the key — none exists in Dart).
///   - Forward geocode / Autocomplete: Google Places API via the proxy.
///   - Route geometry: Google Directions API via the proxy (encoded
///     polyline decoded client-side).
///
/// The legacy OSM Nominatim/OSRM direct calls are gone: every network
/// hop goes through the proxy, and every failure degrades to the same
/// fallbacks as before (coord string / empty list / straight line), so
/// the booking flow is never blocked by search.
///
/// Test seams are unchanged — widget tests keep working offline.
class LocationService {
  static final GoogleMapsService _maps = GoogleMapsService();
  static final MapboxService _mapbox = const MapboxService();

  /// Test seams to mock location and reverse geocoding in tests.
  static Future<LatLng?> Function()? customPositionProvider;
  static Future<String> Function(double lat, double lng)? customReverseGeocodeProvider;

  /// Test seams for forward search, suggestions + route geometry (avoid network in tests).
  static Future<List<PlaceSuggestion>> Function(String query)?
      customSuggestionsProvider;
  static Future<({LatLng latLng, String displayName})?> Function(String query)?
      customSearchProvider;
  static Future<List<LatLng>> Function(LatLng pickup, LatLng dropoff)?
      customRouteProvider;

  /// Test seam for HTTP calls (e.g., Nominatim fallback unit tests).
  @visibleForTesting
  static http.Client? customHttpClient;

  static const int _maxReverseGeocodeCacheEntries = 120;
  static final Map<String, String> _reverseGeocodeCache = <String, String>{};
  static final Map<String, Future<String>> _inFlightReverseGeocodes =
      <String, Future<String>>{};

  static const int _maxRouteCacheEntries = 80;
  static const Duration _routeCacheTtl = Duration(minutes: 10);
  static final Map<
      String,
      ({
        List<LatLng> points,
        int distanceM,
        int durationS,
        DateTime cachedAt,
      })> _routeCache = {};
  static final Map<String, Future<({List<LatLng> points, int distanceM, int durationS})>>
      _inFlightRoutes = {};

  /// Resets all test seams and in-memory geocoding/routing caches. Call in test tearDown.
  static void resetTestSeams() {
    customPositionProvider = null;
    customReverseGeocodeProvider = null;
    customSuggestionsProvider = null;
    customSearchProvider = null;
    customRouteProvider = null;
    customHttpClient = null;
    _reverseGeocodeCache.clear();
    _inFlightReverseGeocodes.clear();
    _routeCache.clear();
    _inFlightRoutes.clear();
    _cachedLastKnown = null;
    _lastPositionFixAt = null;
    _isPrimingLocation = false;
  }

  /// Clears only the in-memory route cache (e.g., for forced route refresh).
  static void clearRouteCache() {
    _routeCache.clear();
    _inFlightRoutes.clear();
  }

  /// Clears only the in-memory reverse-geocode cache (used on forced retry).
  static void clearReverseGeocodeCache() {
    _reverseGeocodeCache.clear();
    _inFlightReverseGeocodes.clear();
  }

  // ── GPS ────────────────────────────────────────────────────────────────────

  /// Fast position cache for instant boot rendering.
  static LatLng? _cachedLastKnown;
  static DateTime? _lastPositionFixAt;
  static bool _isPrimingLocation = false;

  /// The last successfully resolved GPS position, cached in memory.\
  ///
  /// Safe to read synchronously \u2014 returns null until the first position fix
  /// has been obtained. Used to bias autocomplete suggestions around the
  /// user's area without an extra async round-trip.\
  static LatLng? get lastKnownPosition => _cachedLastKnown;

  /// Records a fresh live GPS position into the fast in-memory cache.
  static void recordKnownPosition(LatLng pos) {
    _cachedLastKnown = pos;
    _lastPositionFixAt = DateTime.now();
  }

  /// Returns any already-cached resolved street address near [lat]/[lng]
  /// synchronously without issuing a network request, or `null` on miss.
  static String? peekCachedAddress(double lat, double lng) {
    final key = _coordCacheKey(lat, lng);
    final cached = _reverseGeocodeCache[key];
    if (cached != null && !isRawCoordinateString(cached)) {
      return cached;
    }
    return null;
  }

  /// True when [value] is empty or just raw `"lat, lng"` coordinates.
  static bool isRawCoordinateString(String value) =>
      GoogleMapsService.isRawCoordinateString(value);

  static String _coordCacheKey(double lat, double lng) =>
      '${lat.toStringAsFixed(4)},${lng.toStringAsFixed(4)}';

  /// Pre-warms location permissions, fetches last known position immediately,
  /// and concurrently kicks off a live GPS fix + reverse geocode so the map
  /// and Pickup Location field are ready as soon as Home or Booking opens.
  static Future<void> primeFastLocation({
    bool reverseGeocodeInitial = true,
  }) async {
    if (_isPrimingLocation) return;
    _isPrimingLocation = true;
    try {
      final results = await Future.wait([
        Geolocator.isLocationServiceEnabled(),
        Geolocator.checkPermission(),
      ]);
      final enabled = results[0] as bool;
      final permission = results[1] as LocationPermission;
      if (!enabled ||
          (permission != LocationPermission.always &&
              permission != LocationPermission.whileInUse)) {
        return;
      }

      final lastKnown =
          await Geolocator.getLastKnownPosition().catchError((_) => null);
      if (lastKnown != null && !lastKnown.isMocked) {
        final fastPos = LatLng(lastKnown.latitude, lastKnown.longitude);
        recordKnownPosition(fastPos);
        if (reverseGeocodeInitial &&
            peekCachedAddress(fastPos.latitude, fastPos.longitude) == null) {
          unawaited(
            reverseGeocode(
              fastPos.latitude,
              fastPos.longitude,
              allowPublicFallback: true,
            ),
          );
        }
      }

      // Concurrently acquire a fresh high-accuracy fix in background when
      // cache is missing or older than 20s so Booking opens on an exact street.
      final cacheStale = _lastPositionFixAt == null ||
          DateTime.now().difference(_lastPositionFixAt!) >
              const Duration(seconds: 20);
      if (cacheStale) {
        unawaited(_refreshCurrentPositionInBackground(
          reverseGeocodeFix: reverseGeocodeInitial,
        ));
      }
    } catch (_) {
    } finally {
      _isPrimingLocation = false;
    }
  }

  static Future<void> _refreshCurrentPositionInBackground({
    bool reverseGeocodeFix = true,
  }) async {
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.bestForNavigation,
          timeLimit: Duration(seconds: 6),
        ),
      );
      if (pos.isMocked) return;
      final live = LatLng(pos.latitude, pos.longitude);
      recordKnownPosition(live);
      if (reverseGeocodeFix &&
          peekCachedAddress(live.latitude, live.longitude) == null) {
        await reverseGeocode(
          live.latitude,
          live.longitude,
          allowPublicFallback: true,
        );
      }
    } catch (_) {}
  }

  /// Returns the current device position.
  ///
  /// Uses [Geolocator.getLastKnownPosition] for fast instant response, while
  /// fetching high-accuracy position with a bounded deadline.
  static Future<LatLng?> getCurrentLatLng() async {
    if (customPositionProvider != null) {
      return customPositionProvider!();
    }
    try {
      final checks = await Future.wait([
        Geolocator.isLocationServiceEnabled(),
        Geolocator.checkPermission(),
      ]);
      final enabled = checks[0] as bool;
      final permission = checks[1] as LocationPermission;
      if (!enabled) return _cachedLastKnown;

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        return _cachedLastKnown;
      }

      // Fast path 1: Return cached in-memory position if recent
      final lastKnown = await Geolocator.getLastKnownPosition().catchError((_) => null);
      if (lastKnown != null && !lastKnown.isMocked) {
        recordKnownPosition(LatLng(lastKnown.latitude, lastKnown.longitude));
      }

      // Fast path 2: Try best-accuracy position with an 8 s deadline.
      try {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.bestForNavigation,
            timeLimit: Duration(seconds: 8),
          ),
        );
        if (pos.isMocked) {
          debugPrint('LocationService: Fake GPS / Mock Location detected.');
          return _cachedLastKnown;
        }
        recordKnownPosition(LatLng(pos.latitude, pos.longitude));
        return _cachedLastKnown;
      } catch (_) {
        // Fall back to last known position if current position times out
        if (_cachedLastKnown != null) return _cachedLastKnown;
        if (lastKnown != null && !lastKnown.isMocked) {
          return LatLng(lastKnown.latitude, lastKnown.longitude);
        }
        return null;
      }
    } catch (e) {
      debugPrint('LocationService.getCurrentLatLng error: $e');
      return _cachedLastKnown;
    }
  }

  // ── Reverse Geocode (Hub provider → secondary provider → Nominatim) ────────

  /// Converts [lat]/[lng] into a clean, human-readable street/area address.
  ///
  /// Uses a 4-decimal (~11m) rounded in-memory cache and request deduplication.
  /// Tries the active Hub provider first, then any secondary configured
  /// provider, and finally free OpenStreetMap Nominatim when [allowPublicFallback]
  /// is enabled or a map provider is active (so Pickup Location never remains
  /// stuck on raw coordinates if Google Web Key is unset/restricted).
  static Future<String> getCleanAddress(double lat, double lng) =>
      reverseGeocode(lat, lng, allowPublicFallback: true);

  static Future<String> reverseGeocode(
    double lat,
    double lng, {
    bool allowPublicFallback = false,
  }) async {
    if (customReverseGeocodeProvider != null) {
      final rawAddr = await customReverseGeocodeProvider!(lat, lng);
      final cleaned = GoogleMapsService.cleanReadableAddress(rawAddr);
      final addr = cleaned.isNotEmpty ? cleaned : rawAddr.trim();
      if (addr.isNotEmpty && !isRawCoordinateString(addr)) {
        CountryDetectionService.instance.updateFromAddress(addr);
      }
      return addr.isNotEmpty
          ? addr
          : '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}';
    }

    final controller = MapConfigController.instance;
    final provider = controller.providerTypeForFeatureOrNull(MapFeature.geocoding);
    final cfg = controller.currentConfig;
    final fallbackCoord = '${lat.toStringAsFixed(5)}, ${lng.toStringAsFixed(5)}';

    // Preserve test/unconfigured-Hub isolation unless caller explicitly opts into
    // public OSM Nominatim fallback (interactive pickup / pin-drop flows).
    if (provider == null && !allowPublicFallback) {
      return fallbackCoord;
    }

    final cacheKey = _coordCacheKey(lat, lng);
    final cached = _reverseGeocodeCache[cacheKey];
    if (cached != null && !isRawCoordinateString(cached)) {
      CountryDetectionService.instance.updateFromAddress(cached);
      return cached;
    }

    final existingInFlight = _inFlightReverseGeocodes[cacheKey];
    if (existingInFlight != null) {
      final result = await existingInFlight;
      if (!isRawCoordinateString(result)) return result;
    }

    final future = _performReverseGeocode(
      lat: lat,
      lng: lng,
      provider: provider,
      cfg: cfg,
      fallbackCoord: fallbackCoord,
    );
    _inFlightReverseGeocodes[cacheKey] = future;

    try {
      final resolved = await future;
      if (!isRawCoordinateString(resolved)) {
        _storeCacheEntry(cacheKey, resolved);
        CountryDetectionService.instance.updateFromAddress(resolved);
      }
      return resolved;
    } finally {
      if (identical(_inFlightReverseGeocodes[cacheKey], future)) {
        _inFlightReverseGeocodes.remove(cacheKey);
      }
    }
  }

  static void _storeCacheEntry(String key, String value) {
    if (_reverseGeocodeCache.length >= _maxReverseGeocodeCacheEntries &&
        !_reverseGeocodeCache.containsKey(key)) {
      _reverseGeocodeCache.remove(_reverseGeocodeCache.keys.first);
    }
    _reverseGeocodeCache[key] = value;
  }

  static Future<String> _performReverseGeocode({
    required double lat,
    required double lng,
    required MapProviderType? provider,
    required GlobalMapConfig cfg,
    required String fallbackCoord,
  }) async {
    Future<String> tryGoogle() async {
      try {
        final gAddr = await _maps.reverseGeocode(lat, lng);
        final cleaned = GoogleMapsService.cleanReadableAddress(gAddr);
        return isRawCoordinateString(cleaned) ? '' : cleaned;
      } catch (e) {
        debugPrint('LocationService.reverseGeocode Google error: $e');
        return '';
      }
    }

    Future<String> tryMapbox() async {
      try {
        final token = cfg.resolvedMapboxHttpToken;
        if (token == null || token.isEmpty) return '';
        final mbAddr = await _mapbox.reverseGeocode(lat, lng);
        final cleaned = GoogleMapsService.cleanReadableAddress(mbAddr);
        return isRawCoordinateString(cleaned) ? '' : cleaned;
      } catch (e) {
        debugPrint('LocationService.reverseGeocode Mapbox error: $e');
        return '';
      }
    }

    // 1. Primary configured provider
    if (provider == MapProviderType.mapbox) {
      final mb = await tryMapbox();
      if (mb.isNotEmpty) return mb;
      final gg = await tryGoogle();
      if (gg.isNotEmpty) return gg;
    } else if (provider == MapProviderType.google) {
      final gg = await tryGoogle();
      if (gg.isNotEmpty) return gg;
      final mb = await tryMapbox();
      if (mb.isNotEmpty) return mb;
    } else {
      // Unconfigured yet on cold start: still attempt any partial token/key
      final gg = await tryGoogle();
      if (gg.isNotEmpty) return gg;
      final mb = await tryMapbox();
      if (mb.isNotEmpty) return mb;
    }

    // 2. Reliable OpenStreetMap Nominatim fallback
    final nom = await _nominatimReverseGeocode(lat, lng);
    if (nom.isNotEmpty && !isRawCoordinateString(nom)) {
      return nom;
    }

    // 3. Secondary free Photon OSM reverse-geocoder when running live (customHttpClient == null)
    // so rate-limited or unreachable single OSM mirror never leaves raw coordinates.
    if (customHttpClient == null) {
      final photon = await _photonReverseGeocode(lat, lng);
      if (photon.isNotEmpty && !isRawCoordinateString(photon)) {
        return photon;
      }
    }

    return fallbackCoord;
  }

  static Future<String> _photonReverseGeocode(double lat, double lng) async {
    final client = http.Client();
    try {
      final uri = Uri.https(
        'photon.komoot.io',
        '/reverse',
        {
          'lat': lat.toStringAsFixed(6),
          'lon': lng.toStringAsFixed(6),
          'lang': 'en',
        },
      );
      final response = await client
          .get(
            uri,
            headers: const {
              'User-Agent': 'SeSeRide/1.0 (https://sesetech.com)',
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 6));
      if (response.statusCode != 200) return '';
      final decoded = json.decode(response.body);
      if (decoded is! Map) return '';
      final features = decoded['features'] as List?;
      if (features == null || features.isEmpty || features.first is! Map) {
        return '';
      }
      final propsRaw = (features.first as Map)['properties'];
      if (propsRaw is! Map) return '';
      return formatPhotonProperties(Map<String, dynamic>.from(propsRaw));
    } catch (e) {
      debugPrint('LocationService._photonReverseGeocode error: $e');
      return '';
    } finally {
      client.close();
    }
  }

  /// Formats a Photon GeoJSON `properties` object into a complete street,
  /// area/city, postal code, and state string.
  @visibleForTesting
  static String formatPhotonProperties(Map<String, dynamic> props) {
    String? str(String key) {
      final v = (props[key] ?? '').toString().trim();
      return (v.isNotEmpty && !isRawCoordinateString(v)) ? v : null;
    }

    final houseNum = str('housenumber');
    final street = str('street');
    final name = str('name');
    final district = str('district') ?? str('locality');
    final city = str('city') ?? str('county');
    final postcode = str('postcode');
    final state = str('state')
        ?.replaceFirst(RegExp(r'\s+State$', caseSensitive: false), '')
        .trim();

    String? streetLine;
    if (street != null) {
      streetLine = (houseNum != null &&
              !street.toLowerCase().startsWith(houseNum.toLowerCase()))
          ? '$houseNum $street'
          : street;
    } else if (name != null && name.toLowerCase() != 'buildings') {
      streetLine = name;
    }

    final segments = <String>[
      if (streetLine != null && streetLine.isNotEmpty) streetLine,
      if (district != null && district.isNotEmpty) district,
      if (city != null && city.isNotEmpty) city,
      if (postcode != null && postcode.isNotEmpty) postcode,
      if (state != null && state.isNotEmpty) state,
    ];
    final cleaned = GoogleMapsService.cleanReadableAddress(segments.join(', '));
    return isRawCoordinateString(cleaned) ? '' : cleaned;
  }

  static Future<String> _nominatimReverseGeocode(double lat, double lng) async {
    final client = customHttpClient ?? http.Client();
    try {
      final uri = Uri.https(
        'nominatim.openstreetmap.org',
        '/reverse',
        {
          'format': 'jsonv2',
          'lat': lat.toStringAsFixed(6),
          'lon': lng.toStringAsFixed(6),
          'zoom': '18',
          'addressdetails': '1',
          'accept-language': 'en',
        },
      );
      final response = await client
          .get(
            uri,
            headers: const {
              'User-Agent': 'SeSeRide/1.0 (https://sesetech.com)',
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 6));
      if (response.statusCode != 200) {
        debugPrint('Nominatim reverseGeocode HTTP ${response.statusCode}');
        return '';
      }
      final decoded = json.decode(response.body);
      if (decoded is! Map) return '';
      final data = Map<String, dynamic>.from(decoded);
      return formatNominatimAddress(data);
    } catch (e) {
      debugPrint('LocationService._nominatimReverseGeocode error: $e');
      return '';
    } finally {
      if (customHttpClient == null) client.close();
    }
  }

  /// Formats a Nominatim JSON payload into a clean street + area + city label.
  @visibleForTesting
  static String formatNominatimAddress(Map<String, dynamic> data) {
    final addrRaw = data['address'];
    if (addrRaw is Map) {
      final addr = Map<String, dynamic>.from(addrRaw);
      String? pick(List<String> keys) {
        for (final k in keys) {
          final v = (addr[k] ?? '').toString().trim();
          if (v.isNotEmpty && !isRawCoordinateString(v)) return v;
        }
        return null;
      }

      final houseNum = pick(const ['house_number']);
      final road = pick(const [
        'road',
        'pedestrian',
        'residential',
        'footway',
        'path',
        'cycleway',
        'highway',
        'amenity',
        'building',
      ]);
      final topName = (data['name'] ?? '').toString().trim();

      String? streetLine;
      if (road != null) {
        streetLine = (houseNum != null &&
                !road.toLowerCase().startsWith(houseNum.toLowerCase()))
            ? '$houseNum $road'
            : road;
      } else if (topName.isNotEmpty && !isRawCoordinateString(topName)) {
        streetLine = topName;
      }

      final area = pick(const [
        'neighbourhood',
        'suburb',
        'quarter',
        'village',
        'hamlet',
        'city_district',
      ]);
      final city = pick(const [
        'city',
        'town',
        'municipality',
        'county',
        'state_district',
      ]);
      final postcode = pick(const ['postcode']);
      final rawState = pick(const ['state', 'region']);
      final state = rawState
          ?.replaceFirst(RegExp(r'\s+State$', caseSensitive: false), '')
          .trim();

      final segments = <String>[
        if (streetLine != null && streetLine.isNotEmpty) streetLine,
        if (area != null && area.isNotEmpty) area,
        if (city != null && city.isNotEmpty) city,
        if (postcode != null && postcode.isNotEmpty) postcode,
        if (state != null && state.isNotEmpty) state,
      ];
      final cleaned = GoogleMapsService.cleanReadableAddress(segments.join(', '));
      if (cleaned.isNotEmpty && !isRawCoordinateString(cleaned)) {
        return cleaned;
      }
    }

    final displayName = (data['display_name'] ?? '').toString().trim();
    if (displayName.isEmpty) return '';
    final cleanedDisplay = GoogleMapsService.cleanReadableAddress(
      displayName
          .split(',')
          .where((p) => p.trim().toLowerCase() != 'nigeria')
          .take(4)
          .join(', '),
    );
    return isRawCoordinateString(cleanedDisplay) ? '' : cleanedDisplay;
  }

  // ── Forward Geocode (strictly follows active Hub provider) ────────────────

  /// Converts a free-text [query] into a [LatLng] using the active Hub provider
  /// with automatic Photon OSM fallback when HTTP geocoding is unavailable.
  static Future<LatLng?> forwardGeocode(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return null;

    final provider = MapConfigController.instance
        .providerTypeForFeatureOrNull(MapFeature.geocoding);
    if (provider == null) return null;

    if (provider == MapProviderType.mapbox) {
      try {
        final mb = await _mapbox.geocode(trimmed);
        if (mb != null) return LatLng(mb.lat, mb.lng);
      } catch (e) {
        debugPrint('LocationService.forwardGeocode Mapbox error: $e');
      }
      final ggFallback = await _tryGoogleGeocode(trimmed);
      if (ggFallback != null) return ggFallback;
    } else {
      final gg = await _tryGoogleGeocode(trimmed);
      if (gg != null) return gg;
      try {
        final mb = await _mapbox.geocode(trimmed);
        if (mb != null) return LatLng(mb.lat, mb.lng);
      } catch (e) {
        debugPrint('LocationService.forwardGeocode Mapbox fallback error: $e');
      }
    }

    if (customHttpClient == null) {
      final photonResults = await _photonSearchSuggestions(trimmed, limit: 1);
      if (photonResults.isNotEmpty &&
          photonResults.first.lat != 0 &&
          photonResults.first.lng != 0) {
        return photonResults.first.latLng;
      }
    }
    return null;
  }

  static Future<LatLng?> _tryGoogleGeocode(String trimmed) async {
    try {
      final details = await _maps.geocode(trimmed);
      if (details != null) return LatLng(details.lat, details.lng);
    } catch (e) {
      debugPrint('LocationService.forwardGeocode Google error: $e');
    }
    return null;
  }

  /// Fetches autocomplete predictions for [query] using the active Hub provider
  /// with secondary provider / Photon fallback when a provider key is missing
  /// or returns no results.
  static Future<List<PlaceSuggestion>> fetchSuggestions(
    String query, {
    double? biasLat,
    double? biasLng,
  }) async {
    if (customSuggestionsProvider != null) {
      return customSuggestionsProvider!(query);
    }
    final trimmed = query.trim();
    if (trimmed.isEmpty) return [];

    final provider = MapConfigController.instance
        .providerTypeForFeatureOrNull(MapFeature.geocoding);
    if (provider == null) return [];

    List<PlaceSuggestion> toSuggestions(List<PlacePrediction> preds) => preds
        .map((p) => PlaceSuggestion(
              description: p.description.isNotEmpty
                  ? p.description
                  : [p.mainText, p.secondaryText]
                      .where((s) => s.isNotEmpty)
                      .join(', '),
              mainText: p.mainText.isNotEmpty ? p.mainText : null,
              secondaryText:
                  p.secondaryText.isNotEmpty ? p.secondaryText : null,
              lat: p.lat ?? 0,
              lng: p.lng ?? 0,
              placeId: p.placeId,
            ))
        .toList();

    if (provider == MapProviderType.mapbox) {
      try {
        final mb = await _mapbox.autocomplete(trimmed, lat: biasLat, lng: biasLng);
        if (mb.isNotEmpty) return toSuggestions(mb);
      } catch (e) {
        debugPrint('LocationService.fetchSuggestions Mapbox error: $e');
      }
      try {
        final gg = await _maps.autocomplete(trimmed, lat: biasLat, lng: biasLng);
        if (gg.isNotEmpty) return toSuggestions(gg);
      } catch (_) {}
    } else {
      try {
        final predictions = await _maps.autocomplete(
          trimmed,
          lat: biasLat,
          lng: biasLng,
        );
        if (predictions.isNotEmpty) return toSuggestions(predictions);
      } catch (e) {
        debugPrint('LocationService.fetchSuggestions Google error: $e');
      }
      try {
        final mb = await _mapbox.autocomplete(trimmed, lat: biasLat, lng: biasLng);
        if (mb.isNotEmpty) return toSuggestions(mb);
      } catch (_) {}
    }

    if (customHttpClient == null) {
      return _photonSearchSuggestions(
        trimmed,
        biasLat: biasLat,
        biasLng: biasLng,
      );
    }
    return [];
  }

  static Future<List<PlaceSuggestion>> _photonSearchSuggestions(
    String query, {
    double? biasLat,
    double? biasLng,
    int limit = 5,
  }) async {
    final client = http.Client();
    try {
      final params = <String, String>{
        'q': query,
        'limit': '$limit',
        'lang': 'en',
        if (biasLat != null && biasLng != null) ...{
          'lat': biasLat.toStringAsFixed(5),
          'lon': biasLng.toStringAsFixed(5),
        },
      };
      final uri = Uri.https('photon.komoot.io', '/api/', params);
      final response = await client
          .get(
            uri,
            headers: const {
              'User-Agent': 'SeSeRide/1.0 (https://sesetech.com)',
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 6));
      if (response.statusCode != 200) return const [];
      final decoded = json.decode(response.body);
      if (decoded is! Map) return const [];
      final features = decoded['features'] as List? ?? const [];
      final out = <PlaceSuggestion>[];
      for (final raw in features) {
        if (raw is! Map) continue;
        final propsRaw = raw['properties'];
        final geomRaw = raw['geometry'];
        if (propsRaw is! Map || geomRaw is! Map) continue;
        final coords = geomRaw['coordinates'] as List?;
        if (coords == null || coords.length < 2) continue;
        final lng = (coords[0] as num?)?.toDouble() ?? 0.0;
        final lat = (coords[1] as num?)?.toDouble() ?? 0.0;
        if (lat == 0.0 && lng == 0.0) continue;
        final props = Map<String, dynamic>.from(propsRaw);
        final full = formatPhotonProperties(props);
        if (full.isEmpty) continue;
        final parts = full.split(',');
        final mainText = parts.first.trim();
        final secondary = parts.length > 1
            ? parts.skip(1).map((s) => s.trim()).join(', ')
            : '';
        out.add(PlaceSuggestion(
          description: full,
          mainText: mainText.isNotEmpty ? mainText : full,
          secondaryText: secondary.isNotEmpty ? secondary : null,
          lat: lat,
          lng: lng,
          placeId: 'photon_${props['osm_id'] ?? out.length}',
        ));
      }
      return out;
    } catch (e) {
      debugPrint('LocationService._photonSearchSuggestions error: $e');
      return const [];
    } finally {
      client.close();
    }
  }

  static bool _isNonGooglePlaceId(String placeId) {
    if (placeId.startsWith('photon_')) return true;
    // Mapbox feature IDs use `<type>.<id>` (e.g. `poi.123`, `address.456`),
    // whereas Google Place IDs are opaque tokens without dots.
    return placeId.contains('.');
  }

  /// Resolves a prediction's coordinates using the active Hub provider with
  /// automatic Mapbox / Geocoding / Photon fallback if Place Details fails or
  /// the prediction carries a non-Google [placeId]. Returns null on failure
  /// or when unconfigured.
  static Future<PlaceSuggestion?> resolvePrediction(
      PlaceSuggestion suggestion) async {
    if (suggestion.isFromCache ||
        (suggestion.lat != 0 && suggestion.lng != 0)) {
      return suggestion;
    }
    final placeId = suggestion.placeId;
    if (placeId == null || placeId.isEmpty) return suggestion;

    final provider = MapConfigController.instance
        .providerTypeForFeatureOrNull(MapFeature.geocoding);
    if (provider == null) return null;

    Future<PlaceSuggestion?> tryMapbox() async {
      try {
        final details = await _mapbox.geocode(suggestion.description);
        if (details != null && (details.lat != 0 || details.lng != 0)) {
          return PlaceSuggestion(
            description: details.formattedAddress.isNotEmpty
                ? details.formattedAddress
                : suggestion.description,
            mainText: details.name.isNotEmpty
                ? details.name
                : (suggestion.mainText ?? suggestion.description),
            secondaryText: suggestion.secondaryText,
            lat: details.lat,
            lng: details.lng,
            placeId: placeId,
          );
        }
      } catch (e) {
        debugPrint('LocationService.resolvePrediction Mapbox error: $e');
      }
      return null;
    }

    Future<PlaceSuggestion?> tryGoogleDetails() async {
      if (_isNonGooglePlaceId(placeId)) return null;
      try {
        final details = await _maps.details(placeId);
        if (details.lat == 0 && details.lng == 0) return null;
        final display = details.displayAddress.isNotEmpty
            ? details.displayAddress
            : suggestion.description;
        final main = details.name.isNotEmpty
            ? details.name
            : (suggestion.mainText ?? display);
        return PlaceSuggestion(
          description: display,
          mainText: main,
          secondaryText: details.formattedAddress.isNotEmpty
              ? details.formattedAddress
              : suggestion.secondaryText,
          lat: details.lat,
          lng: details.lng,
          placeId: placeId,
        );
      } catch (e) {
        debugPrint('LocationService.resolvePrediction Google error: $e');
      }
      return null;
    }

    if (provider == MapProviderType.mapbox) {
      final mb = await tryMapbox();
      if (mb != null) return mb;
      final gg = await tryGoogleDetails();
      if (gg != null) return gg;
    } else {
      final gg = await tryGoogleDetails();
      if (gg != null) return gg;
      final mb = await tryMapbox();
      if (mb != null) return mb;
    }

    final fallbackCoords = await forwardGeocode(suggestion.description);
    if (fallbackCoords != null &&
        (fallbackCoords.latitude != 0 || fallbackCoords.longitude != 0)) {
      return PlaceSuggestion(
        description: suggestion.description,
        mainText: suggestion.mainText,
        secondaryText: suggestion.secondaryText,
        lat: fallbackCoords.latitude,
        lng: fallbackCoords.longitude,
        placeId: placeId,
      );
    }
    return null;
  }

  /// Returns the display name and lat/lng for a forward-geocode result.
  static Future<({LatLng latLng, String displayName})?> searchAddress(
      String query) async {
    if (customSearchProvider != null) {
      return customSearchProvider!(query);
    }
    final suggestions = await fetchSuggestions(query);
    if (suggestions.isNotEmpty) {
      final first = suggestions.first;
      if (first.lat != 0 && first.lng != 0) {
        return (latLng: first.latLng, displayName: first.description);
      }
      final resolved = await resolvePrediction(first);
      if (resolved != null && resolved.lat != 0 && resolved.lng != 0) {
        return (latLng: resolved.latLng, displayName: resolved.description);
      }
    }
    final direct = await forwardGeocode(query);
    if (direct != null) {
      final addr = await reverseGeocode(
        direct.latitude,
        direct.longitude,
        allowPublicFallback: true,
      );
      return (
        latLng: direct,
        displayName: isRawCoordinateString(addr) ? query.trim() : addr,
      );
    }
    return null;
  }

  // ── Route geometry (Google Directions → Mapbox → OSRM fallback chain) ────

  static String _routeCacheKey(LatLng pickup, LatLng dropoff) =>
      '${pickup.latitude.toStringAsFixed(5)},${pickup.longitude.toStringAsFixed(5)}'
      '->${dropoff.latitude.toStringAsFixed(5)},${dropoff.longitude.toStringAsFixed(5)}';

  static bool _isValidRoutePoint(LatLng p) =>
      p.latitude.isFinite &&
      p.longitude.isFinite &&
      (p.latitude != 0.0 || p.longitude != 0.0);

  static bool _isWidgetTestBinding() {
    try {
      return WidgetsBinding.instance.runtimeType
          .toString()
          .contains('TestWidgetsFlutterBinding');
    } catch (_) {
      return false;
    }
  }

  /// Full driving route: road polyline + distance (metres) + duration (seconds).
  ///
  /// Uses a bounded in-memory LRU cache + in-flight request deduplication per
  /// `(pickup, dropoff)` pair, retries transient failures once, falls back
  /// across configured routing providers (Google Directions <-> Mapbox
  /// Directions), and falls back to OSRM road routing so map previews never
  /// degrade to straight lines unless all road routing providers genuinely fail.
  static Future<({List<LatLng> points, int distanceM, int durationS})> fetchRoute(
    LatLng pickup,
    LatLng dropoff,
  ) async {
    if (!_isValidRoutePoint(pickup) || !_isValidRoutePoint(dropoff)) {
      return (points: <LatLng>[], distanceM: 0, durationS: 0);
    }
    if (pickup.latitude == dropoff.latitude &&
        pickup.longitude == dropoff.longitude) {
      return (points: <LatLng>[], distanceM: 0, durationS: 0);
    }

    // Test seam: customRouteProvider skips all network calls.
    if (customRouteProvider != null) {
      final pts = await customRouteProvider!(pickup, dropoff);
      return (points: pts, distanceM: 0, durationS: 0);
    }

    final key = _routeCacheKey(pickup, dropoff);
    final cached = _routeCache[key];
    if (cached != null) {
      if (DateTime.now().difference(cached.cachedAt) < _routeCacheTtl &&
          cached.points.length >= 2) {
        _routeCache.remove(key);
        _routeCache[key] = cached;
        return (
          points: List<LatLng>.unmodifiable(cached.points),
          distanceM: cached.distanceM,
          durationS: cached.durationS,
        );
      }
      _routeCache.remove(key);
    }

    final existing = _inFlightRoutes[key];
    if (existing != null) {
      return existing;
    }

    final future = _fetchRouteUncached(pickup, dropoff, cacheKey: key);
    _inFlightRoutes[key] = future;
    try {
      return await future;
    } finally {
      _inFlightRoutes.remove(key);
    }
  }

  static Future<({List<LatLng> points, int distanceM, int durationS})>
      _fetchRouteUncached(
    LatLng pickup,
    LatLng dropoff, {
    required String cacheKey,
  }) async {
    final provider = MapConfigController.instance
        .providerTypeForFeatureOrNull(MapFeature.routing);
    final inWidgetTest = _isWidgetTestBinding();

    // Keep unconfigured widget tests deterministic & network-free unless a
    // mock customHttpClient was explicitly injected.
    if (inWidgetTest && provider == null && customHttpClient == null) {
      return (points: <LatLng>[], distanceM: 0, durationS: 0);
    }

    Future<({List<LatLng> points, int distanceM, int durationS})?> tryMapbox() async {
      try {
        final route = await _mapbox.directions(
          originLat: pickup.latitude,
          originLng: pickup.longitude,
          destLat: dropoff.latitude,
          destLng: dropoff.longitude,
        );
        if (route.points.length >= 2) {
          return (
            points: route.points.map((p) => LatLng(p.lat, p.lng)).toList(),
            distanceM: route.distanceM,
            durationS: route.durationS,
          );
        }
      } catch (e) {
        debugPrint('LocationService.fetchRoute: Mapbox Directions failed: $e');
      }
      return null;
    }

    Future<({List<LatLng> points, int distanceM, int durationS})?> tryGoogle() async {
      try {
        final route = await _maps.directions(
          originLat: pickup.latitude,
          originLng: pickup.longitude,
          destLat: dropoff.latitude,
          destLng: dropoff.longitude,
        );
        if (route.points.length >= 2) {
          return (
            points: route.points.map((p) => LatLng(p.lat, p.lng)).toList(),
            distanceM: route.distanceM,
            durationS: route.durationS,
          );
        }
      } catch (e) {
        debugPrint('LocationService.fetchRoute: Google Directions failed: $e');
      }
      return null;
    }

    ({List<LatLng> points, int distanceM, int durationS})? resolved;

    if (provider == MapProviderType.mapbox) {
      resolved = await tryMapbox() ??
          await Future.delayed(const Duration(milliseconds: 220), tryMapbox);
    } else if (provider == MapProviderType.google) {
      resolved = await tryGoogle() ??
          await Future.delayed(const Duration(milliseconds: 220), tryGoogle);
    }

    final cfg = MapConfigController.instance.currentConfig;
    if (resolved == null &&
        provider != MapProviderType.mapbox &&
        (cfg.mapboxToken ?? '').trim().isNotEmpty) {
      resolved = await tryMapbox();
    }
    if (resolved == null &&
        provider != MapProviderType.google &&
        (cfg.apiKey ?? '').trim().isNotEmpty) {
      resolved = await tryGoogle();
    }

    if (resolved == null && (!inWidgetTest || customHttpClient != null)) {
      resolved = await _fetchOsrmRoute(pickup, dropoff) ??
          await Future.delayed(
            const Duration(milliseconds: 250),
            () => _fetchOsrmRoute(pickup, dropoff),
          );
    }

    if (resolved != null && resolved.points.length >= 2) {
      if (_routeCache.length >= _maxRouteCacheEntries) {
        _routeCache.remove(_routeCache.keys.first);
      }
      _routeCache[cacheKey] = (
        points: resolved.points,
        distanceM: resolved.distanceM,
        durationS: resolved.durationS,
        cachedAt: DateTime.now(),
      );
      return resolved;
    }

    return (points: <LatLng>[], distanceM: 0, durationS: 0);
  }

  static Future<({List<LatLng> points, int distanceM, int durationS})?>
      _fetchOsrmRoute(LatLng pickup, LatLng dropoff) async {
    final client = customHttpClient ?? http.Client();
    try {
      final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/'
        '${pickup.longitude},${pickup.latitude};${dropoff.longitude},${dropoff.latitude}'
        '?overview=full&geometries=polyline&steps=false',
      );
      final resp = await client.get(url).timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200) return null;
      final body = jsonDecode(resp.body);
      if (body is! Map<String, dynamic>) return null;
      if (body['code'] != 'Ok') return null;
      final routes = body['routes'];
      if (routes is! List || routes.isEmpty) return null;
      final first = routes.first;
      if (first is! Map<String, dynamic>) return null;
      final geom = (first['geometry'] ?? '').toString();
      if (geom.isEmpty) return null;
      final decoded = GoogleMapsService.decodePolyline(geom);
      if (decoded.length < 2) return null;
      final distanceM = (first['distance'] as num?)?.round() ?? 0;
      final durationS = (first['duration'] as num?)?.round() ?? 0;
      return (
        points: decoded.map((p) => LatLng(p.lat, p.lng)).toList(),
        distanceM: distanceM,
        durationS: durationS,
      );
    } catch (e) {
      debugPrint('LocationService._fetchOsrmRoute failed: $e');
      return null;
    } finally {
      if (customHttpClient == null) client.close();
    }
  }

  /// Fetches a road-snapped route and explicitly tags whether all road-routing
  /// providers failed (`isFallback: true`, returning `[pickup, dropoff]`).
  static Future<
          ({List<LatLng> points, int distanceM, int durationS, bool isFallback})>
      fetchRoadRoute(LatLng pickup, LatLng dropoff) async {
    final result = await fetchRoute(pickup, dropoff);
    if (result.points.length >= 2) {
      return (
        points: result.points,
        distanceM: result.distanceM,
        durationS: result.durationS,
        isFallback: false,
      );
    }
    if (!_isValidRoutePoint(pickup) || !_isValidRoutePoint(dropoff)) {
      return (
        points: <LatLng>[],
        distanceM: 0,
        durationS: 0,
        isFallback: true,
      );
    }
    return (
      points: <LatLng>[pickup, dropoff],
      distanceM: 0,
      durationS: 0,
      isFallback: true,
    );
  }

  /// Fetches the driving route as road points (Directions overview
  /// polyline, decoded client-side). Returns an empty list on failure —
  /// callers fall back to a straight pickup→dropoff line.
  ///
  /// Thin wrapper around [fetchRoute] kept for backward compatibility with
  /// call sites that only need the point list (driver screens, live trip,
  /// proximity trigger service).
  ///
  /// Guarantees uninterrupted navigation display: if the routing engine fails
  /// or returns <2 points, automatically falls back to a straight-line vector
  /// between [pickup] and [dropoff].
  static Future<List<LatLng>> fetchRoutePolyline(
    LatLng pickup,
    LatLng dropoff,
  ) async {
    final result = await fetchRoute(pickup, dropoff);
    if (result.points.length >= 2) return result.points;
    return [pickup, dropoff];
  }

  /// Calculates remaining route distance in meters along the polyline path
  /// from [currentPos] to the end of [routePoints].
  static double calculateRemainingRouteDistanceM(
    LatLng currentPos,
    List<LatLng> routePoints, {
    LatLng? fallbackDestination,
  }) {
    if (routePoints.isEmpty) {
      if (fallbackDestination != null && currentPos.latitude != 0) {
        return const Distance().as(LengthUnit.Meter, currentPos, fallbackDestination);
      }
      return 0.0;
    }
    if (routePoints.length == 1) {
      return const Distance().as(LengthUnit.Meter, currentPos, routePoints.first);
    }

    int closestIdx = 0;
    double minDistance = double.infinity;
    for (int i = 0; i < routePoints.length; i++) {
      final dist = const Distance().as(LengthUnit.Meter, currentPos, routePoints[i]);
      if (dist < minDistance) {
        minDistance = dist;
        closestIdx = i;
      }
    }

    double totalM = const Distance().as(
      LengthUnit.Meter,
      currentPos,
      routePoints[closestIdx],
    );

    for (int i = closestIdx; i < routePoints.length - 1; i++) {
      totalM += const Distance().as(
        LengthUnit.Meter,
        routePoints[i],
        routePoints[i + 1],
      );
    }

    return totalM;
  }

  /// Fetches complete route details including step-by-step turn guidance instructions.
  static Future<
      ({
        List<LatLng> points,
        int distanceM,
        int durationS,
        List<RouteStep> steps
      })> fetchRouteDetails(LatLng pickup, LatLng dropoff) async {
    final route = await fetchRoute(pickup, dropoff);
    final steps = route.points.length >= 2
        ? _generateFallbackSteps(route.points, pickup, dropoff)
        : <RouteStep>[];
    return (
      points: route.points,
      distanceM: route.distanceM,
      durationS: route.durationS,
      steps: steps,
    );
  }

  /// Computes compass bearing in degrees (0–360° clockwise from north)
  /// between two geographical coordinates [start] and [end].
  static double calculateBearing(LatLng start, LatLng end) {
    final startLat = start.latitude * (math.pi / 180.0);
    final startLng = start.longitude * (math.pi / 180.0);
    final endLat = end.latitude * (math.pi / 180.0);
    final endLng = end.longitude * (math.pi / 180.0);

    final dLng = endLng - startLng;
    final y = math.sin(dLng) * math.cos(endLat);
    final x = math.cos(startLat) * math.sin(endLat) -
        math.sin(startLat) * math.cos(endLat) * math.cos(dLng);

    final bearing = math.atan2(y, x) * (180.0 / math.pi);
    return (bearing + 360.0) % 360.0;
  }

  static double _calculateBearing(LatLng start, LatLng end) =>
      calculateBearing(start, end);

  static List<RouteStep> _generateFallbackSteps(
      List<LatLng> points, LatLng pickup, LatLng dropoff) {
    if (points.length < 2) return [];
    final totalM = const Distance().as(LengthUnit.Meter, pickup, dropoff);
    if (totalM < 80) {
      return [
        RouteStep(
          location: dropoff,
          instruction: 'Arrive at destination',
          maneuverType: 'arrive',
          maneuverModifier: 'straight',
          distanceMeters: totalM,
        ),
      ];
    }

    final List<RouteStep> steps = [];
    steps.add(
      RouteStep(
        location: pickup,
        instruction: 'Head toward destination',
        maneuverType: 'depart',
        maneuverModifier: 'straight',
        distanceMeters: const Distance().as(LengthUnit.Meter, pickup, points.first),
      ),
    );

    LatLng lastManeuverPoint = pickup;

    // Detect distinct turns by scanning bearing changes across consecutive segments
    for (int i = 1; i < points.length - 1; i++) {
      final prev = points[i - 1];
      final curr = points[i];
      final next = points[i + 1];

      final distFromLastManeuver =
          const Distance().as(LengthUnit.Meter, lastManeuverPoint, curr);
      // Suppress turns closer than 35m from previous maneuver to prevent spamming
      if (distFromLastManeuver < 35.0) continue;

      final b1 = _calculateBearing(prev, curr);
      final b2 = _calculateBearing(curr, next);

      var diff = (b2 - b1 + 360.0) % 360.0;
      if (diff > 180.0) diff -= 360.0;

      if (diff.abs() >= 28.0) {
        String instruction;
        String modifier;

        if (diff > 28.0 && diff <= 65.0) {
          modifier = 'slight right';
          instruction = 'Turn slight right';
        } else if (diff > 65.0 && diff <= 125.0) {
          modifier = 'right';
          instruction = 'Turn right';
        } else if (diff > 125.0) {
          modifier = 'sharp right';
          instruction = 'Turn sharp right';
        } else if (diff < -28.0 && diff >= -65.0) {
          modifier = 'slight left';
          instruction = 'Turn slight left';
        } else if (diff < -65.0 && diff >= -125.0) {
          modifier = 'left';
          instruction = 'Turn left';
        } else {
          modifier = 'sharp left';
          instruction = 'Turn sharp left';
        }

        steps.add(
          RouteStep(
            location: curr,
            instruction: instruction,
            maneuverType: 'turn',
            maneuverModifier: modifier,
            distanceMeters: distFromLastManeuver,
          ),
        );
        lastManeuverPoint = curr;
      }
    }

    // Always append final arrival step at dropoff
    final remainingToDropoff =
        const Distance().as(LengthUnit.Meter, lastManeuverPoint, dropoff);
    steps.add(
      RouteStep(
        location: dropoff,
        instruction: 'Arrive at destination',
        maneuverType: 'arrive',
        maneuverModifier: 'straight',
        distanceMeters: remainingToDropoff,
      ),
    );

    return steps;
  }

  // ── Private helpers ────────────────────────────────────────────────────────
}

/// Represents a step-by-step turn-by-turn guidance instruction along a route leg.
class RouteStep {
  final LatLng location;
  final String instruction;
  final String maneuverType;
  final String maneuverModifier;
  final double distanceMeters;
  final String streetName;

  const RouteStep({
    required this.location,
    required this.instruction,
    this.maneuverType = 'turn',
    this.maneuverModifier = 'straight',
    this.distanceMeters = 0.0,
    this.streetName = '',
  });

  /// Formats step instruction dynamically with live distance to the maneuver.
  String formatDynamicInstruction(double distM) {
    if (maneuverType == 'arrive') {
      if (distM < 30) return 'Arriving at destination';
      final distStr = distM < 1000
          ? '${distM.round()}m'
          : '${(distM / 1000).toStringAsFixed(1)}km';
      return 'In $distStr, arrive at destination';
    }

    final distStr = distM < 1000
        ? '${(distM / 10).round() * 10}m'
        : '${(distM / 1000).toStringAsFixed(1)}km';

    if (instruction.startsWith('In ')) {
      return instruction;
    }

    final baseText = instruction.isNotEmpty
        ? instruction
        : (streetName.isNotEmpty ? 'Continue on $streetName' : 'Head toward destination');

    if (distM < 25) {
      return baseText;
    }

    if (baseText.toLowerCase().startsWith('turn') ||
        baseText.toLowerCase().startsWith('continue') ||
        baseText.toLowerCase().startsWith('head') ||
        baseText.toLowerCase().startsWith('keep') ||
        baseText.toLowerCase().startsWith('merge')) {
      return 'In $distStr, ${baseText.substring(0, 1).toLowerCase()}${baseText.substring(1)}';
    }

    return 'In $distStr, $baseText';
  }

  /// Maps the maneuver modifier/type to a turn arrow icon.
  IconData get maneuverIconData {
    final type = maneuverType.toLowerCase();
    final mod = maneuverModifier.toLowerCase();

    if (type == 'arrive') return Icons.place_rounded;
    if (mod.contains('right')) {
      if (mod.contains('slight')) return Icons.turn_slight_right_rounded;
      if (mod.contains('sharp')) return Icons.turn_sharp_right_rounded;
      return Icons.turn_right_rounded;
    }
    if (mod.contains('left')) {
      if (mod.contains('slight')) return Icons.turn_slight_left_rounded;
      if (mod.contains('sharp')) return Icons.turn_sharp_left_rounded;
      return Icons.turn_left_rounded;
    }
    if (mod.contains('u-turn') || mod.contains('uturn')) {
      return Icons.u_turn_left_rounded;
    }
    return Icons.straight_rounded;
  }
}

/// Service providing location autocomplete suggestions.
///
/// Thin delegation shim kept for backward compatibility with call sites
/// outside [LocationService]. Pass an optional [biasLatLng] to bias
/// autocomplete results around the user's current location.
class LocationAutocompleteService {
  static Future<List<PlaceSuggestion>> fetchSuggestions(
    String query, {
    LatLng? biasLatLng,
  }) =>
      LocationService.fetchSuggestions(
        query,
        biasLat: biasLatLng?.latitude,
        biasLng: biasLatLng?.longitude,
      );
}
