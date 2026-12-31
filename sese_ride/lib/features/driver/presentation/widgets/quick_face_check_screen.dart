import 'dart:io';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Result of calling `evaluateDriverFaceCheck`.
class FaceCheckPromptSpec {
  final bool required;
  final bool escalated;
  final String triggerCode;
  final String reasonMessage;
  final int failedAttempts;
  final int maxRetries;

  const FaceCheckPromptSpec({
    required this.required,
    required this.escalated,
    required this.triggerCode,
    required this.reasonMessage,
    required this.failedAttempts,
    required this.maxRetries,
  });

  factory FaceCheckPromptSpec.fromMap(Map<String, dynamic> m) =>
      FaceCheckPromptSpec(
        required: m['required'] == true,
        escalated: m['escalated'] == true,
        triggerCode: (m['triggerCode'] ?? '').toString(),
        reasonMessage: (m['reasonMessage'] ?? '').toString(),
        failedAttempts: m['failedAttempts'] is num
            ? (m['failedAttempts'] as num).toInt()
            : 0,
        maxRetries:
            m['maxRetries'] is num ? (m['maxRetries'] as num).toInt() : 2,
      );
}

/// Lightweight helper reusing `SharedPreferences`, `FirebaseFunctions`, and
/// `FirebaseStorage` for risk-based instant face checks (zero new packages).
class QuickFaceCheckService {
  QuickFaceCheckService._();
  static const String _deviceIdPrefKey = 'sese_driver_install_device_id';

  static Future<String> resolveDeviceId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = prefs.getString(_deviceIdPrefKey);
      if (existing != null && existing.trim().isNotEmpty) return existing;
      final generated =
          'drv_${Platform.operatingSystem}_${DateTime.now().microsecondsSinceEpoch}';
      await prefs.setString(_deviceIdPrefKey, generated);
      return generated;
    } catch (_) {
      return 'drv_unknown';
    }
  }

  static Future<FaceCheckPromptSpec?> evaluate({
    double? latitude,
    double? longitude,
  }) async {
    try {
      final deviceId = await resolveDeviceId();
      final callable = FirebaseFunctions.instance.httpsCallable(
        'evaluateDriverFaceCheck',
        options: HttpsCallableOptions(timeout: const Duration(seconds: 12)),
      );
      final res = await callable.call<dynamic>({
        'deviceId': deviceId,
        'latitude': ?latitude,
        'longitude': ?longitude,
      });
      if (res.data is Map) {
        return FaceCheckPromptSpec.fromMap(
          Map<String, dynamic>.from(res.data as Map),
        );
      }
    } catch (_) {
      // Degrade gracefully when offline or in widget tests without Firebase.
    }
    return null;
  }
}

/// Full-screen, flat, borderless instant face check screen (never a tiny
/// centered popup on iPad/tablet).
///
/// Reuses `ImageCompressionService.pickAndCompressImage` (front camera only)
/// and compares live server-side against the driver's verified reference photo.
class QuickFaceCheckScreen extends StatefulWidget {
  final String driverId;
  final FaceCheckPromptSpec spec;

  /// Optional test seam for live camera capture.
  final Future<XFile?> Function()? captureOverride;

  /// Optional test seam for server verification.
  final Future<Map<String, dynamic>> Function(String livePhotoUrl)?
      verifyOverride;

  const QuickFaceCheckScreen({
    super.key,
    required this.driverId,
    required this.spec,
    this.captureOverride,
    this.verifyOverride,
  });

  /// Evaluates risk triggers server-side and opens [QuickFaceCheckScreen]
  /// full-screen ONLY if a trigger fired. Returns `true` when the driver is
  /// cleared to continue working, or `false` if escalated / dismissed.
  static Future<bool> checkAndPromptIfNeeded(
    BuildContext context, {
    required String driverId,
    double? latitude,
    double? longitude,
  }) async {
    final spec = await QuickFaceCheckService.evaluate(
      latitude: latitude,
      longitude: longitude,
    );
    if (spec == null || !spec.required) return true;
    if (!context.mounted) return false;

    final passed = await Navigator.of(context, rootNavigator: true).push<bool>(
      MaterialPageRoute<bool>(
        fullscreenDialog: true,
        builder: (_) => QuickFaceCheckScreen(
          driverId: driverId,
          spec: spec,
        ),
      ),
    );
    return passed == true;
  }

  @override
  State<QuickFaceCheckScreen> createState() => _QuickFaceCheckScreenState();
}

class _QuickFaceCheckScreenState extends State<QuickFaceCheckScreen> {
  bool _busy = false;
  late bool _escalated = widget.spec.escalated;
  String? _feedback;
  int _remainingRetries = 2;

  @override
  void initState() {
    super.initState();
    _remainingRetries =
        (widget.spec.maxRetries + 1 - widget.spec.failedAttempts).clamp(0, 3);
  }

