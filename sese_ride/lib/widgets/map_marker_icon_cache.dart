import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart' as gmaps;
import 'package:http/http.dart' as http;

/// Canonical driver vehicle marker kinds rendered as north-facing top-down icons.
enum MapVehicleKind {
  car,
  motorcycle,
  tricycle,
  bicycle,
  van,
  truck,
}

/// High-performance in-memory cache of DPR-scaled custom [gmaps.BitmapDescriptor]
/// icons for Google Maps, paired with matching Flutter [CustomPainter]s for
/// OSM/Mapbox parity.
///
/// Design rules:
/// - **Zero stock blue dots and zero generic teardrop pins.**
/// - **Customers (idle & active trip):** circular white-bordered badge with
///   soft outer mint/neutral halo & shadow, containing the customer's circular
///   profile image (or clean circular initials / SeSe mark fallback).
/// - **Drivers (idle, nearby, & active trip):** distinct top-down north-facing
///   vehicle silhouettes (`car`, `motorcycle`, `tricycle`, `bicycle`, `van`,
///   `truck`), rotated smoothly via `Marker.rotation = bearing`.
/// - Bounded LRU cache (max 32 avatar bitmaps) to prevent flicker or memory leaks.
class MapMarkerIconCache extends ChangeNotifier {
  MapMarkerIconCache._();

  static final MapMarkerIconCache instance = MapMarkerIconCache._();

  static const int _maxAvatarCacheEntries = 32;

  final Map<String, gmaps.BitmapDescriptor> _staticCache = {};
  final LinkedHashMap<String, gmaps.BitmapDescriptor> _avatarCache =
      LinkedHashMap<String, gmaps.BitmapDescriptor>();
  final Set<String> _inFlightKeys = <String>{};
  final Map<String, DateTime> _failedAvatarUntil = <String, DateTime>{};

  /// Maps raw vehicle category / marker label strings to a [MapVehicleKind].
  static MapVehicleKind? vehicleKindFromLabel(String? raw) {
    final s = (raw ?? '').trim().toLowerCase();
    if (s.isEmpty) return null;
    if (s == 'bicycle' || s == 'cycle') return MapVehicleKind.bicycle;
    if (s == 'tricycle' || s == 'keke' || s == 'auto') {
      return MapVehicleKind.tricycle;
    }
    if (s == 'motorcycle' ||
        s == 'bike' ||
        s == 'motorbike' ||
        s == 'courier' ||
        s == 'delivery' ||
        s == 'dispatch') {
      return MapVehicleKind.motorcycle;
    }
    if (s == 'van' || s == 'minibus' || s == 'bus') return MapVehicleKind.van;
    if (s == 'truck' || s == 'lorry' || s == 'cargo') {
      return MapVehicleKind.truck;
    }
    if (s == 'car' ||
        s == 'sedan' ||
        s == 'ride' ||
        s == 'driver' ||
        s == 'comfort' ||
        s == 'premium' ||
        s == 'luxe' ||
        s == 'standard' ||
        s == 'executive' ||
        s == 'taxi' ||
        s == 'nav' ||
        s == 'navigation_arrow') {
      return MapVehicleKind.car;
    }
    return null;
  }

  /// Canonical marker label for a registered vehicle category string.
  static String markerLabelForVehicle(String? category, {String? serviceType}) {
    final kind = vehicleKindFromLabel(category) ??
        vehicleKindFromLabel(serviceType) ??
        MapVehicleKind.car;
    switch (kind) {
      case MapVehicleKind.bicycle:
        return 'BICYCLE';
      case MapVehicleKind.tricycle:
        return 'TRICYCLE';
      case MapVehicleKind.motorcycle:
        return 'MOTORCYCLE';
      case MapVehicleKind.van:
        return 'VAN';
      case MapVehicleKind.truck:
        return 'TRUCK';
      case MapVehicleKind.car:
        return 'CAR';
    }
  }

  static bool isCustomerLabel(String? label, String? avatarUrl) {
    final u = (label ?? '').trim().toUpperCase();
    return u == 'CUSTOMER' ||
        u == 'PICKUP_AVATAR' ||
        u == 'USER_AVATAR' ||
        (avatarUrl != null && avatarUrl.trim().isNotEmpty);
  }

