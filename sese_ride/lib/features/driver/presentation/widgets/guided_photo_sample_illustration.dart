import 'package:flutter/material.dart';

/// Semantic illustration variants for guided onboarding & fleet photo steps.
/// Drawn purely with native [CustomPainter] vector paths using theme tokens
/// (zero PNG assets, zero hardcoded colors).
enum GuidedSampleKind {
  liveSelfie,
  idFront,
  idBack,
  driversLicense,
  motorcycleRear,
  motorcycleFront,
  carFront,
  carRear,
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
      case GuidedSampleKind.motorcycleRear:
        _drawMotorcycleRear(canvas, size);
      case GuidedSampleKind.motorcycleFront:
        _drawMotorcycleFront(canvas, size);
      case GuidedSampleKind.carFront:
        _drawCarFront(canvas, size);
      case GuidedSampleKind.carRear:
        _drawCarRear(canvas, size);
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

  void _drawMotorcycleRear(Canvas canvas, Size size) {
    final cx = size.width * 0.54;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()
      ..color = inkColor
      ..style = PaintingStyle.fill;

    // Handlebars & mirrors
    canvas.drawLine(
      Offset(cx - 46, size.height * 0.25),
      Offset(cx + 46, size.height * 0.23),
      stroke,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx - 40, size.height * 0.19),
          width: 24,
          height: 11,
        ),
        const Radius.circular(3),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx + 40, size.height * 0.17),
          width: 24,
          height: 11,
        ),
        const Radius.circular(3),
      ),
      fill,
    );

    // Headlamp / console outline
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx, size.height * 0.25),
          width: 30,
          height: 16,
        ),
        const Radius.circular(4),
      ),
      stroke,
    );

    // Seat & rear cowling silhouette
    final seatPath = Path()
      ..moveTo(cx - 28, size.height * 0.56)
      ..quadraticBezierTo(cx - 32, size.height * 0.38, cx - 12, size.height * 0.35)
      ..lineTo(cx + 12, size.height * 0.35)
      ..quadraticBezierTo(cx + 32, size.height * 0.38, cx + 28, size.height * 0.56)
      ..close();
    canvas.drawPath(seatPath, fill);

    // Tail lamp cutout
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx, size.height * 0.53),
          width: 34,
          height: 8,
        ),
        const Radius.circular(4),
      ),
      Paint()..color = surfaceColor,
    );

    // Exhaust pipe on right
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(cx + 34, size.height * 0.72),
        width: 16,
        height: 22,
      ),
      fill,
    );

    // Rear wheel
    final wheelPath = Path()
      ..moveTo(cx - 12, size.height * 0.68)
      ..lineTo(cx + 12, size.height * 0.68)
      ..lineTo(cx + 9, size.height * 0.87)
      ..lineTo(cx - 9, size.height * 0.87)
      ..close();
    canvas.drawPath(wheelPath, fill);

    // Highlighted Rear Plate
    final plateRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.62),
      width: 54,
      height: 24,
    );
    _drawHighlightedPlate(canvas, plateRect, 'A150');

    // Bold directional arrow pointing at rear plate
    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.18, plateRect.center.dy + 4),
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

  void _drawCarFront(Canvas canvas, Size size) {
    final cx = size.width * 0.54;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // Cabin roof & windshield
    final cabin = Path()
      ..moveTo(cx - 56, size.height * 0.46)
      ..lineTo(cx - 42, size.height * 0.26)
      ..lineTo(cx + 42, size.height * 0.26)
      ..lineTo(cx + 56, size.height * 0.46)
      ..close();
    canvas.drawPath(cabin, Paint()..color = mutedFill);
    canvas.drawPath(cabin, stroke);

    // Side mirrors
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx - 64, size.height * 0.44),
          width: 14,
          height: 9,
        ),
        const Radius.circular(3),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(cx + 64, size.height * 0.44),
          width: 14,
          height: 9,
        ),
        const Radius.circular(3),
      ),
      fill,
    );

    // Main front bumper body
    final bodyRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.60),
      width: 136,
      height: 54,
    );
    final bodyRRect =
        RRect.fromRectAndRadius(bodyRect, const Radius.circular(14));
    canvas.drawRRect(bodyRRect, fill);

    // Headlamps
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 10, bodyRect.top + 10, 26, 12),
        const Radius.circular(4),
      ),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 36, bodyRect.top + 10, 26, 12),
        const Radius.circular(4),
      ),
      Paint()..color = surfaceColor,
    );

    // Tires
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 8, bodyRect.bottom - 4, 24, 22),
        const Radius.circular(5),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 32, bodyRect.bottom - 4, 24, 22),
        const Radius.circular(5),
      ),
      fill,
    );

    // Highlighted Front License Plate
    final plateRect = Rect.fromCenter(
      center: Offset(cx, bodyRect.bottom - 16),
      width: 56,
      height: 20,
    );
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');

    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.14, plateRect.center.dy),
      Offset(bodyRect.left - 8, plateRect.center.dy),
    );
  }

  void _drawCarRear(Canvas canvas, Size size) {
    final cx = size.width * 0.54;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.2
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = inkColor;

    // Rear window
    final cabin = Path()
      ..moveTo(cx - 54, size.height * 0.45)
      ..lineTo(cx - 40, size.height * 0.27)
      ..lineTo(cx + 40, size.height * 0.27)
      ..lineTo(cx + 54, size.height * 0.45)
      ..close();
    canvas.drawPath(cabin, Paint()..color = mutedFill);
    canvas.drawPath(cabin, stroke);

    // Trunk & rear bumper
    final bodyRect = Rect.fromCenter(
      center: Offset(cx, size.height * 0.59),
      width: 136,
      height: 56,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(bodyRect, const Radius.circular(14)),
      fill,
    );

    // Tail lamps (wider rectangular rear lights)
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 8, bodyRect.top + 8, 30, 12),
        const Radius.circular(3),
      ),
      Paint()..color = surfaceColor,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 38, bodyRect.top + 8, 30, 12),
        const Radius.circular(3),
      ),
      Paint()..color = surfaceColor,
    );

    // Tires
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.left + 8, bodyRect.bottom - 4, 24, 22),
        const Radius.circular(5),
      ),
      fill,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(bodyRect.right - 32, bodyRect.bottom - 4, 24, 22),
        const Radius.circular(5),
      ),
      fill,
    );

    // Highlighted Rear License Plate
    final plateRect = Rect.fromCenter(
      center: Offset(cx, bodyRect.center.dy + 6),
      width: 56,
      height: 20,
    );
    _drawHighlightedPlate(canvas, plateRect, 'LAG 123');

    _drawAccentArrow(
      canvas,
      Offset(size.width * 0.14, plateRect.center.dy),
      Offset(bodyRect.left - 8, plateRect.center.dy),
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
    final cy = size.height * 0.62;
    final stroke = Paint()
      ..color = inkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;
    canvas.drawCircle(Offset(size.width * 0.32, cy), 24, stroke);
    canvas.drawCircle(Offset(size.width * 0.68, cy), 24, stroke);
    canvas.drawLine(
      Offset(size.width * 0.32, cy),
      Offset(size.width * 0.48, cy - 26),
      stroke,
    );
    canvas.drawLine(
      Offset(size.width * 0.48, cy - 26),
      Offset(size.width * 0.68, cy),
      stroke,
    );
    canvas.drawLine(
      Offset(size.width * 0.32, cy),
      Offset(size.width * 0.52, cy),
      stroke,
    );
    canvas.drawCircle(
      Offset(size.width * 0.50, cy),
      8,
      Paint()..color = accentColor,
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
