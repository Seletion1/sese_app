import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sese_core/sese_core.dart';
import 'package:share_plus/share_plus.dart';

import '../models/trip_models.dart';
import '../services/trip_share_service.dart';

/// Bottom sheet allowing customers, linked 3-way participants, or drivers
/// to generate, share, copy, or revoke a secure live trip tracking link
/// that works in any third-party web browser without requiring the app.
class ShareTripSheet extends StatefulWidget {
  final ActiveTrip trip;
  final bool isDriver;

  const ShareTripSheet({
    super.key,
    required this.trip,
    this.isDriver = false,
  });

  static Future<void> show(
    BuildContext context, {
    required ActiveTrip trip,
    bool isDriver = false,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (_) => ShareTripSheet(trip: trip, isDriver: isDriver),
    );
  }

  @override
  State<ShareTripSheet> createState() => _ShareTripSheetState();
}

class _ShareTripSheetState extends State<ShareTripSheet> {
  TripShareLink? _link;
  String? _error;
  bool _loading = true;
  bool _revoking = false;
  bool _copied = false;

  @override
  void initState() {
    super.initState();
    _loadLink();
  }

  Future<void> _loadLink({bool forceRefresh = false}) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final link = await TripShareService.instance.createOrGetShareLink(
        widget.trip.tripId,
        forceRefresh: forceRefresh,
      );
      if (!mounted) return;
      setState(() {
        _link = link;
        _loading = false;
      });
    } on TripShareException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.userMessage;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'Unable to prepare your live tracking link. Please try again.';
        _loading = false;
      });
    }
  }

  Future<void> _shareViaSystemSheet() async {
    final link = _link;
    if (link == null) return;
    final text = TripShareService.buildShareMessage(
      trip: widget.trip,
      link: link,
      isDriver: widget.isDriver,
    );
    final box = context.findRenderObject() as RenderBox?;
    final origin =
        box != null ? (box.localToGlobal(Offset.zero) & box.size) : null;
    await SharePlus.instance.share(
      ShareParams(
        text: text,
        subject: widget.trip.serviceType == 'ride'
            ? 'Track my live SeSe Ride'
            : 'Track my live SeSe Delivery',
        sharePositionOrigin: origin,
      ),
    );
  }

  Future<void> _copyLink() async {
    final link = _link;
    if (link == null) return;
    await Clipboard.setData(ClipboardData(text: link.shareUrl));
    if (!mounted) return;
    setState(() => _copied = true);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Live trip link copied. Anyone can open it in a browser.'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  Future<void> _stopSharing() async {
    if (_revoking) return;
    setState(() => _revoking = true);
    try {
      await TripShareService.instance.revokeShareLink(
        tripId: widget.trip.tripId,
        token: _link?.token,
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Live trip sharing stopped. The link is now expired.'),
        ),
      );
    } on TripShareException catch (e) {
      if (!mounted) return;
      setState(() => _revoking = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.userMessage)),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _revoking = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not stop sharing right now.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bottomPad = MediaQuery.of(context).padding.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomPad),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppColors.seseGold.withValues(alpha: 0.16),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.share_location_rounded,
                  color: Color(0xFFD97706),
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Share Live Trip',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Opens live in any web browser — no app required.',
                      style: TextStyle(
                        fontSize: 12,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),

          if (_loading) ...[
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 28),
              child: Center(child: CircularProgressIndicator()),
            ),
          ] else if (_error != null) ...[
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.red.withValues(alpha: 0.25)),
              ),
              child: Text(
                _error!,
                style: TextStyle(
                  fontSize: 13,
                  color: isDark ? Colors.red.shade200 : Colors.red.shade900,
                ),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () => _loadLink(forceRefresh: true),
              icon: const Icon(Icons.refresh),
              label: const Text('Try Again'),
            ),
          ] else if (_link != null) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF252530) : Colors.grey.shade100,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: isDark ? const Color(0xFF3A3A46) : Colors.grey.shade300,
                ),
              ),
              child: Row(
                children: [
                  const Icon(Icons.link_rounded, size: 18, color: Colors.grey),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _link!.shareUrl,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.verified_user_outlined,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Only live status, vehicle info, and route movement are shared. Phone numbers and fares stay private, and tracking stops automatically when the trip ends.',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: scheme.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: FilledButton.icon(
                    key: const Key('share_trip_system_button'),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.seseGold,
                      foregroundColor: Colors.black,
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                    onPressed: _shareViaSystemSheet,
                    icon: const Icon(Icons.share_rounded, size: 18),
                    label: const Text(
                      'Share Link',
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: OutlinedButton.icon(
                    key: const Key('share_trip_copy_button'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                    onPressed: _copyLink,
                    icon: Icon(
                      _copied ? Icons.check_rounded : Icons.copy_rounded,
                      size: 17,
                    ),
                    label: Text(_copied ? 'Copied' : 'Copy'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              key: const Key('share_trip_revoke_button'),
              onPressed: _revoking ? null : _stopSharing,
              icon: _revoking
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.link_off_rounded, size: 17, color: Colors.redAccent),
              label: Text(
                _revoking ? 'Stopping…' : 'Stop Sharing Link',
                style: const TextStyle(color: Colors.redAccent),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