  static bool isVehicleOrNavLabel(String? label) =>
      vehicleKindFromLabel(label) != null;

  /// Synchronously returns a cached [gmaps.BitmapDescriptor] for the given pin
  /// specification if ready, kicking off an async rasterization on cache miss
  /// and calling [notifyListeners] once ready.
  gmaps.BitmapDescriptor? resolveDescriptor({
    required String? label,
    required Color color,
    String? avatarUrl,
    String? avatarName,
    double devicePixelRatio = 2.0,
  }) {
    final dpr = devicePixelRatio.clamp(1.0, 3.5);
    final dprKey = dpr.toStringAsFixed(1);

    // 1. Customer circular avatar badge (Reference Image 1 style)
    if (isCustomerLabel(label, avatarUrl)) {
      final cleanUrl = (avatarUrl ?? '').trim();
      final initials = _initialsFor(avatarName);
      final photoKey = cleanUrl.isNotEmpty
          ? 'avatar_img|$cleanUrl|$initials|$dprKey'
          : '';
      if (photoKey.isNotEmpty) {
        final hit = _touchAvatarCache(photoKey);
        if (hit != null) return hit;
        _ensureAvatarPhoto(photoKey, cleanUrl, initials, dpr);
      }
      final fallbackKey = 'avatar_fallback|$initials|$dprKey';
      final fallbackHit = _touchAvatarCache(fallbackKey);
      if (fallbackHit != null) return fallbackHit;
      _ensureAvatarFallback(fallbackKey, initials, dpr);
      return null;
    }

    // 2. Driver top-down vehicle icon
    final vehicleKind = vehicleKindFromLabel(label);
    if (vehicleKind != null) {
      final key = 'veh|${vehicleKind.name}|$dprKey';
      final hit = _staticCache[key];
      if (hit != null) return hit;
      _ensureVehicleIcon(key, vehicleKind, dpr);
      return null;
    }

    // 3. Clean circular pickup / dropoff target badge (no generic teardrop)
    final upper = (label ?? '').trim().toUpperCase();
    final isDropoff = upper == 'B' ||
        upper == 'DROPOFF' ||
        upper.contains('DROP') ||
        color == Colors.red ||
        color.toARGB32() == 0xFFEF4444;
    final pinKey = 'spot|${isDropoff ? 'dropoff' : 'pickup'}|${color.toARGB32()}|$dprKey';
    final hit = _staticCache[pinKey];
    if (hit != null) return hit;
    _ensureSpotPin(pinKey, color, isDropoff, dpr);
    return null;
  }

  /// Prewarms common static icons (all vehicle categories + pickup/dropoff +
  /// default SeSe customer fallback) so Frame 1 renders with zero delay.
  Future<void> prewarm(double devicePixelRatio) async {
    final dpr = devicePixelRatio.clamp(1.0, 3.5);
    final dprKey = dpr.toStringAsFixed(1);
    for (final kind in MapVehicleKind.values) {
      final key = 'veh|${kind.name}|$dprKey';
      if (!_staticCache.containsKey(key)) {
        _ensureVehicleIcon(key, kind, dpr);
      }
    }
    final fallbackKey = 'avatar_fallback||$dprKey';
    if (!_avatarCache.containsKey(fallbackKey)) {
      _ensureAvatarFallback(fallbackKey, '', dpr);
    }
    final pickupKey =
        'spot|pickup|${const Color(0xFF10B981).toARGB32()}|$dprKey';
    if (!_staticCache.containsKey(pickupKey)) {
      _ensureSpotPin(
        pickupKey,
        const Color(0xFF10B981),
        false,
        dpr,
      );
    }
    final dropoffKey =
        'spot|dropoff|${const Color(0xFFEF4444).toARGB32()}|$dprKey';
    if (!_staticCache.containsKey(dropoffKey)) {
      _ensureSpotPin(
        dropoffKey,
        const Color(0xFFEF4444),
        true,
        dpr,
      );
    }
  }

