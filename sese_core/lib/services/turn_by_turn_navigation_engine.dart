import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'call/call_service_manager.dart';
import 'call/i_call_service.dart';
import 'sos_service.dart';

/// Single road maneuver step for in-app Turn-by-Turn Navigation.
/// 1-to-1 Dart parity with `GooglePlacesService.NavigationStep` in `seseRide`.
class NavigationManeuverStep {
  final String id;
  final String instruction;
  final String streetName;
  final String maneuverType; // turn-left, turn-right, uturn-left, roundabout, merge, straight, arrive
  final double distanceMeters;
  final double durationSeconds;
  final double endLat;
  final double endLng;

  const NavigationManeuverStep({
    required this.id,
    required this.instruction,
    required this.streetName,
    required this.maneuverType,
    required this.distanceMeters,
    required this.durationSeconds,
    required this.endLat,
    required this.endLng,
  });
}

/// Full in-app Turn-by-Turn Navigation & Voice Guidance Engine (Flutter).
/// Mirrors `TurnByTurnNavigationEngine` in `seseRide/seseRide/Services/TurnByTurnNavigationEngine.swift`.
class TurnByTurnNavigationEngine extends ChangeNotifier {
  static final TurnByTurnNavigationEngine instance =
      TurnByTurnNavigationEngine();

  static const MethodChannel _ttsChannel =
      MethodChannel('com.sesetech.sese/tts');

  List<({double lat, double lng})> _routeCoords = const [];
  List<NavigationManeuverStep> _steps = const [];
  List<int> _stepRouteIndices = const [];
  int _currentStepIndex = 0;
  int _lastBestRouteIndex = 0;
  double _minDistSeenForCurrentStep = double.infinity;
  int _consecutiveOffRouteTicks = 0;
  DateTime _lastRerouteAt = DateTime.fromMillisecondsSinceEpoch(0);
  double? _activeDestLat;
  double? _activeDestLng;
  double _distanceToNextManeuverMeters = 0;
  double _remainingDistanceMeters = 0;
  double _remainingDurationSeconds = 0;
  ({double lat, double lng})? _snappedDriverCoord;
  double _activeRouteBearing = 0.0;
  bool _isMuted = false;
  bool _isNavigating = false;
  String _activeRouteKey = '';
  bool _isFetching = false;

  static const double _arrivalRadiusMeters = 38.0;
  static const double _offRouteThresholdMeters = 60.0;
  static const int _offRouteConsecutiveTicksRequired = 3;
  static const Duration _rerouteCooldown = Duration(seconds: 15);

  final Set<String> _announcedKeys = {};
  DateTime _lastSpokenAt = DateTime.fromMillisecondsSinceEpoch(0);

  List<({double lat, double lng})> get routeCoordinates => _routeCoords;
  List<NavigationManeuverStep> get steps => _steps;
  int get currentStepIndex => _currentStepIndex;
  double get distanceToNextManeuverMeters => _distanceToNextManeuverMeters;
  double get remainingDistanceMeters => _remainingDistanceMeters;
  double get remainingDurationSeconds => _remainingDurationSeconds;
  ({double lat, double lng})? get snappedDriverCoord => _snappedDriverCoord;
  double get activeRouteBearing => _activeRouteBearing;
  bool get isMuted => _isMuted;
  bool get isNavigating => _isNavigating;
  bool get isFetchingRoute => _isFetching;

  NavigationManeuverStep? get currentStep =>
      (_currentStepIndex >= 0 && _currentStepIndex < _steps.length)
          ? _steps[_currentStepIndex]
          : null;

  NavigationManeuverStep? get nextStep {
    final idx = _currentStepIndex + 1;
    return (idx >= 0 && idx < _steps.length) ? _steps[idx] : null;
  }

  void toggleMute() {
    _isMuted = !_isMuted;
    if (_isMuted) {
      _stopSpeaking();
    } else {
      _lastSpokenAt = DateTime.fromMillisecondsSinceEpoch(0);
    }
    notifyListeners();
  }

