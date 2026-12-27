import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../trips/presentation/live_trip_screen.dart';
import '../trips/services/trip_service.dart';
import 'pin_request_service.dart';
import 'package:sese_core/sese_core.dart';

/// Post-submission confirmation screen for a Peer-to-Peer Request Address.
/// Watches live request updates to transition straight into [LiveTripScreen]
/// upon acceptance, handles timeouts cleanly, and lets the sender cancel.
class PinRequestConfirmationScreen extends StatefulWidget {
  final String requestId;
  final String shareUrl;
  final String targetPhone;
  final int holdTimeoutMinutes;
  final bool recipientRegistered;

  const PinRequestConfirmationScreen({
    super.key,
    required this.requestId,
    required this.shareUrl,
    required this.targetPhone,
    required this.holdTimeoutMinutes,
    required this.recipientRegistered,
  });

  @override
  State<PinRequestConfirmationScreen> createState() =>
      _PinRequestConfirmationScreenState();
}

class _PinRequestConfirmationScreenState
    extends State<PinRequestConfirmationScreen> {
  StreamSubscription<PendingPinRequest?>? _reqSub;
  Timer? _countdownTimer;
  PendingPinRequest? _liveReq;
  bool _cancelling = false;
  bool _retrying = false;
  bool _navigatedToTrip = false;

  String get _shareMessage =>
      'Hi! I requested your location on SeSe Ride so a driver can be dispatched automatically. '
      'Tap this link within ${widget.holdTimeoutMinutes} minutes to share your pin: ${widget.shareUrl}';

  @override
  void initState() {
    super.initState();
    _reqSub =
        PinRequestService.instance.watchRequest(widget.requestId).listen((req) {
      if (!mounted || req == null) return;
      setState(() => _liveReq = req);
      if (req.isAcceptedOrBroadcasted &&
          (req.tripId ?? '').isNotEmpty &&
          !_navigatedToTrip &&
          PinRequestService.instance.claimTripNavigation(req.tripId!)) {
        _navigatedToTrip = true;
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(
            builder: (_) => LiveTripScreen(
              tripId: req.tripId!,
              repository: FirestoreTripRepository(),
            ),
          ),
        );
      }
    });
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _reqSub?.cancel();
    _countdownTimer?.cancel();
    super.dispose();
  }

  String _formatRemaining() {
    final expiresAt = _liveReq?.expiresAt;
    if (expiresAt == null) return '${widget.holdTimeoutMinutes}m';
    final diff = expiresAt.difference(DateTime.now());
    if (diff.isNegative) return '00:00';
    final mins = diff.inMinutes.toString().padLeft(2, '0');
    final secs = (diff.inSeconds % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  Future<void> _handleCancel() async {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    try {
      await PinRequestService.instance.cancelPinRequest(widget.requestId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Address request cancelled.')),
      );
      Navigator.of(context).pop(false);
    } catch (e) {
      if (!mounted) return;
      setState(() => _cancelling = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(FriendlyErrorMapper.format(e))),
      );
    }
  }

  Future<void> _handleRetry() async {
    if (_retrying) return;
    setState(() => _retrying = true);
    try {
      await PinRequestService.instance.retryPinRequest(widget.requestId);
      if (!mounted) return;
      setState(() => _retrying = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Address request re-sent!')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _retrying = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(FriendlyErrorMapper.format(e))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final req = _liveReq;
    final isTimedOut = req != null && req.isTimedOut;
    final isDeclined = req?.status == 'declined';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Address Request Sent'),
        automaticallyImplyLeading: false,
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: (constraints.maxHeight - 48).clamp(0.0, double.infinity),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 8),
              Center(
                child: Container(
                  width: 80,
                  height: 80,
                  decoration: BoxDecoration(
                    color: isTimedOut || isDeclined
                        ? cs.errorContainer
                        : cs.primaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    isTimedOut
                        ? Icons.timer_off_rounded
                        : (isDeclined
                            ? Icons.cancel_outlined
                            : Icons.pin_drop_rounded),
                    size: 42,
                    color: isTimedOut || isDeclined
                        ? cs.onErrorContainer
                        : cs.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Text(
                isTimedOut
                    ? 'Address Request Timed Out'
                    : (isDeclined
                        ? 'Address Request Declined'
                        : 'Address request sent!'),
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                isTimedOut
                    ? 'Your receiver/sender (${widget.targetPhone}) could not confirm the address request in time.'
                    : (isDeclined
                        ? '${widget.targetPhone} declined the address request.'
                        : 'Please call or message ${widget.targetPhone} to tap Accept on WhatsApp or in their SeSe Ride app within ${widget.holdTimeoutMinutes} minutes (${_formatRemaining()} left). '
                            'You can leave the app now — we will automatically calculate the price and broadcast to drivers as soon as they accept.'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              if (!isTimedOut &&
                  !isDeclined &&
                  widget.recipientRegistered) ...[
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.notifications_active_rounded,
                        size: 18,
                        color: cs.onSecondaryContainer,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'SeSe Ride alert sent directly to their app. You can also share the link below.',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSecondaryContainer,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (!isTimedOut && !isDeclined) ...[
                const SizedBox(height: 20),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          widget.shareUrl,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Copy link',
                        icon: const Icon(Icons.copy_rounded, size: 18),
                        onPressed: () {
                          Clipboard.setData(
                              ClipboardData(text: widget.shareUrl));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Link copied!')),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 24),
              if (isTimedOut) ...[
                FilledButton.icon(
                  key: const Key('pin_request_retry_btn'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: _retrying ? null : _handleRetry,
                  icon: _retrying
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.refresh_rounded),
                  label: Text(
                    _retrying ? 'Retrying…' : 'Retry Request',
                    style: const TextStyle(
                        fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                ),
                const SizedBox(height: 12),
              ] else if (!isDeclined) ...[
                FilledButton.icon(
                  key: const Key('share_pin_request_link_btn'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: () {
                    Share.share(_shareMessage,
                        subject: 'Share your SeSe location');
                  },
                  icon: const Icon(Icons.share_rounded),
                  label: const Text(
                    'Share Link via WhatsApp / SMS',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  key: const Key('pin_request_done_btn'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('Done — Back to Home'),
                ),
                const SizedBox(height: 8),
              ],
              TextButton.icon(
                key: const Key('pin_request_cancel_btn'),
                style: TextButton.styleFrom(
                  foregroundColor: isDeclined ? cs.primary : cs.error,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                onPressed: _cancelling
                    ? null
                    : (isDeclined
                        ? () => Navigator.of(context).pop(false)
                        : _handleCancel),
                icon: _cancelling
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: cs.error),
                      )
                    : Icon(isDeclined
                        ? Icons.arrow_back_rounded
                        : Icons.close_rounded),
                label: Text(
                  isDeclined
                      ? 'Back to Home'
                      : (_cancelling ? 'Cancelling…' : 'Cancel Request'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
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