  gmaps.BitmapDescriptor? _touchAvatarCache(String key) {
    final existing = _avatarCache.remove(key);
    if (existing != null) {
      _avatarCache[key] = existing;
    }
    return existing;
  }

  void _putAvatarCache(String key, gmaps.BitmapDescriptor descriptor) {
    _avatarCache.remove(key);
    _avatarCache[key] = descriptor;
    while (_avatarCache.length > _maxAvatarCacheEntries) {
      _avatarCache.remove(_avatarCache.keys.first);
    }
  }

  void _ensureVehicleIcon(String key, MapVehicleKind kind, double dpr) {
    if (_inFlightKeys.contains(key)) return;
    _inFlightKeys.add(key);
    unawaited(() async {
      try {
        final bytes = await _renderToPngBytes(
          logicalSize: const Size(44, 44),
          dpr: dpr,
          painter: TopDownVehicleMarkerPainter(kind: kind),
        );
        if (bytes != null) {
          _staticCache[key] = gmaps.BitmapDescriptor.bytes(
            bytes,
            imagePixelRatio: dpr,
          );
          notifyListeners();
        }
      } catch (e) {
        debugPrint('MapMarkerIconCache vehicle($kind) render error: $e');
      } finally {
        _inFlightKeys.remove(key);
      }
    }());
  }

  void _ensureSpotPin(String key, Color color, bool isDropoff, double dpr) {
    if (_inFlightKeys.contains(key)) return;
    _inFlightKeys.add(key);
    unawaited(() async {
      try {
        final bytes = await _renderToPngBytes(
          logicalSize: const Size(30, 30),
          dpr: dpr,
          painter: _SpotTargetPainter(color: color, isDropoff: isDropoff),
        );
        if (bytes != null) {
          _staticCache[key] = gmaps.BitmapDescriptor.bytes(
            bytes,
            imagePixelRatio: dpr,
          );
          notifyListeners();
        }
      } catch (e) {
        debugPrint('MapMarkerIconCache spotPin render error: $e');
      } finally {
        _inFlightKeys.remove(key);
      }
    }());
  }

  void _ensureAvatarFallback(String key, String initials, double dpr) {
    if (_inFlightKeys.contains(key)) return;
    _inFlightKeys.add(key);
    unawaited(() async {
      try {
        final bytes = await _renderToPngBytes(
          logicalSize: const Size(54, 60),
          dpr: dpr,
          painter: CustomerAvatarBadgePainter(
            initials: initials,
            photoImage: null,
          ),
        );
        if (bytes != null) {
          _putAvatarCache(
            key,
            gmaps.BitmapDescriptor.bytes(bytes, imagePixelRatio: dpr),
          );
          notifyListeners();
        }
      } catch (e) {
        debugPrint('MapMarkerIconCache avatar fallback render error: $e');
      } finally {
        _inFlightKeys.remove(key);
      }
    }());
  }

  void _ensureAvatarPhoto(
    String key,
    String url,
    String initials,
    double dpr,
  ) {
    if (_inFlightKeys.contains(key)) return;
    final retryAfter = _failedAvatarUntil[key];
    if (retryAfter != null && DateTime.now().isBefore(retryAfter)) return;
    _inFlightKeys.add(key);
    unawaited(() async {
      ui.Image? decoded;
      try {
        final uri = Uri.tryParse(url);
        if (uri == null ||
            (uri.scheme != 'https' && uri.scheme != 'http')) {
          _failedAvatarUntil[key] =
              DateTime.now().add(const Duration(minutes: 5));
          return;
        }
        final res = await http.get(uri).timeout(const Duration(seconds: 6));
        if (res.statusCode != 200 || res.bodyBytes.isEmpty) {
          _failedAvatarUntil[key] =
              DateTime.now().add(const Duration(minutes: 5));
          return;
        }
        final targetPx = (48 * dpr).round().clamp(48, 192);
        final codec = await ui.instantiateImageCodec(
          res.bodyBytes,
          targetWidth: targetPx,
          targetHeight: targetPx,
        );
        final frame = await codec.getNextFrame();
        decoded = frame.image;
        final bytes = await _renderToPngBytes(
          logicalSize: const Size(54, 60),
          dpr: dpr,
          painter: CustomerAvatarBadgePainter(
            initials: initials,
            photoImage: decoded,
          ),
        );
        if (bytes != null) {
          _failedAvatarUntil.remove(key);
          _putAvatarCache(
            key,
            gmaps.BitmapDescriptor.bytes(bytes, imagePixelRatio: dpr),
          );
          notifyListeners();
        }
      } catch (e) {
        _failedAvatarUntil[key] =
            DateTime.now().add(const Duration(minutes: 5));
        debugPrint('MapMarkerIconCache avatar photo load failed: $e');
      } finally {
        decoded?.dispose();
        _inFlightKeys.remove(key);
      }
    }());
  }

