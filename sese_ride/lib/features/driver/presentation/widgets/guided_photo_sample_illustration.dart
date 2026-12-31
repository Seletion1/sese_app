import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Semantic illustration variants for guided onboarding & fleet photo steps.
/// Drawn purely with native [CustomPainter] vector paths using theme tokens
/// (zero PNG assets, zero hardcoded colors).
enum GuidedSampleKind {
  liveSelfie,
  idFront,
  idBack,
  driversLicense,
  motorcycleSide,
  motorcycleRear,
  motorcycleFront,
  tricycleFront,
  tricycleRear,
  carFront,
  carRear,
  vanFront,
  vanRear,
  truckFront,
  truckRear,
  carSide,
  carInterior,
  bicycleSide,
  vehicleDocument,
}

/// Bold vector photo guide framed inside 4 rounded corner brackets with an
/// accent-highlighted target zone (plate / ID details) and directional arrow.
class GuidedPhotoSampleIllustration extends StatelessWidget {
  final GuidedSampleKind kind;
  final double height;

  const GuidedPhotoSampleIllustration({
    super.key,
    required this.kind,
    this.height = 240,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: height,
      width: double.infinity,
      child: Center(
        child: AspectRatio(
          aspectRatio: 1.15,
          child: CustomPaint(
            painter: _GuidedSamplePainter(
              kind: kind,
              inkColor: cs.onSurface,
              accentColor: cs.primary,
              onAccentColor: cs.onPrimary,
              surfaceColor: cs.surface,
              mutedFill: cs.surfaceContainerHighest,
            ),
          ),
        ),
      ),
    );
  }
}

class _GuidedSamplePainter extends CustomPainter {
  final GuidedSampleKind kind;
  final Color inkColor;
  final Color accentColor;
  final Color onAccentColor;
  final Color surfaceColor;
  final Color mutedFill;

  _GuidedSamplePainter({
    required this.kind,
    required this.inkColor,
    required this.accentColor,
    required this.onAccentColor,
    required this.surfaceColor,
    required this.mutedFill,
  });

  @override
  void paint(Canvas canvas, Size size) {
    _drawCornerBrackets(canvas, size);

    switch (kind) {
      case GuidedSampleKind.liveSelfie:
        _drawLiveSelfie(canvas, size);
      case GuidedSampleKind.idFront:
      case GuidedSampleKind.driversLicense:
        _drawIdCard(canvas, size, isBack: false);
      case GuidedSampleKind.idBack:
        _drawIdCard(canvas, size, isBack: true);
      case GuidedSampleKind.motorcycleSide:
        _drawMotorcycleSide(canvas, size);
      case GuidedSampleKind.motorcycleRear:
        _drawMotorcycleRear(canvas, size);
      case GuidedSampleKind.motorcycleFront:
        _drawMotorcycleFront(canvas, size);
      case GuidedSampleKind.tricycleFront:
        _drawTricycleFront(canvas, size);
      case GuidedSampleKind.tricycleRear:
        _drawTricycleRear(canvas, size);
      case GuidedSampleKind.carFront:
        _drawCarFront(canvas, size);
      case GuidedSampleKind.carRear:
        _drawCarRear(canvas, size);
      case GuidedSampleKind.vanFront:
        _drawVanFront(canvas, size);
      case GuidedSampleKind.vanRear:
        _drawVanRear(canvas, size);
      case GuidedSampleKind.truckFront:
        _drawTruckFront(canvas, size);
      case GuidedSampleKind.truckRear:
        _drawTruckRear(canvas, size);
      case GuidedSampleKind.carSide:
        _drawCarSide(canvas, size);
      case GuidedSampleKind.carInterior:
        _drawCarInterior(canvas, size);
      case GuidedSampleKind.bicycleSide:
        _drawBicycleSide(canvas, size);
      case GuidedSampleKind.vehicleDocument:
        _drawDocumentSheet(canvas, size);
    }
  }

  /// Four bold rounded corner framing brackets matching the guided capture look.
  void _drawCornerBrackets(Canvas canvas, Size size) {
    final p = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final padX = size.width * 0.08;
    final padY = size.height * 0.06;
    final arm = size.width * 0.14;
    final r = 14.0;

    final left = padX;
    final right = size.width - padX;
    final top = padY;
    final bottom = size.height - padY;

    // Top-left
    canvas.drawPath(
      Path()
        ..moveTo(left, top + arm)
        ..lineTo(left, top + r)
        ..quadraticBezierTo(left, top, left + r, top)
        ..lineTo(left + arm, top),
      p,
    );
    // Top-right
    canvas.drawPath(
      Path()
        ..moveTo(right - arm, top)
        ..lineTo(right - r, top)
        ..quadraticBezierTo(right, top, right, top + r)
        ..lineTo(right, top + arm),
      p,
    );
    // Bottom-left
    canvas.drawPath(
      Path()
        ..moveTo(left, bottom - arm)
        ..lineTo(left, bottom - r)
        ..quadraticBezierTo(left, bottom, left + r, bottom)
        ..lineTo(left + arm, bottom),
      p,
    );
    // Bottom-right
    canvas.drawPath(
      Path()
        ..moveTo(right - arm, bottom)
        ..lineTo(right - r, bottom)
        ..quadraticBezierTo(right, bottom, right, bottom - r)
        ..lineTo(right, bottom - arm),
      p,
    );
  }

  /// Bold accent arrow pointing right toward [tip].
  void _drawAccentArrow(Canvas canvas, Offset tail, Offset tip) {
    final paint = Paint()
      ..color = accentColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 9.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    canvas.drawLine(tail, tip, paint);

    final angle = (tip - tail).direction;
    const headLen = 17.0;
    const spread = 0.58;
    final p1 = tip - Offset.fromDirection(angle - spread, headLen);
    final p2 = tip - Offset.fromDirection(angle + spread, headLen);

    canvas.drawPath(
      Path()
        ..moveTo(p1.dx, p1.dy)
        ..lineTo(tip.dx, tip.dy)
        ..lineTo(p2.dx, p2.dy),
      paint,
    );
  }