  Future<void> _captureAndVerify() async {
    if (_busy || _escalated) return;

    if (widget.captureOverride == null) {
      final perm = await MediaPermissionService.ensureFor(ImageSource.camera);
      if (!mounted) return;
      if (perm != MediaPermissionOutcome.granted) {
        await MediaPermissionService.promptIfPermanentlyDenied(context);
        setState(() {
          _feedback =
              'Camera access is required for Quick Face Check. Enable camera permission and try again.';
        });
        return;
      }
    }

    setState(() {
      _busy = true;
      _feedback = null;
    });

    try {
      final XFile? file = widget.captureOverride != null
          ? await widget.captureOverride!()
          : await ImageCompressionService.pickAndCompressImage(
              source: ImageSource.camera,
              preferredCameraDevice: CameraDevice.front,
              maxDimension: 1200,
              quality: 82,
              targetScreen: 'quick_face_check',
              targetField: 'live_selfie',
              userId: widget.driverId,
            );
      if (file == null || !mounted) {
        setState(() => _busy = false);
        return;
      }

      final Map<String, dynamic> outcome;
      if (widget.verifyOverride != null) {
        outcome = await widget.verifyOverride!(file.path);
      } else {
        final bytes = await file.readAsBytes();
        final ts = DateTime.now().millisecondsSinceEpoch;
        final ref = FirebaseStorage.instance.ref(
          'driver_documents/${widget.driverId}/face_check_$ts.jpg',
        );
        await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
        final url = await ref.getDownloadURL();
        final deviceId = await QuickFaceCheckService.resolveDeviceId();
        final callable = FirebaseFunctions.instance.httpsCallable(
          'verifyDriverFaceCheck',
          options: HttpsCallableOptions(timeout: const Duration(seconds: 30)),
        );
        final res = await callable.call<dynamic>({
          'livePhotoUrl': url,
          'deviceId': deviceId,
          'triggerCode': widget.spec.triggerCode,
          'triggerReason': widget.spec.reasonMessage,
        });
        outcome = res.data is Map
            ? Map<String, dynamic>.from(res.data as Map)
            : const <String, dynamic>{};
      }

      if (!mounted) return;
      if (outcome['passed'] == true) {
        Navigator.of(context).pop(true);
        return;
      }

      setState(() {
        _escalated = outcome['escalated'] == true;
        _remainingRetries = outcome['remainingRetries'] is num
            ? (outcome['remainingRetries'] as num).toInt()
            : 0;
        _feedback = (outcome['message'] ?? '').toString().trim().isNotEmpty
            ? outcome['message'].toString()
            : 'Could not clearly match your face. Move to bright lighting and try again.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _feedback = FriendlyErrorMapper.format(
          e,
          fallback: 'Could not complete face check. Please try again.',
        );
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        backgroundColor: cs.surface,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
        ),
        title: const Text('Quick Face Check'),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 28),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Spacer(),
                  Center(
                    child: Container(
                      width: 112,
                      height: 112,
                      decoration: BoxDecoration(
                        color: _escalated
                            ? cs.errorContainer
                            : cs.primary.withValues(alpha: 0.14),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        _escalated
                            ? Icons.support_agent_rounded
                            : Icons.face_retouching_natural,
                        size: 54,
                        color: _escalated ? cs.onErrorContainer : cs.primary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text(
                    _escalated
                        ? 'Sent to SeseHub Review'
                        : "Quick Face Check — confirm it's you to continue working",
                    textAlign: TextAlign.center,
                    style: tt.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (widget.spec.reasonMessage.isNotEmpty)
                    Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          widget.spec.reasonMessage,
                          textAlign: TextAlign.center,
                          style: tt.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  const SizedBox(height: 16),
                  Text(
                    _escalated
                        ? 'New jobs and payouts are paused while our team reviews your account. You are not banned — we will notify you as soon as it is cleared.'
                        : 'Take a quick live selfie in good lighting. Once confirmed, you can continue working immediately.',
                    textAlign: TextAlign.center,
                    style: tt.bodyMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                  if (_feedback != null) ...[
                    const SizedBox(height: 18),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: cs.errorContainer,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Text(
                        _feedback!,
                        textAlign: TextAlign.center,
                        style: tt.bodySmall?.copyWith(
                          color: cs.onErrorContainer,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                  const Spacer(flex: 2),
                  if (_escalated)
                    FilledButton(
                      key: const Key('face_check_escalated_done_btn'),
                      onPressed: () => Navigator.of(context).pop(false),
                      child: const Text('Return to Dashboard'),
                    )
                  else
                    FilledButton.icon(
                      key: const Key('face_check_capture_btn'),
                      onPressed: _busy ? null : _captureAndVerify,
                      icon: _busy
                          ? SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: cs.onPrimary,
                              ),
                            )
                          : const Icon(Icons.photo_camera_front_outlined),
                      label: Text(
                        _busy
                            ? 'Verifying…'
                            : (_feedback != null && _remainingRetries > 0
                                ? 'Try Again ($_remainingRetries left)'
                                : 'Take Quick Selfie'),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