  static Future<Uint8List?> _renderToPngBytes({
    required Size logicalSize,
    required double dpr,
    required CustomPainter painter,
  }) async {
    final width = (logicalSize.width * dpr).round();
    final height = (logicalSize.height * dpr).round();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(dpr, dpr);
    painter.paint(canvas, logicalSize);
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
    try {
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      return byteData?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  static String _initialsFor(String? rawName) {
    final trimmed = (rawName ?? '').trim();
    if (trimmed.isEmpty) return '';
    final parts =
        trimmed.split(RegExp(r'\s+')).where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return '';
    if (parts.length == 1) {
      return parts.first.substring(0, math.min(2, parts.first.length)).toUpperCase();
    }
    return '${parts.first[0]}${parts.last[0]}'.toUpperCase();
  }
}

/// Renders the approved Reference Image 1 (`IMG-20261204-WA0002.jpg`) circular
/// customer avatar badge:
/// - Soft drop shadow
/// - Subtle outer mint-tinted border ring (`#CBE6D0`)
/// - Crisp white circular badge frame
/// - Circular user profile photo in the center (or clean circular SeSe mark /
///   user initials fallback)
/// - Tiny subtle anchor dot directly beneath the badge.
class CustomerAvatarBadgePainter extends CustomPainter {
  final String initials;
  final ui.Image? photoImage;

  const CustomerAvatarBadgePainter({
    required this.initials,
    this.photoImage,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.width / 2; // center of circular badge at top portion
    final outerRadius = (size.width / 2) - 4.0;

    // 1. Soft elevation shadow
    final shadowPath = Path()
      ..addOval(Rect.fromCircle(center: Offset(cx, cy + 2.5), radius: outerRadius));
    canvas.drawShadow(shadowPath, Colors.black.withValues(alpha: 0.28), 4.5, true);

    // 2. Soft pastel outer halo ring (matches Reference Image 1)
    canvas.drawCircle(
      Offset(cx, cy),
      outerRadius,
      Paint()..color = const Color(0xFFCDE6D0),
    );

    // 3. Crisp white circular frame
    final whiteRadius = outerRadius - 2.6;
    canvas.drawCircle(
      Offset(cx, cy),
      whiteRadius,
      Paint()..color = Colors.white,
    );

    // 4. Inner circular avatar content
    final innerRadius = whiteRadius - 2.4;
    final innerRect = Rect.fromCircle(center: Offset(cx, cy), radius: innerRadius);
    canvas.save();
    canvas.clipPath(Path()..addOval(innerRect));

    if (photoImage != null) {
      final srcW = photoImage!.width.toDouble();
      final srcH = photoImage!.height.toDouble();
      final side = math.min(srcW, srcH);
      final srcRect = Rect.fromLTWH(
        (srcW - side) / 2,
        (srcH - side) / 2,
        side,
        side,
      );
      canvas.drawImageRect(
        photoImage!,
        srcRect,
        innerRect,
        Paint()..filterQuality = FilterQuality.high,
      );
    } else if (initials.isNotEmpty) {
      // Clean warm circular initials fallback
      canvas.drawCircle(
        Offset(cx, cy),
        innerRadius,
        Paint()..color = const Color(0xFF1F2937),
      );
      final tp = TextPainter(
        text: TextSpan(
          text: initials,
          style: TextStyle(
            color: const Color(0xFFFFB300),
            fontSize: innerRadius * 0.85,
            fontWeight: FontWeight.w800,
            letterSpacing: 0.5,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(cx - tp.width / 2, cy - tp.height / 2));
    } else {
      // Clean SeSe circular arc + brand fallback (matching Reference Image 1)
      canvas.drawCircle(
        Offset(cx, cy),
        innerRadius,
        Paint()..color = Colors.white,
      );
      final arcRect =
          Rect.fromCircle(center: Offset(cx, cy), radius: innerRadius * 0.72);
      final arcPaint = Paint()
        ..color = const Color(0xFFF59E0B)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(
        arcRect,
        -math.pi * 0.35,
        math.pi * 1.7,
        false,
        arcPaint,
      );
      final tp = TextPainter(
        text: TextSpan(
          text: 'SeSe',
          style: TextStyle(
            color: const Color(0xFFD97706),
            fontSize: innerRadius * 0.48,
            fontWeight: FontWeight.w900,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(cx - tp.width / 2, cy - tp.height / 2));
    }
    canvas.restore();

    // 5. Tiny white anchor dot below badge (matches Reference Image 1)
    final dotY = cy + outerRadius + 3.2;
    if (dotY + 2.5 <= size.height) {
      canvas.drawCircle(
        Offset(cx, dotY + 0.6),
        2.6,
        Paint()..color = Colors.black.withValues(alpha: 0.18),
      );
      canvas.drawCircle(
        Offset(cx, dotY),
        2.2,
        Paint()..color = Colors.white,
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomerAvatarBadgePainter oldDelegate) =>
      oldDelegate.initials != initials || oldDelegate.photoImage != photoImage;
}

/// Crisp north-facing (`0°`) top-down vehicle markers for drivers across all
/// vehicle types (`car`, `motorcycle`, `tricycle`/Keke, `bicycle`, `van`, `truck`).
class TopDownVehicleMarkerPainter extends CustomPainter {
  final MapVehicleKind kind;

  const TopDownVehicleMarkerPainter({required this.kind});

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    switch (kind) {
      case MapVehicleKind.car:
        _paintCar(canvas, cx, cy);
        break;
      case MapVehicleKind.motorcycle:
        _paintMotorcycle(canvas, cx, cy);
        break;
      case MapVehicleKind.tricycle:
        _paintTricycle(canvas, cx, cy);
        break;
      case MapVehicleKind.bicycle:
        _paintBicycle(canvas, cx, cy);
        break;
      case MapVehicleKind.van:
        _paintVan(canvas, cx, cy);
        break;
      case MapVehicleKind.truck:
        _paintTruck(canvas, cx, cy);
        break;
    }
  }

  void _paintCar(Canvas canvas, double cx, double cy) {
    final body = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy), width: 18, height: 34),
      const Radius.circular(6.5),
    );
    // Drop shadow
    canvas.drawRRect(
      body.shift(const Offset(0, 1.8)),
      Paint()
        ..color = Colors.black.withValues(alpha: 0.30)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
    );
    // Wheels (4 subtle dark tires peeking out)
    final wheelPaint = Paint()..color = const Color(0xFF1F2937);
    for (final dx in [-9.2, 9.2]) {
      for (final dy in [-9.0, 9.0]) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromCenter(center: Offset(cx + dx, cy + dy), width: 2.6, height: 6.0),
            const Radius.circular(1.2),
          ),
          wheelPaint,
        );
      }
    }
    // Car body (clean white + dark outline)
    canvas.drawRRect(body, Paint()..color = const Color(0xFFFAFAFA));
    canvas.drawRRect(
      body,
      Paint()
        ..color = const Color(0xFF1E293B)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );
    // Windshield (top/front)
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy - 5.5), width: 13.5, height: 6.5),
        const Radius.circular(2.5),
      ),
      Paint()..color = const Color(0xFF1E293B),
    );
    // Roof panel with SeSe gold taxi accent
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy + 1.5), width: 12.0, height: 8.5),
        const Radius.circular(2.5),
      ),
      Paint()..color = const Color(0xFFF59E0B),
    );
    // Rear glass
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy + 9.0), width: 12.5, height: 4.5),
        const Radius.circular(2.0),
      ),
      Paint()..color = const Color(0xFF334155),
    );
    // Headlights (front)
    final lamp = Paint()..color = const Color(0xFFFDE047);
    canvas.drawCircle(Offset(cx - 5.2, cy - 14.5), 1.6, lamp);
    canvas.drawCircle(Offset(cx + 5.2, cy - 14.5), 1.6, lamp);
  }

  void _paintMotorcycle(Canvas canvas, double cx, double cy) {
    // Soft circular base shadow
    canvas.drawCircle(
      Offset(cx, cy + 1.5),
      15.5,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.25)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
    );
    // White crisp badge disc so the slim motorcycle reads clearly at all zoom levels
    canvas.drawCircle(Offset(cx, cy), 14.5, Paint()..color = Colors.white);
    canvas.drawCircle(
      Offset(cx, cy),
      14.5,
      Paint()
        ..color = const Color(0xFFF59E0B)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );

    final dark = Paint()..color = const Color(0xFF1E293B);
    // Front & rear tires
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy - 9.0), width: 3.4, height: 7.0),
        const Radius.circular(1.7),
      ),
      dark,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy + 8.5), width: 3.8, height: 7.5),
        const Radius.circular(1.8),
      ),
      dark,
    );
    // Wide handlebars pointing front
    canvas.drawLine(
      Offset(cx - 7.5, cy - 5.5),
      Offset(cx + 7.5, cy - 5.5),
      Paint()
        ..color = const Color(0xFF1E293B)
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round,
    );
    // Chassis & fuel tank
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy - 0.5), width: 6.5, height: 12.0),
        const Radius.circular(3.0),
      ),
      Paint()..color = const Color(0xFFD97706),
    );
    // Rider helmet (SeSe gold with dark visor facing North)
    canvas.drawCircle(Offset(cx, cy - 1.5), 4.2, Paint()..color = const Color(0xFF1E293B));
    canvas.drawCircle(Offset(cx, cy - 1.0), 3.3, Paint()..color = const Color(0xFFFFB300));
    // Rear delivery box / seat
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy + 6.5), width: 8.5, height: 6.5),
        const Radius.circular(2.0),
      ),
      Paint()..color = const Color(0xFF111827),
    );
  }

  void _paintTricycle(Canvas canvas, double cx, double cy) {
    // Top-down Keke (tricycle): tapered front + wide golden canopy rear
    final path = Path()
      ..moveTo(cx, cy - 15.5)
      ..quadraticBezierTo(cx + 9.5, cy - 11.0, cx + 10.5, cy - 2.0)
      ..lineTo(cx + 10.5, cy + 12.5)
      ..quadraticBezierTo(cx + 10.5, cy + 15.5, cx + 7.0, cy + 15.5)
      ..lineTo(cx - 7.0, cy + 15.5)
      ..quadraticBezierTo(cx - 10.5, cy + 15.5, cx - 10.5, cy + 12.5)
      ..lineTo(cx - 10.5, cy - 2.0)
      ..quadraticBezierTo(cx - 9.5, cy - 11.0, cx, cy - 15.5)
      ..close();

    canvas.drawPath(
      path.shift(const Offset(0, 1.8)),
      Paint()
        ..color = Colors.black.withValues(alpha: 0.28)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
    );
    canvas.drawPath(path, Paint()..color = const Color(0xFFFFB300));
    canvas.drawPath(
      path,
      Paint()
        ..color = const Color(0xFF1E293B)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    // Front curved windshield
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy - 6.5), width: 12.0, height: 5.0),
        const Radius.circular(2.5),
      ),
      Paint()..color = const Color(0xFF1E293B),
    );
    // Canopy ribbing
    canvas.drawLine(
      Offset(cx - 8.0, cy + 3.0),
      Offset(cx + 8.0, cy + 3.0),
      Paint()
        ..color = const Color(0xFFB45309)
        ..strokeWidth = 1.4,
    );
    // Center front headlight
    canvas.drawCircle(Offset(cx, cy - 13.0), 1.8, Paint()..color = const Color(0xFFFEF08A));
  }

  void _paintBicycle(Canvas canvas, double cx, double cy) {
    canvas.drawCircle(
      Offset(cx, cy + 1.5),
      14.5,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.24)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.2),
    );
    canvas.drawCircle(Offset(cx, cy), 13.5, Paint()..color = Colors.white);
    canvas.drawCircle(
      Offset(cx, cy),
      13.5,
      Paint()
        ..color = const Color(0xFF10B981)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );
    final framePaint = Paint()
      ..color = const Color(0xFF1E293B)
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round;
    // Slim vertical bike frame & wheels
    canvas.drawLine(Offset(cx, cy - 9.5), Offset(cx, cy + 9.5), framePaint);
    // Handlebars
    canvas.drawLine(Offset(cx - 6.5, cy - 5.5), Offset(cx + 6.5, cy - 5.5), framePaint);
    // Rider helmet
    canvas.drawCircle(Offset(cx, cy + 0.5), 3.6, Paint()..color = const Color(0xFF10B981));
  }

  void _paintVan(Canvas canvas, double cx, double cy) {
    final body = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy), width: 20, height: 36),
      const Radius.circular(5.0),
    );
    canvas.drawRRect(
      body.shift(const Offset(0, 1.8)),
      Paint()
        ..color = Colors.black.withValues(alpha: 0.30)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
    );
    canvas.drawRRect(body, Paint()..color = const Color(0xFFF8FAFC));
    canvas.drawRRect(
      body,
      Paint()
        ..color = const Color(0xFF1E293B)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy - 10.0), width: 15.5, height: 6.0),
        const Radius.circular(2.0),
      ),
      Paint()..color = const Color(0xFF1E293B),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy + 4.5), width: 15.0, height: 18.0),
        const Radius.circular(2.0),
      ),
      Paint()..color = const Color(0xFFF59E0B),
    );
  }

  void _paintTruck(Canvas canvas, double cx, double cy) {
    final shadowPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.30)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5);
    final cab = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy - 11.0), width: 19, height: 11),
      const Radius.circular(3.5),
    );
    final bed = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(cx, cy + 6.0), width: 21, height: 22),
      const Radius.circular(2.5),
    );
    canvas.drawRRect(cab.shift(const Offset(0, 1.8)), shadowPaint);
    canvas.drawRRect(bed.shift(const Offset(0, 1.8)), shadowPaint);
    canvas.drawRRect(cab, Paint()..color = const Color(0xFFF59E0B));
    canvas.drawRRect(bed, Paint()..color = const Color(0xFFF8FAFC));
    final stroke = Paint()
      ..color = const Color(0xFF1E293B)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawRRect(cab, stroke);
    canvas.drawRRect(bed, stroke);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, cy - 13.0), width: 14.0, height: 4.0),
        const Radius.circular(1.5),
      ),
      Paint()..color = const Color(0xFF1E293B),
    );
  }

  @override
  bool shouldRepaint(covariant TopDownVehicleMarkerPainter oldDelegate) =>
      oldDelegate.kind != kind;
}

/// Clean circular target badge for route pickup / dropoff markers (never a
/// generic teardrop pin).
class _SpotTargetPainter extends CustomPainter {
  final Color color;
  final bool isDropoff;

  const _SpotTargetPainter({required this.color, required this.isDropoff});

  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    final r = (size.width / 2) - 4.0;

    canvas.drawCircle(
      Offset(cx, cy + 1.5),
      r,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.25)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.2),
    );
    canvas.drawCircle(Offset(cx, cy), r, Paint()..color = Colors.white);
    canvas.drawCircle(
      Offset(cx, cy),
      r - 2.5,
      Paint()..color = isDropoff ? const Color(0xFF111827) : color,
    );
    if (isDropoff) {
      canvas.drawRect(
        Rect.fromCenter(center: Offset(cx, cy), width: 5.5, height: 5.5),
        Paint()..color = Colors.white,
      );
    } else {
      canvas.drawCircle(Offset(cx, cy), 3.4, Paint()..color = Colors.white);
    }
  }

  @override
  bool shouldRepaint(covariant _SpotTargetPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.isDropoff != isDropoff;
}