  /// Draws a highlighted license plate rectangle with crisp sample text.
  void _drawHighlightedPlate(Canvas canvas, Rect rect, String label) {
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(5));
    canvas.drawRRect(rrect, Paint()..color = accentColor);
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = inkColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.4,
    );

    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          color: onAccentColor,
          fontWeight: FontWeight.w900,
          fontSize: rect.height * 0.56,
          letterSpacing: 0.6,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(
      canvas,
      Offset(
        rect.center.dx - tp.width / 2,
        rect.center.dy - tp.height / 2,
      ),
    );
  }

  void _drawIdCard(Canvas canvas, Size size, {required bool isBack}) {
    final cardRect = Rect.fromCenter(
      center: Offset(size.width * 0.54, size.height * 0.50),
      width: size.width * 0.58,
      height: size.height * 0.48,
    );
    final cardRRect =
        RRect.fromRectAndRadius(cardRect, const Radius.circular(12));
    canvas.drawRRect(cardRRect, Paint()..color = mutedFill);
    canvas.drawRRect(
      cardRRect,
      Paint()
        ..color = inkColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.2,
    );

    if (!isBack) {
      // Portrait box
      final photoRect = Rect.fromLTWH(
        cardRect.left + 14,
        cardRect.top + 16,
        cardRect.width * 0.28,
        cardRect.height * 0.56,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(photoRect, const Radius.circular(6)),
        Paint()..color = inkColor.withValues(alpha: 0.14),
      );
      // Head + shoulders inside portrait
      final headCenter =
          Offset(photoRect.center.dx, photoRect.top + photoRect.height * 0.36);
      canvas.drawCircle(
        headCenter,
        photoRect.width * 0.24,
        Paint()..color = inkColor,
      );
      canvas.drawArc(
        Rect.fromCenter(
          center: Offset(photoRect.center.dx, photoRect.bottom + 2),
          width: photoRect.width * 0.72,
          height: photoRect.height * 0.55,
        ),
        3.14,
        3.14,
        true,
        Paint()..color = inkColor,
      );

      // Highlighted Name + DOB area
      final highlightRect = Rect.fromLTWH(
        photoRect.right + 10,
        cardRect.top + 16,
        cardRect.right - photoRect.right - 22,
        cardRect.height * 0.46,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(highlightRect, const Radius.circular(6)),
        Paint()..color = accentColor,
      );
      final linePaint = Paint()
        ..color = onAccentColor
        ..strokeWidth = 3.2
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(highlightRect.left + 8, highlightRect.top + 12),
        Offset(highlightRect.right - 10, highlightRect.top + 12),
        linePaint,
      );
      canvas.drawLine(
        Offset(highlightRect.left + 8, highlightRect.top + 24),
        Offset(highlightRect.right - 24, highlightRect.top + 24),
        linePaint,
      );

      // ID number bar below
      canvas.drawLine(
        Offset(photoRect.right + 10, cardRect.bottom - 18),
        Offset(cardRect.right - 14, cardRect.bottom - 18),
        Paint()
          ..color = inkColor
          ..strokeWidth = 3.4
          ..strokeCap = StrokeCap.round,
      );

      _drawAccentArrow(
        canvas,
        Offset(size.width * 0.16, size.height * 0.46),
        Offset(cardRect.left - 8, size.height * 0.46),
      );
    } else {
      // Magnetic stripe + highlighted barcode / details area
      canvas.drawRect(
        Rect.fromLTWH(
          cardRect.left + 2,
          cardRect.top + 14,
          cardRect.width - 4,
          14,
        ),
        Paint()..color = inkColor,
      );
      final barcodeRect = Rect.fromLTWH(
        cardRect.left + 16,
        cardRect.bottom - 34,
        cardRect.width - 32,
        20,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(barcodeRect, const Radius.circular(4)),
        Paint()..color = accentColor,
      );
      _drawAccentArrow(
        canvas,
        Offset(size.width * 0.16, barcodeRect.center.dy),
        Offset(cardRect.left - 8, barcodeRect.center.dy),
      );
    }
  }

  void _drawMotorcycleSide(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final thinStroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()
      ..color = inkColor
      ..style = PaintingStyle.fill;
    final muted = Paint()
      ..color = mutedFill
      ..style = PaintingStyle.fill;
    final accentStroke = Paint()
      ..color = accentColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.4
      ..strokeCap = StrokeCap.round;

    final rearWheel = Offset(w * 0.28, h * 0.70);
    final frontWheel = Offset(w * 0.74, h * 0.70);
    final outerR = h * 0.145;
    final rimR = outerR * 0.60;
    final hubR = outerR * 0.20;

    void drawWheel(Offset center, {bool brakeDisc = false}) {
      // Tire
      canvas.drawCircle(center, outerR, fill);
      // Inner rim background
      canvas.drawCircle(center, rimR, Paint()..color = surfaceColor);
      canvas.drawCircle(center, rimR, thinStroke);
      if (brakeDisc) {
        canvas.drawCircle(
          center,
          rimR * 0.62,
          Paint()
            ..color = accentColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.2,
        );
      }
      // 5 alloy spokes
      for (var i = 0; i < 5; i++) {
        final angle = (i * 2 * math.pi / 5) - math.pi / 2;
        canvas.drawLine(
          center + Offset(math.cos(angle) * hubR, math.sin(angle) * hubR),
          center + Offset(math.cos(angle) * rimR, math.sin(angle) * rimR),
          thinStroke,
        );
      }
      // Hub
      canvas.drawCircle(center, hubR, fill);
      canvas.drawCircle(center, hubR * 0.42, Paint()..color = surfaceColor);
    }

    // 1. Rear & front wheels
    drawWheel(rearWheel);
    drawWheel(frontWheel, brakeDisc: true);

    // 2. Rear mudguard / tail fender over rear wheel
    final rearFender = Path()
      ..moveTo(w * 0.16, h * 0.56)
      ..quadraticBezierTo(w * 0.24, h * 0.47, w * 0.37, h * 0.51);
    canvas.drawPath(rearFender, stroke);
    // Short splash flap & angled plate holder at rear tip
    canvas.drawLine(
      Offset(w * 0.175, h * 0.545),
      Offset(w * 0.145, h * 0.61),
      stroke,
    );
    // Rear tail light dot
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(w * 0.205, h * 0.495),
          width: 10,
          height: 5.5,
        ),
        const Radius.circular(3),
      ),
      Paint()..color = accentColor,
    );

    // 3. Rear swingarm, coil shock & engine block / lower frame
    canvas.drawLine(rearWheel, Offset(w * 0.45, h * 0.67), stroke);
    canvas.drawLine(
      Offset(w * 0.33, h * 0.63),
      Offset(w * 0.39, h * 0.51),
      thinStroke,
    );
    final enginePath = Path()
      ..moveTo(w * 0.43, h * 0.53)
      ..lineTo(w * 0.60, h * 0.53)
      ..lineTo(w * 0.57, h * 0.70)
      ..lineTo(w * 0.45, h * 0.70)
      ..close();
    canvas.drawPath(enginePath, muted);
    canvas.drawPath(enginePath, stroke);
    // Engine crankcase detail circle
    canvas.drawCircle(Offset(w * 0.50, h * 0.635), h * 0.038, thinStroke);

    // 4. Exhaust pipe & muffler angled cleanly along lower rear left side
    final exhaustPipe = Path()
      ..moveTo(w * 0.45, h * 0.69)
      ..lineTo(w * 0.37, h * 0.71)
      ..lineTo(w * 0.20, h * 0.625)
      ..lineTo(w * 0.225, h * 0.585)
      ..lineTo(w * 0.39, h * 0.67)
      ..lineTo(w * 0.46, h * 0.66)
      ..close();
    canvas.drawPath(exhaustPipe, fill);
    canvas.drawCircle(
      Offset(w * 0.215, h * 0.607),
      2.6,
      Paint()..color = surfaceColor,
    );

    // 5. Front telescopic fork & curved front fender
    canvas.drawLine(
      Offset(w * 0.64, h * 0.37),
      frontWheel,
      Paint()
        ..color = inkColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.8
        ..strokeCap = StrokeCap.round,
    );
    final frontFender = Path()
      ..moveTo(w * 0.64, h * 0.56)
      ..quadraticBezierTo(w * 0.73, h * 0.50, w * 0.835, h * 0.555);
    canvas.drawPath(frontFender, stroke);

    // 6. Sculpted seat (no delivery box) + rear tail fairing
    final seatPath = Path()
      ..moveTo(w * 0.21, h * 0.475)
      ..quadraticBezierTo(w * 0.31, h * 0.445, w * 0.40, h * 0.47)
      ..quadraticBezierTo(w * 0.46, h * 0.485, w * 0.51, h * 0.46)
      ..lineTo(w * 0.49, h * 0.535)
      ..lineTo(w * 0.24, h * 0.515)
      ..close();
    canvas.drawPath(seatPath, fill);

    // 7. Sculpted fuel tank with subtle theme-primary accent stripe
    final tankPath = Path()
      ..moveTo(w * 0.49, h * 0.46)
      ..quadraticBezierTo(w * 0.55, h * 0.37, w * 0.655, h * 0.415)
      ..lineTo(w * 0.635, h * 0.525)
      ..lineTo(w * 0.485, h * 0.525)
      ..close();
    canvas.drawPath(tankPath, muted);
    canvas.drawPath(tankPath, stroke);
    canvas.drawLine(
      Offset(w * 0.515, h * 0.455),
      Offset(w * 0.625, h * 0.455),
      accentStroke,
    );

    // 8. Front headlamp cowl / mini windscreen + handlebars & side mirror
    final cowlPath = Path()
      ..moveTo(w * 0.65, h * 0.38)
      ..lineTo(w * 0.755, h * 0.415)
      ..quadraticBezierTo(w * 0.785, h * 0.455, w * 0.75, h * 0.495)
      ..lineTo(w * 0.65, h * 0.495)
      ..close();
    canvas.drawPath(cowlPath, fill);
    // Headlamp lens highlight
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(w * 0.758, h * 0.452),
          width: 7,
          height: 12,
        ),
        const Radius.circular(3),
      ),
      Paint()..color = accentColor,
    );
    // Mini windscreen
    canvas.drawLine(
      Offset(w * 0.665, h * 0.38),
      Offset(w * 0.625, h * 0.305),
      stroke,
    );
    // Handlebar & grip
    canvas.drawLine(
      Offset(w * 0.64, h * 0.37),
      Offset(w * 0.585, h * 0.34),
      stroke,
    );
    // Mirror stalk & mirror head
    canvas.drawLine(
      Offset(w * 0.635, h * 0.35),
      Offset(w * 0.665, h * 0.27),
      thinStroke,
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(w * 0.68, h * 0.255),
        width: 14,
        height: 9,
      ),
      fill,
    );
  }

  void _drawMotorcycleRear(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()
      ..color = inkColor
      ..style = PaintingStyle.fill;
    final treadPaint = Paint()
      ..color = surfaceColor.withValues(alpha: 0.72)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;

    // 1. Handlebars + angled mirror stalks + side mirrors
    canvas.drawLine(
      Offset(cx - 44, size.height * 0.255),
      Offset(cx + 44, size.height * 0.255),
      stroke,
    );
    // Grips
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx - 46, size.height * 0.255),
          width: 13,
          height: 6,
        ),
        const Radius.circular(3),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx + 46, size.height * 0.255),
          width: 13,
          height: 6,
        ),
        const Radius.circular(3),
      ),
      fill,
    );
    // Mirror stalks
    canvas.drawLine(
      Offset(cx - 30, size.height * 0.255),
      Offset(cx - 37, size.height * 0.18),
      stroke,
    );
    canvas.drawLine(
      Offset(cx + 30, size.height * 0.255),
      Offset(cx + 37, size.height * 0.18),
      stroke,
    );
    // Side mirrors
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx - 40, size.height * 0.165),
          width: 20,
          height: 9,
        ),
        const Radius.circular(4),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx + 40, size.height * 0.165),
          width: 20,
          height: 9,
        ),
        const Radius.circular(4),
      ),
      fill,
    );

    // 2. Smooth windscreen / instrument cluster peak
    final clusterRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.245),
      width: 28,
      height: 15,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(clusterRect, const Radius.circular(7)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(clusterRect, const Radius.circular(7)),
      stroke,
    );

    // 3. Sculpted seat & rear body taper
    final seatPath = Path()
      ..moveTo(cx - 23, size.height * 0.435)
      ..quadraticBezierTo(
        cx - 25,
        size.height * 0.315,
        cx - 11,
        size.height * 0.30,
      )
      ..lineTo(cx + 11, size.height * 0.30)
      ..quadraticBezierTo(
        cx + 25,
        size.height * 0.315,
        cx + 23,
        size.height * 0.435,
      )
      ..close();
    canvas.drawPath(seatPath, fill);

    // 4. Tail fairing + central brake/tail light + left/right turn indicators
    final cowlRect = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(cx, size.height * 0.465),
        width: 54,
        height: 16,
      ),
      const Radius.circular(8),
    );
    canvas.drawRRect(cowlRect, fill);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx, size.height * 0.465),
          width: 24,
          height: 7,
        ),
        const Radius.circular(3.5),
      ),
      Paint()..color = surfaceColor,
    );

    // Left & right turn indicators on short stems
    canvas.drawLine(
      Offset(cx - 27, size.height * 0.48),
      Offset(cx - 37, size.height * 0.48),
      stroke,
    );
    canvas.drawLine(
      Offset(cx + 27, size.height * 0.48),
      Offset(cx + 37, size.height * 0.48),
      stroke,
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx - 41, size.height * 0.48),
        width: 11,
        height: 7,
      ),
      Paint()..color = accentColor,
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx + 41, size.height * 0.48),
        width: 11,
        height: 7,
      ),
      Paint()..color = accentColor,
    );

    // 5. Natural rear fender / mudguard framing the tire
    final fenderPath = Path()
      ..moveTo(cx - 19, size.height * 0.53)
      ..lineTo(cx + 19, size.height * 0.53)
      ..lineTo(cx + 22, size.height * 0.72)
      ..quadraticBezierTo(cx, size.height * 0.67, cx - 22, size.height * 0.72)
      ..close();
    canvas.drawPath(fenderPath, Paint()..color = mutedFill);
    canvas.drawPath(fenderPath, stroke);

    // 6. Left rear coil shock & right exhaust pipe tucked cleanly beside tire
    canvas.drawLine(
      Offset(cx - 21, size.height * 0.545),
      Offset(cx - 25, size.height * 0.745),
      stroke,
    );
    final exhaustRect = RRect.fromRectAndRadius(
      Rect.fromCenter(
        center: Offset(cx + 30, size.height * 0.72),
        width: 13,
        height: 24,
      ),
      const Radius.circular(6),
    );
    canvas.drawRRect(exhaustRect, fill);
    canvas.drawCircle(
      Offset(cx + 30, size.height * 0.76),
      3.0,
      Paint()..color = surfaceColor,
    );

    // 7. Distinct rear tire with tread / centerline depth
    final tireRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.79),
      width: 30,
      height: 46,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(tireRect, const Radius.circular(11)),
      fill,
    );
    canvas.drawLine(
      Offset(cx, tireRect.top + 8),
      Offset(cx, tireRect.bottom - 7),
      treadPaint,
    );
    for (final dy in [0.74, 0.79, 0.84]) {
      canvas.drawLine(
        Offset(cx - 8, size.height * dy),
        Offset(cx - 3, size.height * dy + 2),
        treadPaint,
      );
      canvas.drawLine(
        Offset(cx + 8, size.height * dy),
        Offset(cx + 3, size.height * dy + 2),
        treadPaint,
      );
    }

    // 8. Highlighted Rear Plate centered cleanly on the fender
    final plateRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.605),
      width: 58,
      height: 25,
    );
    _drawHighlightedPlate(canvas, plateRect, 'A150');

    // 9. Bold directional arrow pointing straight at rear plate
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.16, plateRect.center.dy),
      Offset(plateRect.left - 12, plateRect.center.dy),
    );
  }

  void _drawMotorcycleFront(Canvas canvas, Size size) {
    final cx = size.width * 0.54;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round;
    final fill = Paint()..color = inkColor;

    // Handlebars + headlamp
    canvas.drawLine(
      Offset(cx - 48, size.height * 0.24),
      Offset(cx + 48, size.height * 0.24),
      stroke,
    );
    canvas.drawCircle(Offset(cx, size.height * 0.36), 18, stroke);
    canvas.drawCircle(
      Offset(cx, size.height * 0.36),
      10,
      Paint()..color = inkColor.withValues(alpha: 0.16),
    );

    // Front forks + wheel
    canvas.drawLine(
      Offset(cx - 16, size.height * 0.48),
      Offset(cx - 14, size.height * 0.82),
      stroke,
    );
    canvas.drawLine(
      Offset(cx + 16, size.height * 0.48),
      Offset(cx + 14, size.height * 0.82),
      stroke,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx, size.height * 0.77),
          width: 18,
          height: 44,
        ),
        const Radius.circular(8),
      ),
      fill,
    );

    // Highlighted front plate
    final plateRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.56),
      width: 54,
      height: 22,
    );
    _drawHighlightedPlate(canvas, plateRect, 'A150');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.18, plateRect.center.dy),
      Offset(plateRect.left - 12, plateRect.center.dy),
    );
  }

  void _drawTricycleFront(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Curved soft canopy roof
    final roof = Path()
      ..moveTo(cx - 46, size.height * 0.23)
      ..quadraticBezierTo(cx, size.height * 0.14, cx + 46, size.height * 0.23)
      ..lineTo(cx + 42, size.height * 0.27)
      ..lineTo(cx - 42, size.height * 0.27)
      ..close();
    canvas.drawPath(roof, fill);

    // 2. Side mirrors on stalks
    canvas.drawLine(
      Offset(cx - 44, size.height * 0.29),
      Offset(cx - 56, size.height * 0.25),
      stroke,
    );
    canvas.drawLine(
      Offset(cx + 44, size.height * 0.29),
      Offset(cx + 56, size.height * 0.25),
      stroke,
    );
    canvas.drawOval(
      Rect.fromCenter(center: Offset(cx - 58, size.height * 0.23), width: 10, height: 15),
      fill,
    );
    canvas.drawOval(
      Rect.fromCenter(center: Offset(cx + 58, size.height * 0.23), width: 10, height: 15),
      fill,
    );

    // 3. Upper cabin + curved windshield with wiper blade
    final cabinRect = Rect.fromLTWH(cx - 46, size.height * 0.24, 92, size.height * 0.24);
    canvas.drawRRect(
      RRect.fromRectAndRadius(cabinRect, const Radius.circular(10)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(cabinRect, const Radius.circular(10)),
      stroke,
    );
    final windRect = Rect.fromLTWH(cx - 38, size.height * 0.275, 76, size.height * 0.165);
    canvas.drawRRect(
      RRect.fromRectAndRadius(windRect, const Radius.circular(7)),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(windRect, const Radius.circular(7)),
      stroke,
    );
    // Windshield wiper
    canvas.drawLine(
      Offset(cx - 8, windRect.bottom - 2),
      Offset(cx + 24, windRect.top + 8),
      Paint()
        ..color = inkColor
        ..strokeWidth = 2.4
        ..strokeCap = StrokeCap.round,
    );

    // 4. Lower front body cowl
    final bodyPath = Path()
      ..moveTo(cx - 48, size.height * 0.47)
      ..lineTo(cx + 48, size.height * 0.47)
      ..lineTo(cx + 42, size.height * 0.72)
      ..lineTo(cx - 42, size.height * 0.72)
      ..close();
    canvas.drawPath(bodyPath, Paint()..color = mutedFill);
    canvas.drawPath(bodyPath, stroke);

    // 5. Headlight fascia band + dual front headlights + central grill
    final fasciaRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.60),
      width: 96,
      height: 22,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(fasciaRect, const Radius.circular(7)),
      fill,
    );
    // Dual headlights
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx - 31, size.height * 0.60), width: 24, height: 12),
        const Radius.circular(4),
      ),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx + 31, size.height * 0.60), width: 24, height: 12),
        const Radius.circular(4),
      ),
      Paint()..color = surfaceColor,
    );
    // Central grill louvers
    for (final dy in [-3.0, 1.0, 5.0]) {
      canvas.drawLine(
        Offset(cx - 11, size.height * 0.60 + dy),
        Offset(cx + 11, size.height * 0.60 + dy),
        Paint()
          ..color = surfaceColor
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round,
      );
    }

    // 6. Single centered front fender & front wheel
    final fender = Path()
      ..moveTo(cx - 22, size.height * 0.75)
      ..quadraticBezierTo(cx, size.height * 0.66, cx + 22, size.height * 0.75)
      ..close();
    canvas.drawPath(fender, Paint()..color = mutedFill);
    canvas.drawPath(fender, stroke);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, size.height * 0.82), width: 24, height: 34),
        const Radius.circular(9),
      ),
      fill,
    );

    // 7. Highlighted front license plate rectangle + directional arrow
    final plateRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.515),
      width: 52,
      height: 20,
    );
    _drawHighlightedPlate(canvas, plateRect, 'A150');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.14, plateRect.center.dy),
      Offset(plateRect.left - 12, plateRect.center.dy),
    );
  }

  void _drawTricycleRear(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Soft canopy roof & back canvas
    final canopy = Path()
      ..moveTo(cx - 48, size.height * 0.48)
      ..lineTo(cx - 44, size.height * 0.21)
      ..quadraticBezierTo(cx, size.height * 0.15, cx + 44, size.height * 0.21)
      ..lineTo(cx + 48, size.height * 0.48)
      ..close();
    canvas.drawPath(canopy, fill);

    // 2. Centered small rounded rear window in canopy
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, size.height * 0.34), width: 38, height: 22),
        const Radius.circular(6),
      ),
      Paint()..color = surfaceColor.withValues(alpha: 0.88),
    );

    // 3. Solid rear body / engine panel
    final bodyRect = Rect.fromLTWH(cx - 50, size.height * 0.48, 100, size.height * 0.26);
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(6)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(6)),
      stroke,
    );

    // Inner engine door outline + horizontal vent louvers
    final doorRect = Rect.fromLTWH(cx - 28, size.height * 0.51, 56, size.height * 0.20);
    canvas.drawRect(
      doorRect,
      Paint()
        ..color = inkColor.withValues(alpha: 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.6,
    );
    final louverPaint = Paint()
      ..color = inkColor.withValues(alpha: 0.45)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    for (final dy in [0.54, 0.57, 0.67, 0.70]) {
      canvas.drawLine(Offset(cx - 22, size.height * dy), Offset(cx - 4, size.height * dy), louverPaint);
      canvas.drawLine(Offset(cx + 4, size.height * dy), Offset(cx + 22, size.height * dy), louverPaint);
    }

    // 4. Left & right vertical tail/brake lights
    for (final dx in [-39.0, 39.0]) {
      final tailRect = Rect.fromCenter(
        center: Offset(cx + dx, size.height * 0.60),
        width: 11,
        height: 22,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(tailRect, const Radius.circular(3.5)),
        fill,
      );
      canvas.drawRect(
        Rect.fromCenter(center: Offset(cx + dx, size.height * 0.60), width: 7, height: 5),
        Paint()..color = surfaceColor,
      );
    }

    // 5. Lower rear bumper with left/right reflectors + underbody muffler
    final bumperRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.74),
      width: 108,
      height: 11,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bumperRect, const Radius.circular(4)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bumperRect, const Radius.circular(4)),
      stroke,
    );
    // Reflector bars
    canvas.drawRect(
      Rect.fromCenter(center: Offset(cx - 41, size.height * 0.74), width: 10, height: 4),
      Paint()..color = accentColor,
    );
    canvas.drawRect(
      Rect.fromCenter(center: Offset(cx + 41, size.height * 0.74), width: 10, height: 4),
      Paint()..color = accentColor,
    );
    // Exhaust / axle bar beneath bumper
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx - 4, size.height * 0.80), width: 34, height: 8),
        const Radius.circular(3),
      ),
      fill,
    );

    // 6. Two wide-stance rear wheels
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx - 44, size.height * 0.83), width: 18, height: 28),
        const Radius.circular(7),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx + 44, size.height * 0.83), width: 18, height: 28),
        const Radius.circular(7),
      ),
      fill,
    );

    // 7. Highlighted rear license plate rectangle + directional arrow
    final plateRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.62),
      width: 54,
      height: 22,
    );
    _drawHighlightedPlate(canvas, plateRect, 'A150');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.14, plateRect.center.dy),
      Offset(plateRect.left - 12, plateRect.center.dy),
    );
  }

  void _drawCarFront(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Windshield & cabin roof
    final cabin = Path()
      ..moveTo(cx - 54, size.height * 0.45)
      ..lineTo(cx - 40, size.height * 0.25)
      ..lineTo(cx + 40, size.height * 0.25)
      ..lineTo(cx + 54, size.height * 0.45)
      ..close();
    canvas.drawPath(cabin, Paint()..color = mutedFill);
    canvas.drawPath(cabin, stroke);
    // Subtle windshield glare / wiper line
    canvas.drawLine(
      Offset(cx - 26, size.height * 0.42),
      Offset(cx + 6, size.height * 0.30),
      Paint()
        ..color = inkColor.withValues(alpha: 0.25)
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round,
    );

    // 2. Side mirrors
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx - 63, size.height * 0.42), width: 15, height: 9),
        const Radius.circular(4),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx + 63, size.height * 0.42), width: 15, height: 9),
        const Radius.circular(4),
      ),
      fill,
    );

    // 3. Sculpted hood & front body fascia
    final bodyRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.60),
      width: 138,
      height: 58,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(14)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(14)),
      stroke,
    );
    // Hood crease lines converging toward grille
    final hoodLine = Path()
      ..moveTo(cx - 44, bodyRect.top + 2)
      ..lineTo(cx - 24, bodyRect.top + 14)
      ..moveTo(cx + 44, bodyRect.top + 2)
      ..lineTo(cx + 24, bodyRect.top + 14);
    canvas.drawPath(
      hoodLine,
      Paint()
        ..color = inkColor.withValues(alpha: 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round,
    );

    // 4. Angled / swept front headlamps
    final leftLamp = Path()
      ..moveTo(bodyRect.left + 8, bodyRect.top + 13)
      ..lineTo(bodyRect.left + 36, bodyRect.top + 17)
      ..lineTo(bodyRect.left + 32, bodyRect.top + 26)
      ..lineTo(bodyRect.left + 8, bodyRect.top + 24)
      ..close();
    final rightLamp = Path()
      ..moveTo(bodyRect.right - 8, bodyRect.top + 13)
      ..lineTo(bodyRect.right - 36, bodyRect.top + 17)
      ..lineTo(bodyRect.right - 32, bodyRect.top + 26)
      ..lineTo(bodyRect.right - 8, bodyRect.top + 24)
      ..close();
    canvas.drawPath(leftLamp, Paint()..color = surfaceColor);
    canvas.drawPath(leftLamp, stroke);
    canvas.drawPath(rightLamp, Paint()..color = surfaceColor);
    canvas.drawPath(rightLamp, stroke);

    // 5. Distinct front grille with horizontal slats
    final grille = Path()
      ..moveTo(cx - 24, bodyRect.top + 13)
      ..lineTo(cx + 24, bodyRect.top + 13)
      ..lineTo(cx + 19, bodyRect.top + 29)
      ..lineTo(cx - 19, bodyRect.top + 29)
      ..close();
    canvas.drawPath(grille, fill);
    for (final dy in [17.5, 21.5, 25.5]) {
      canvas.drawLine(
        Offset(cx - 16, bodyRect.top + dy),
        Offset(cx + 16, bodyRect.top + dy),
        Paint()
          ..color = surfaceColor.withValues(alpha: 0.78)
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round,
      );
    }

    // 6. Tires
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 8, bodyRect.bottom - 3, 24, 21),
        const Radius.circular(6),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 32, bodyRect.bottom - 3, 24, 21),
        const Radius.circular(6),
      ),
      fill,
    );

    // 7. Highlighted Front License Plate + arrow
    final plateRect = Rect.fromCenter(
      center: Offset(cx, bodyRect.bottom - 14),
      width: 56,
      height: 20,
    );
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.13, plateRect.center.dy),
      Offset(bodyRect.left - 8, plateRect.center.dy),
    );
  }

  void _drawCarRear(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Rear glass with subtle defroster lines (no protruding side mirrors)
    final rearGlass = Path()
      ..moveTo(cx - 50, size.height * 0.44)
      ..lineTo(cx - 38, size.height * 0.27)
      ..lineTo(cx + 38, size.height * 0.27)
      ..lineTo(cx + 50, size.height * 0.44)
      ..close();
    canvas.drawPath(rearGlass, fill);
    for (final dy in [0.32, 0.36, 0.40]) {
      canvas.drawLine(
        Offset(cx - 30, size.height * dy),
        Offset(cx + 30, size.height * dy),
        Paint()
          ..color = surfaceColor.withValues(alpha: 0.32)
          ..strokeWidth = 1.4
          ..strokeCap = StrokeCap.round,
      );
    }

    // 2. Trunk / boot body & rear bumper
    final bodyRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.60),
      width: 138,
      height: 58,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(12)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(12)),
      stroke,
    );

    // 3. Wide wrap-around horizontal rear tail lamps + sleek connecting bar
    canvas.drawLine(
      Offset(bodyRect.left + 8, bodyRect.top + 14),
      Offset(bodyRect.right - 8, bodyRect.top + 14),
      Paint()
        ..color = inkColor
        ..strokeWidth = 3.5,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 6, bodyRect.top + 8, 36, 13),
        const Radius.circular(4),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 42, bodyRect.top + 8, 36, 13),
        const Radius.circular(4),
      ),
      fill,
    );
    // Bright horizontal tail-lamp light strips
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 10, bodyRect.top + 12, 28, 5),
        const Radius.circular(2),
      ),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 38, bodyRect.top + 12, 28, 5),
        const Radius.circular(2),
      ),
      Paint()..color = surfaceColor,
    );

    // 4. Trunk / boot panel seam & lower rear bumper line
    final trunkSeam = Path()
      ..moveTo(cx - 46, bodyRect.top + 22)
      ..lineTo(cx - 40, bodyRect.bottom - 14)
      ..lineTo(cx + 40, bodyRect.bottom - 14)
      ..lineTo(cx + 46, bodyRect.top + 22);
    canvas.drawPath(
      trunkSeam,
      Paint()
        ..color = inkColor.withValues(alpha: 0.35)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8,
    );
    // Rear bumper lip + dual exhaust tips
    canvas.drawLine(
      Offset(bodyRect.left + 4, bodyRect.bottom - 11),
      Offset(bodyRect.right - 4, bodyRect.bottom - 11),
      Paint()
        ..color = inkColor.withValues(alpha: 0.55)
        ..strokeWidth = 2.0,
    );
    canvas.drawOval(
      Rect.fromCenter(center: Offset(bodyRect.left + 42, bodyRect.bottom - 4), width: 12, height: 6),
      fill,
    );
    canvas.drawOval(
      Rect.fromCenter(center: Offset(bodyRect.right - 42, bodyRect.bottom - 4), width: 12, height: 6),
      fill,
    );

    // 5. Tires
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 8, bodyRect.bottom - 3, 24, 21),
        const Radius.circular(6),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 32, bodyRect.bottom - 3, 24, 21),
        const Radius.circular(6),
      ),
      fill,
    );

    // 6. Highlighted Rear License Plate centered in trunk recess + arrow
    final plateRect = Rect.fromCenter(
      center: Offset(cx, bodyRect.center.dy + 3),
      width: 56,
      height: 20,
    );
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.13, plateRect.center.dy),
      Offset(bodyRect.left - 8, plateRect.center.dy),
    );
  }

  void _drawVanFront(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Tall boxy van body & high roof
    final bodyRect = Rect.fromLTWH(
      cx - 60,
      size.height * 0.18,
      120,
      size.height * 0.60,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(14)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(14)),
      stroke,
    );
    // Subtle raised roof cap line
    canvas.drawLine(
      Offset(bodyRect.left + 12, bodyRect.top + 10),
      Offset(bodyRect.right - 12, bodyRect.top + 10),
      Paint()
        ..color = inkColor.withValues(alpha: 0.30)
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round,
    );

    // 2. Large vertical van side mirrors
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(bodyRect.left - 9, size.height * 0.42), width: 11, height: 22),
        const Radius.circular(4),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(bodyRect.right + 9, size.height * 0.42), width: 11, height: 22),
        const Radius.circular(4),
      ),
      fill,
    );

    // 3. Flat upright windshield with wiper blade
    final windRect = Rect.fromLTWH(
      bodyRect.left + 10,
      bodyRect.top + 17,
      bodyRect.width - 20,
      size.height * 0.23,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(windRect, const Radius.circular(7)),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(windRect, const Radius.circular(7)),
      stroke,
    );
    canvas.drawLine(
      Offset(cx - 24, windRect.bottom - 3),
      Offset(cx + 8, windRect.top + 10),
      Paint()
        ..color = inkColor.withValues(alpha: 0.35)
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round,
    );

    // 4. Wide front grille + tall headlamps
    final grilleRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.58),
      width: 56,
      height: 20,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(grilleRect, const Radius.circular(4)),
      fill,
    );
    for (final dy in [-4.5, 0.0, 4.5]) {
      canvas.drawLine(
        Offset(grilleRect.left + 7, grilleRect.center.dy + dy),
        Offset(grilleRect.right - 7, grilleRect.center.dy + dy),
        Paint()
          ..color = surfaceColor.withValues(alpha: 0.78)
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round,
      );
    }
    // Left & right headlamps
    for (final x in [bodyRect.left + 8, bodyRect.right - 26]) {
      final lampRect = Rect.fromLTWH(x, size.height * 0.535, 18, 22);
      canvas.drawRRect(
        RRect.fromRectAndRadius(lampRect, const Radius.circular(5)),
        Paint()..color = surfaceColor,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(lampRect, const Radius.circular(5)),
        stroke,
      );
    }

    // 5. Sturdy front bumper band + tires
    canvas.drawLine(
      Offset(bodyRect.left + 4, bodyRect.bottom - 20),
      Offset(bodyRect.right - 4, bodyRect.bottom - 20),
      Paint()
        ..color = inkColor.withValues(alpha: 0.45)
        ..strokeWidth = 2.0,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 8, bodyRect.bottom - 3, 24, 22),
        const Radius.circular(6),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 32, bodyRect.bottom - 3, 24, 22),
        const Radius.circular(6),
      ),
      fill,
    );

    // 6. Highlighted Front License Plate + arrow
    final plateRect = Rect.fromCenter(
      center: Offset(cx, bodyRect.bottom - 11),
      width: 56,
      height: 20,
    );
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.13, plateRect.center.dy),
      Offset(bodyRect.left - 8, plateRect.center.dy),
    );
  }

  void _drawVanRear(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Tall boxy van rear silhouette
    final bodyRect = Rect.fromLTWH(
      cx - 60,
      size.height * 0.18,
      120,
      size.height * 0.60,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(12)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(12)),
      stroke,
    );

    // 2. High-mounted center brake light at roofline
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(cx, bodyRect.top + 8), width: 26, height: 6),
        const Radius.circular(3),
      ),
      fill,
    );

    // 3. Split rear cargo doors (twin rear windows + vertical center seam)
    final leftWin = Rect.fromLTWH(bodyRect.left + 14, bodyRect.top + 18, 40, size.height * 0.19);
    final rightWin = Rect.fromLTWH(cx + 6, bodyRect.top + 18, 40, size.height * 0.19);
    canvas.drawRRect(RRect.fromRectAndRadius(leftWin, const Radius.circular(5)), fill);
    canvas.drawRRect(RRect.fromRectAndRadius(rightWin, const Radius.circular(5)), fill);

    // Vertical center seam between split cargo doors
    canvas.drawLine(
      Offset(cx, bodyRect.top + 15),
      Offset(cx, bodyRect.bottom - 16),
      Paint()
        ..color = inkColor.withValues(alpha: 0.45)
        ..strokeWidth = 2.0,
    );
    // Cargo door handle
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(cx + 6, size.height * 0.52, 5, 14),
        const Radius.circular(2),
      ),
      fill,
    );

    // 4. Vertical tail lamps along left & right outer edges
    for (final x in [bodyRect.left + 5, bodyRect.right - 16]) {
      final tailRect = Rect.fromLTWH(x, size.height * 0.48, 11, 38);
      canvas.drawRRect(
        RRect.fromRectAndRadius(tailRect, const Radius.circular(4)),
        fill,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x + 2.5, size.height * 0.48 + 13, 6, 10),
          const Radius.circular(2),
        ),
        Paint()..color = surfaceColor,
      );
    }

    // 5. Rear bumper step + tires
    canvas.drawLine(
      Offset(bodyRect.left + 4, bodyRect.bottom - 14),
      Offset(bodyRect.right - 4, bodyRect.bottom - 14),
      Paint()
        ..color = inkColor.withValues(alpha: 0.55)
        ..strokeWidth = 2.2,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 8, bodyRect.bottom - 3, 24, 22),
        const Radius.circular(6),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 32, bodyRect.bottom - 3, 24, 22),
        const Radius.circular(6),
      ),
      fill,
    );

    // 6. Highlighted Rear License Plate + arrow
    final plateRect = Rect.fromCenter(
      center: Offset(cx, bodyRect.bottom - 28),
      width: 56,
      height: 20,
    );
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.13, plateRect.center.dy),
      Offset(bodyRect.left - 8, plateRect.center.dy),
    );
  }

  void _drawTruckFront(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Tall, wide heavy cab-over truck cab + roof fairing
    final cabRect = Rect.fromLTWH(cx - 58, size.height * 0.16, 116, size.height * 0.58);
    canvas.drawRRect(
      RRect.fromRectAndRadius(cabRect, const Radius.circular(10)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(cabRect, const Radius.circular(10)),
      stroke,
    );
    // Roof visor + 3 clearance marker lights
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(cabRect.left + 8, cabRect.top + 4, cabRect.width - 16, 8),
        const Radius.circular(3),
      ),
      fill,
    );
    for (final dx in [-22.0, 0.0, 22.0]) {
      canvas.drawCircle(
        Offset(cx + dx, cabRect.top + 8),
        2.2,
        Paint()..color = accentColor,
      );
    }

    // 2. Wide extended heavy-duty side mirrors on twin-arm brackets
    for (final isLeft in [true, false]) {
      final edgeX = isLeft ? cabRect.left : cabRect.right;
      final outX = isLeft ? cabRect.left - 14 : cabRect.right + 14;
      canvas.drawLine(Offset(edgeX, size.height * 0.30), Offset(outX, size.height * 0.30), stroke);
      canvas.drawLine(Offset(edgeX, size.height * 0.44), Offset(outX, size.height * 0.44), stroke);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset(outX, size.height * 0.37), width: 10, height: 28),
          const Radius.circular(3),
        ),
        fill,
      );
    }

    // 3. Wide upright truck windshield + twin wipers
    final windRect = Rect.fromLTWH(cabRect.left + 9, cabRect.top + 17, cabRect.width - 18, size.height * 0.19);
    canvas.drawRRect(
      RRect.fromRectAndRadius(windRect, const Radius.circular(5)),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(windRect, const Radius.circular(5)),
      stroke,
    );
    final wiperPaint = Paint()
      ..color = inkColor.withValues(alpha: 0.45)
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(cx - 28, windRect.bottom - 2), Offset(cx - 10, windRect.top + 9), wiperPaint);
    canvas.drawLine(Offset(cx + 8, windRect.bottom - 2), Offset(cx + 26, windRect.top + 9), wiperPaint);

    // 4. Prominent wide slatted truck grille
    final grilleRect = Rect.fromCenter(center: Offset(cx, size.height * 0.50), width: 78, height: 26);
    canvas.drawRRect(RRect.fromRectAndRadius(grilleRect, const Radius.circular(4)), fill);
    for (final dy in [-7.5, -2.5, 2.5, 7.5]) {
      canvas.drawLine(
        Offset(grilleRect.left + 8, grilleRect.center.dy + dy),
        Offset(grilleRect.right - 8, grilleRect.center.dy + dy),
        Paint()
          ..color = surfaceColor.withValues(alpha: 0.80)
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round,
      );
    }

    // 5. Heavy-duty steel bumper + lower recessed headlamps
    final bumperRect = Rect.fromLTWH(cabRect.left - 5, cabRect.bottom - 22, cabRect.width + 10, 22);
    canvas.drawRRect(RRect.fromRectAndRadius(bumperRect, const Radius.circular(5)), fill);
    // Lower headlamps inside heavy bumper
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(bumperRect.left + 7, bumperRect.top + 5, 20, 11), const Radius.circular(3)),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(bumperRect.right - 27, bumperRect.top + 5, 20, 11), const Radius.circular(3)),
      Paint()..color = surfaceColor,
    );

    // 6. Sturdy heavy tires
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(cabRect.left + 4, cabRect.bottom - 1, 24, 26), const Radius.circular(6)),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(cabRect.right - 28, cabRect.bottom - 1, 24, 26), const Radius.circular(6)),
      fill,
    );

    // 7. Highlighted Front Plate centered on heavy bumper + directional arrow
    final plateRect = Rect.fromCenter(center: Offset(cx, bumperRect.center.dy), width: 54, height: 19);
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.13, plateRect.center.dy),
      Offset(bumperRect.left - 8, plateRect.center.dy),
    );
  }

  void _drawTruckRear(Canvas canvas, Size size) {
    final cx = size.width * 0.56;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Tall boxy cargo box
    final boxRect = Rect.fromLTWH(cx - 64, size.height * 0.15, 128, size.height * 0.52);
    canvas.drawRRect(
      RRect.fromRectAndRadius(boxRect, const Radius.circular(6)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(boxRect, const Radius.circular(6)),
      stroke,
    );
    // Top corner clearance marker lights
    for (final dx in [-52.0, -10.0, 0.0, 10.0, 52.0]) {
      canvas.drawCircle(
        Offset(cx + dx, boxRect.top + 8),
        2.3,
        Paint()..color = accentColor,
      );
    }

    // 2. Double rear cargo doors: vertical center seam + twin vertical locking rods
    canvas.drawLine(
      Offset(cx, boxRect.top + 14),
      Offset(cx, boxRect.bottom),
      Paint()
        ..color = inkColor.withValues(alpha: 0.55)
        ..strokeWidth = 2.2,
    );
    final rodPaint = Paint()
      ..color = inkColor.withValues(alpha: 0.40)
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;
    for (final dx in [-18.0, 18.0]) {
      canvas.drawLine(
        Offset(cx + dx, boxRect.top + 16),
        Offset(cx + dx, boxRect.bottom - 8),
        rodPaint,
      );
    }
    // Door hinges on outer left & right edges
    for (final dy in [0.28, 0.48]) {
      canvas.drawRect(Rect.fromCenter(center: Offset(boxRect.left + 3, size.height * dy), width: 6, height: 8), fill);
      canvas.drawRect(Rect.fromCenter(center: Offset(boxRect.right - 3, size.height * dy), width: 6, height: 8), fill);
    }

    // 3. Heavy rear frame + horizontal tail lamps + steel underrun bumper bar
    final tailBar = Rect.fromLTWH(boxRect.left + 2, boxRect.bottom, boxRect.width - 4, 16);
    canvas.drawRect(tailBar, fill);
    // Horizontal tail lamps (left & right)
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(tailBar.left + 6, tailBar.top + 4, 26, 8), const Radius.circular(2)),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(tailBar.right - 32, tailBar.top + 4, 26, 8), const Radius.circular(2)),
      Paint()..color = surfaceColor,
    );
    // Lower steel underrun guard bar
    final underrunY = tailBar.bottom + 10;
    canvas.drawLine(Offset(cx - 46, tailBar.bottom), Offset(cx - 46, underrunY), stroke);
    canvas.drawLine(Offset(cx + 46, tailBar.bottom), Offset(cx + 46, underrunY), stroke);
    canvas.drawLine(
      Offset(cx - 56, underrunY),
      Offset(cx + 56, underrunY),
      Paint()
        ..color = inkColor
        ..strokeWidth = 4.0
        ..strokeCap = StrokeCap.round,
    );

    // 4. Dual rear wheels (wider twin-tire heavy truck stance)
    for (final x in [boxRect.left + 2, boxRect.left + 17, boxRect.right - 31, boxRect.right - 16]) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(x, tailBar.bottom - 2, 13, 28), const Radius.circular(4)),
        fill,
      );
    }

    // 5. Highlighted Rear Plate centered cleanly + directional arrow
    final plateRect = Rect.fromCenter(center: Offset(cx, boxRect.bottom - 14), width: 56, height: 20);
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.13, plateRect.center.dy),
      Offset(boxRect.left - 8, plateRect.center.dy),
    );
  }

  void _drawCarSide(Canvas canvas, Size size) {
    final cy = size.height * 0.56;
    final fill = Paint()..color = inkColor;
    final body = Path()
      ..moveTo(size.width * 0.20, cy + 12)
      ..lineTo(size.width * 0.24, cy - 6)
      ..lineTo(size.width * 0.36, cy - 26)
      ..lineTo(size.width * 0.66, cy - 26)
      ..lineTo(size.width * 0.78, cy - 6)
      ..lineTo(size.width * 0.82, cy + 12)
      ..close();
    canvas.drawPath(body, fill);
    canvas.drawCircle(
      Offset(size.width * 0.34, cy + 16),
      15,
      Paint()..color = accentColor,
    );
    canvas.drawCircle(
      Offset(size.width * 0.68, cy + 16),
      15,
      Paint()..color = accentColor,
    );
  }

  void _drawCarInterior(Canvas canvas, Size size) {
    final cx = size.width * 0.50;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.0;
    // Steering wheel
    canvas.drawCircle(Offset(cx - 24, size.height * 0.54), 26, stroke);
    canvas.drawCircle(
      Offset(cx - 24, size.height * 0.54),
      8,
      Paint()..color = accentColor,
    );
    // Dashboard arc
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx + 28, size.height * 0.48),
          width: 48,
          height: 28,
        ),
        const Radius.circular(8),
      ),
      Paint()..color = mutedFill,
    );
  }

  void _drawBicycleSide(Canvas canvas, Size size) {
    final wheelY = size.height * 0.64;
    final rearHub = Offset(size.width * 0.29, wheelY);
    final frontHub = Offset(size.width * 0.71, wheelY);
    final bottomBracket = Offset(size.width * 0.47, wheelY + 2);
    final seatCluster = Offset(size.width * 0.41, size.height * 0.40);
    final headTop = Offset(size.width * 0.63, size.height * 0.39);
    final headBottom = Offset(size.width * 0.65, size.height * 0.46);
    final wheelR = size.width * 0.135;
    final innerR = wheelR * 0.76;

    final tirePaint = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.6;
    final rimPaint = Paint()
      ..color = inkColor.withValues(alpha: 0.35)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6;
    final spokePaint = Paint()
      ..color = inkColor.withValues(alpha: 0.28)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;
    final framePaint = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.6
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // 1. Front & rear wheels: tires, inner rims, hubs, and radial spokes
    const diag = 0.7071;
    final spokeDirs = <Offset>[
      const Offset(1, 0),
      const Offset(-1, 0),
      const Offset(0, 1),
      const Offset(0, -1),
      const Offset(diag, diag),
      const Offset(-diag, diag),
      const Offset(diag, -diag),
      const Offset(-diag, -diag),
    ];
    for (final hub in [rearHub, frontHub]) {
      canvas.drawCircle(hub, wheelR, Paint()..color = mutedFill.withValues(alpha: 0.45));
      for (final d in spokeDirs) {
        canvas.drawLine(
          hub + Offset(d.dx * 4, d.dy * 4),
          hub + Offset(d.dx * innerR, d.dy * innerR),
          spokePaint,
        );
      }
      canvas.drawCircle(hub, innerR, rimPaint);
      canvas.drawCircle(hub, wheelR, tirePaint);
      canvas.drawCircle(hub, 4.2, fill);
    }

    // 2. Diamond frame (chainstays, seatstays, seat tube, top tube, down tube)
    final frame = Path()
      ..moveTo(rearHub.dx, rearHub.dy)
      ..lineTo(bottomBracket.dx, bottomBracket.dy)
      ..lineTo(seatCluster.dx, seatCluster.dy)
      ..lineTo(rearHub.dx, rearHub.dy)
      ..moveTo(seatCluster.dx, seatCluster.dy)
      ..lineTo(headTop.dx, headTop.dy)
      ..lineTo(headBottom.dx, headBottom.dy)
      ..lineTo(bottomBracket.dx, bottomBracket.dy);
    canvas.drawPath(frame, framePaint);

    // 3. Front fork, stem & handlebars
    final stemTop = Offset(size.width * 0.61, size.height * 0.31);
    final forkAndBars = Path()
      ..moveTo(headBottom.dx, headBottom.dy)
      ..lineTo(frontHub.dx, frontHub.dy)
      ..moveTo(headTop.dx, headTop.dy)
      ..lineTo(stemTop.dx, stemTop.dy)
      ..lineTo(stemTop.dx + 14, stemTop.dy)
      ..quadraticBezierTo(
        stemTop.dx + 22,
        stemTop.dy + 2,
        stemTop.dx + 18,
        stemTop.dy + 12,
      );
    canvas.drawPath(forkAndBars, framePaint);

    // 4. Seat post & saddle
    final saddleBase = Offset(size.width * 0.39, size.height * 0.325);
    canvas.drawLine(seatCluster, saddleBase, framePaint);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(saddleBase.dx + 2, saddleBase.dy - 2),
          width: 28,
          height: 7.5,
        ),
        const Radius.circular(4),
      ),
      fill,
    );

    // 5. Crankset / chainring & pedals highlighted subtly in theme primary accent
    canvas.drawCircle(bottomBracket, 11.5, Paint()..color = accentColor);
    canvas.drawCircle(
      bottomBracket,
      11.5,
      Paint()
        ..color = inkColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0,
    );
    canvas.drawCircle(bottomBracket, 3.8, Paint()..color = onAccentColor);
    // Crank arm + pedal
    final pedalPos = Offset(bottomBracket.dx + 11, bottomBracket.dy + 14);
    canvas.drawLine(
      bottomBracket,
      pedalPos,
      Paint()
        ..color = accentColor
        ..strokeWidth = 3.2
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: pedalPos, width: 12, height: 4.5),
        const Radius.circular(2),
      ),
      fill,
    );
  }

  void _drawLiveSelfie(Canvas canvas, Size size) {
    final cx = size.width * 0.50;
    final cy = size.height * 0.48;

    // Accent face framing oval
    final ovalRect = Rect.fromCenter(
      center: Offset(cx, cy),
      width: size.width * 0.44,
      height: size.height * 0.58,
    );
    canvas.drawOval(ovalRect, Paint()..color = mutedFill);
    canvas.drawOval(
      ovalRect,
      Paint()
        ..color = accentColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4.0,
    );

    // Head silhouette
    final headR = size.width * 0.105;
    canvas.drawCircle(
      Offset(cx, cy - size.height * 0.08),
      headR,
      Paint()..color = inkColor,
    );

    // Shoulders arc clipped neatly inside oval
    final shoulderPath = Path()
      ..moveTo(cx - size.width * 0.17, cy + size.height * 0.20)
      ..quadraticBezierTo(
        cx,
        cy + size.height * 0.02,
        cx + size.width * 0.17,
        cy + size.height * 0.20,
      )
      ..close();
    canvas.save();
    canvas.clipPath(Path()..addOval(ovalRect));
    canvas.drawPath(shoulderPath, Paint()..color = inkColor);
    canvas.restore();
  }

  void _drawDocumentSheet(Canvas canvas, Size size) {
    final rect = Rect.fromCenter(
      center: Offset(size.width * 0.54, size.height * 0.50),
      width: size.width * 0.44,
      height: size.height * 0.56,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(10)),
      Paint()..color = mutedFill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(10)),
      Paint()
        ..color = inkColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.0,
    );
    final headerRect = Rect.fromLTWH(
      rect.left + 14,
      rect.top + 16,
      rect.width - 28,
      18,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(headerRect, const Radius.circular(4)),
      Paint()..color = accentColor,
    );
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.16, headerRect.center.dy),
      Offset(rect.left - 8, headerRect.center.dy),
    );
  }

  @override
  bool shouldRepaint(covariant _GuidedSamplePainter old) =>
      old.kind != kind ||
      old.inkColor != inkColor ||
      old.accentColor != accentColor;
}