  void reset() {
    if (!_isNavigating && _steps.isEmpty && _activeRouteKey.isEmpty) return;
    _stopSpeaking();
    _routeCoords = const [];
    _steps = const [];
    _stepRouteIndices = const [];
    _currentStepIndex = 0;
    _lastBestRouteIndex = 0;
    _minDistSeenForCurrentStep = double.infinity;
    _consecutiveOffRouteTicks = 0;
    _activeDestLat = null;
    _activeDestLng = null;
    _distanceToNextManeuverMeters = 0;
    _remainingDistanceMeters = 0;
    _remainingDurationSeconds = 0;
    _snappedDriverCoord = null;
    _activeRouteBearing = 0.0;
    _announcedKeys.clear();
    _activeRouteKey = '';
    _isNavigating = false;
    notifyListeners();
  }

  /// Ensures step-by-step road maneuvers are fetched for [routeKey] and updates
  /// live driver progress, road snapping, and voice guidance.
  Future<void> syncActiveTripLeg({
    required String routeKey,
    required double driverLat,
    required double driverLng,
    required double destLat,
    required double destLng,
    bool suppressVoice = false,
    bool forceReroute = false,
  }) async {
    if (driverLat == 0 || driverLng == 0 || destLat == 0 || destLng == 0) {
      return;
    }

    _activeDestLat = destLat;
    _activeDestLng = destLng;

    if (!forceReroute &&
        _isNavigating &&
        _activeRouteKey == routeKey &&
        _routeCoords.length >= 2) {
      updateDriverPosition(
        driverLat: driverLat,
        driverLng: driverLng,
        suppressVoice: suppressVoice,
      );
      return;
    }

    if (_isFetching && _activeRouteKey == routeKey && !forceReroute) return;
    _isFetching = true;
    _activeRouteKey = routeKey;
    notifyListeners();

    try {
      final url = Uri.parse(
        'https://router.project-osrm.org/route/v1/driving/'
        '$driverLng,$driverLat;$destLng,$destLat'
        '?overview=full&geometries=geojson&steps=true',
      );
      final resp = await http.get(url).timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) return;

      final jsonMap = jsonDecode(resp.body);
      if (jsonMap is! Map) return;
      final routes = jsonMap['routes'];
      if (routes is! List || routes.isEmpty || routes.first is! Map) return;
      final first = Map<String, dynamic>.from(routes.first as Map);

      final geom = first['geometry'];
      final coords = <({double lat, double lng})>[];
      if (geom is Map && geom['coordinates'] is List) {
        for (final pair in geom['coordinates'] as List) {
          if (pair is List && pair.length >= 2) {
            final lng = (pair[0] as num?)?.toDouble();
            final lat = (pair[1] as num?)?.toDouble();
            if (lat != null && lng != null) {
              coords.add((lat: lat, lng: lng));
            }
          }
        }
      }
      if (coords.length < 2) return;

      final parsedSteps = <NavigationManeuverStep>[];
      final legs = first['legs'];
      if (legs is List && legs.isNotEmpty && legs.first is Map) {
        final rawSteps = (legs.first as Map)['steps'];
        if (rawSteps is List) {
          for (int i = 0; i < rawSteps.length; i++) {
            final st = rawSteps[i];
            if (st is! Map) continue;
            final sDist = (st['distance'] as num?)?.toDouble() ?? 0.0;
            final sDur = (st['duration'] as num?)?.toDouble() ?? 0.0;
            final roadName = (st['name'] ?? '').toString().trim();
            final maneuverObj = st['maneuver'] is Map
                ? Map<String, dynamic>.from(st['maneuver'] as Map)
                : const <String, dynamic>{};
            final mType = (maneuverObj['type'] ?? 'straight').toString().toLowerCase();
            final mMod = (maneuverObj['modifier'] ?? '').toString().toLowerCase();
            final locPair = maneuverObj['location'];
            double endLng = coords.last.lng;
            double endLat = coords.last.lat;
            if (locPair is List && locPair.length >= 2) {
              endLng = (locPair[0] as num?)?.toDouble() ?? endLng;
              endLat = (locPair[1] as num?)?.toDouble() ?? endLat;
            }

            final maneuver = _normalizeManeuver(mType, mMod);
            final action = _maneuverVerb(maneuver);
            final instruction = (roadName.isNotEmpty && maneuver != 'arrive')
                ? '$action onto $roadName'
                : action;

            parsedSteps.add(NavigationManeuverStep(
              id: 'osrm_$i',
              instruction: instruction,
              streetName: roadName.isEmpty ? instruction : roadName,
              maneuverType: maneuver,
              distanceMeters: sDist,
              durationSeconds: sDur,
              endLat: endLat,
              endLng: endLng,
            ));
          }
        }
      }

      _routeCoords = coords;
      // Drop trivial origin "depart" step when a real upcoming turn exists so
      // the banner immediately displays the first actual maneuver ahead.
      final filteredSteps = (parsedSteps.length > 1 &&
              parsedSteps.first.maneuverType == 'straight' &&
              _haversineMeters(
                    driverLat,
                    driverLng,
                    parsedSteps.first.endLat,
                    parsedSteps.first.endLng,
                  ) <=
                  40.0)
          ? parsedSteps.sublist(1)
          : parsedSteps;
      _steps = filteredSteps;
      _stepRouteIndices = _computeStepRouteIndices(coords, filteredSteps);
      _currentStepIndex = 0;
      _lastBestRouteIndex = 0;
      _minDistSeenForCurrentStep = double.infinity;
      _consecutiveOffRouteTicks = 0;
      _announcedKeys.clear();
      _remainingDistanceMeters = (first['distance'] as num?)?.toDouble() ?? 0.0;
      _remainingDurationSeconds = (first['duration'] as num?)?.toDouble() ?? 60.0;
      _isNavigating = true;

      updateDriverPosition(
        driverLat: driverLat,
        driverLng: driverLng,
        suppressVoice: suppressVoice,
      );
    } catch (e) {
      debugPrint('TurnByTurnNavigationEngine.syncActiveTripLeg error: $e');
    } finally {
      _isFetching = false;
      notifyListeners();
    }
  }

  void updateDriverPosition({
    required double driverLat,
    required double driverLng,
    bool suppressVoice = false,
  }) {
    if (!_isNavigating || _routeCoords.length < 2) return;

    // 1. Project driver onto nearest polyline vertex (prefer forward progress
    //    near lastBestRouteIndex first so loops/overpasses don't jump backward).
    double bestDist = double.infinity;
    int bestIdx = _lastBestRouteIndex.clamp(0, _routeCoords.length - 1);
    final windowStart = math.max(0, _lastBestRouteIndex - 5);
    final windowEnd = math.min(_routeCoords.length - 1, _lastBestRouteIndex + 80);
    for (int i = windowStart; i <= windowEnd; i++) {
      final pt = _routeCoords[i];
      final d = _haversineMeters(driverLat, driverLng, pt.lat, pt.lng);
      if (d < bestDist) {
        bestDist = d;
        bestIdx = i;
      }
    }
    if (bestDist > 45.0) {
      for (int i = 0; i < _routeCoords.length; i++) {
        final pt = _routeCoords[i];
        final d = _haversineMeters(driverLat, driverLng, pt.lat, pt.lng);
        if (d < bestDist) {
          bestDist = d;
          bestIdx = i;
        }
      }
    }
    _lastBestRouteIndex = bestIdx;
    _snappedDriverCoord = bestDist <= 35.0
        ? _routeCoords[bestIdx]
        : (lat: driverLat, lng: driverLng);

    // Auto-reroute check: if driver stays > 60m off the active polyline for
    // 3 consecutive GPS updates (debounced by 15s), fetch a fresh road route.
    if (bestDist > _offRouteThresholdMeters) {
      _consecutiveOffRouteTicks++;
      final canReroute = _consecutiveOffRouteTicks >= _offRouteConsecutiveTicksRequired &&
          !_isFetching &&
          _activeDestLat != null &&
          _activeDestLng != null &&
          _activeRouteKey.isNotEmpty &&
          DateTime.now().difference(_lastRerouteAt) >= _rerouteCooldown;
      if (canReroute) {
        _lastRerouteAt = DateTime.now();
        _consecutiveOffRouteTicks = 0;
        if (!suppressVoice) {
          _speakIfAllowed('Rerouting');
        }
        syncActiveTripLeg(
          routeKey: _activeRouteKey,
          driverLat: driverLat,
          driverLng: driverLng,
          destLat: _activeDestLat!,
          destLng: _activeDestLng!,
          suppressVoice: suppressVoice,
          forceReroute: true,
        );
        return;
      }
    } else {
      _consecutiveOffRouteTicks = 0;
    }

    // Compute forward road azimuth ~25–45m ahead along the route polyline
    // so the heading-up camera & vehicle always point straight up along the street.
    if (bestIdx < _routeCoords.length - 1) {
      final originPt = _routeCoords[bestIdx];
      var lookAheadIdx = bestIdx + 1;
      var accumM = 0.0;
      while (lookAheadIdx < _routeCoords.length - 1 && accumM < 30.0) {
        final a = _routeCoords[lookAheadIdx - 1];
        final b = _routeCoords[lookAheadIdx];
        accumM += _haversineMeters(a.lat, a.lng, b.lat, b.lng);
        if (accumM < 30.0) lookAheadIdx++;
      }
      final targetPt = _routeCoords[lookAheadIdx];
      final deg = _bearingDegrees(originPt.lat, originPt.lng, targetPt.lat, targetPt.lng);
      if (deg.isFinite) {
        _activeRouteBearing = deg;
      }
    }

    // 2. Remaining polyline distance & duration
    final remMeters = _polylineDistanceBetween(bestIdx, _routeCoords.length - 1);
    _remainingDistanceMeters = remMeters;
    _remainingDurationSeconds = math.max(60.0, remMeters / 7.2);

    // 3. Advance maneuver step index using BOTH polyline projection AND
    //    maneuver proximity / passed-turn detection so steps never stick.
    if (_steps.isNotEmpty) {
      if (_stepRouteIndices.length != _steps.length) {
        _stepRouteIndices = _computeStepRouteIndices(_routeCoords, _steps);
      }
      while (_currentStepIndex < _steps.length - 1) {
        final st = _steps[_currentStepIndex];
        final stRouteIdx = _stepRouteIndices[_currentStepIndex];
        final dEnd = _haversineMeters(driverLat, driverLng, st.endLat, st.endLng);
        final nextSt = _steps[_currentStepIndex + 1];
        final dNext = _haversineMeters(driverLat, driverLng, nextSt.endLat, nextSt.endLng);

        final passedOnPolyline = bestIdx >= stRouteIdx;
        final withinArrival = dEnd <= _arrivalRadiusMeters;
        final passedAndCloserToNext =
            dNext < dEnd && dEnd > (_minDistSeenForCurrentStep + 30.0);

        if (passedOnPolyline || withinArrival || passedAndCloserToNext) {
          _currentStepIndex++;
          _minDistSeenForCurrentStep = double.infinity;
        } else {
          break;
        }
      }

      final active = currentStep;
      if (active != null) {
        final activeRouteIdx = _stepRouteIndices[_currentStepIndex];
        final double d;
        if (activeRouteIdx > bestIdx) {
          d = _polylineDistanceBetween(bestIdx, activeRouteIdx);
        } else {
          d = _haversineMeters(driverLat, driverLng, active.endLat, active.endLng);
        }
        _distanceToNextManeuverMeters = d;
        if (d < _minDistSeenForCurrentStep) {
          _minDistSeenForCurrentStep = d;
        }
        if (!suppressVoice) {
          _evaluateVoiceCue(active, _currentStepIndex, _distanceToNextManeuverMeters);
        }
      }
    }

    notifyListeners();
  }

  List<int> _computeStepRouteIndices(
    List<({double lat, double lng})> coords,
    List<NavigationManeuverStep> steps,
  ) {
    if (coords.isEmpty || steps.isEmpty) return const [];
    final indices = <int>[];
    int searchStart = 0;
    for (int s = 0; s < steps.length; s++) {
      final st = steps[s];
      double bestD = double.infinity;
      int bestI = searchStart;
      for (int i = searchStart; i < coords.length; i++) {
        final d = _haversineMeters(st.endLat, st.endLng, coords[i].lat, coords[i].lng);
        if (d < bestD) {
          bestD = d;
          bestI = i;
        }
      }
      indices.add(bestI);
      searchStart = bestI;
    }
    return indices;
  }

  double _polylineDistanceBetween(int startIdx, int endIdx) {
    if (_routeCoords.length < 2) return 0.0;
    final from = startIdx.clamp(0, _routeCoords.length - 1);
    final to = endIdx.clamp(0, _routeCoords.length - 1);
    if (to <= from) return 0.0;
    double total = 0.0;
    for (int i = from; i < to; i++) {
      total += _haversineMeters(
        _routeCoords[i].lat,
        _routeCoords[i].lng,
        _routeCoords[i + 1].lat,
        _routeCoords[i + 1].lng,
      );
    }
    return total;
  }

  void _speakIfAllowed(String text) {
    if (_isMuted) return;
    final callState = CallServiceManager.instance.currentState;
    if (callState != CallState.idle &&
        callState != CallState.ended &&
        callState != CallState.error) {
      return;
    }
    if (SosService.instance.isSosStreamingActive) return;
    _lastSpokenAt = DateTime.now();
    _speak(text);
  }

  void _evaluateVoiceCue(
    NavigationManeuverStep step,
    int stepIndex,
    double distanceMeters,
  ) {
    if (_isMuted) return;
    // Never interrupt an active in-app VoIP call or active SOS alert audio
    final callState = CallServiceManager.instance.currentState;
    if (callState != CallState.idle &&
        callState != CallState.ended &&
        callState != CallState.error) {
      return;
    }
    if (SosService.instance.isSosStreamingActive) return;
    if (DateTime.now().difference(_lastSpokenAt).inSeconds < 3) return;

    String? key;
    String? text;

    if (step.maneuverType == 'arrive' && distanceMeters <= 45) {
      key = '${stepIndex}_arrive';
      text = 'You have arrived at your destination.';
    } else if (distanceMeters <= 60) {
      key = '${stepIndex}_now';
      text = step.instruction;
    } else if (distanceMeters <= 450 && distanceMeters > 85) {
      key = '${stepIndex}_upcoming';
      final rounded = math.max(100, ((distanceMeters / 50.0).round() * 50));
      text = 'In $rounded meters, ${step.instruction}';
    }

    if (key == null || text == null || _announcedKeys.contains(key)) return;
    _announcedKeys.add(key);
    _lastSpokenAt = DateTime.now();
    _speak(text);
  }

  Future<void> _speak(String text) async {
    try {
      await _ttsChannel.invokeMethod('speak', {'text': text});
    } catch (_) {}
  }

  Future<void> _stopSpeaking() async {
    try {
      await _ttsChannel.invokeMethod('stop');
    } catch (_) {}
  }

  static String formatDistance(double meters) {
    if (meters >= 1000) {
      return '${(meters / 1000.0).toStringAsFixed(1)} km';
    }
    final rounded = math.max(10, ((meters / 10.0).round() * 10));
    return '$rounded m';
  }

  static String _normalizeManeuver(String type, String mod) {
    if (type == 'arrive') return 'arrive';
    if (type.contains('roundabout') || type.contains('rotary')) return 'roundabout';
    if (type == 'merge') return 'merge';
    if (mod.contains('uturn')) return 'uturn-left';
    if (mod.contains('slight left')) return 'turn-slight-left';
    if (mod.contains('slight right')) return 'turn-slight-right';
    if (mod.contains('left')) return 'turn-left';
    if (mod.contains('right')) return 'turn-right';
    return 'straight';
  }

  static String _maneuverVerb(String maneuver) {
    switch (maneuver) {
      case 'arrive':
        return 'Arrive at destination';
      case 'roundabout':
        return 'Enter the roundabout';
      case 'uturn-left':
        return 'Make a U-turn';
      case 'turn-slight-left':
        return 'Keep slight left';
      case 'turn-slight-right':
        return 'Keep slight right';
      case 'turn-left':
        return 'Turn left';
      case 'turn-right':
        return 'Turn right';
      case 'merge':
        return 'Merge';
      default:
        return 'Continue straight';
    }
  }

  static double _bearingDegrees(
    double lat1,
    double lng1,
    double lat2,
    double lng2,
  ) {
    final p1 = lat1 * math.pi / 180.0;
    final p2 = lat2 * math.pi / 180.0;
    final dLon = (lng2 - lng1) * math.pi / 180.0;
    final y = math.sin(dLon) * math.cos(p2);
    final x = math.cos(p1) * math.sin(p2) -
        math.sin(p1) * math.cos(p2) * math.cos(dLon);
    final deg = math.atan2(y, x) * 180.0 / math.pi;
    return (deg + 360.0) % 360.0;
  }

  static double _haversineMeters(
    double lat1,
    double lng1,
    double lat2,
    double lng2,
  ) {
    const r = 6371000.0;
    final dLat = (lat2 - lat1) * math.pi / 180.0;
    final dLng = (lng2 - lng1) * math.pi / 180.0;
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * math.pi / 180.0) *
            math.cos(lat2 * math.pi / 180.0) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return 2 * r * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  }
}
