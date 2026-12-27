import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

import '../../widgets/map_provider.dart';
import '../customer/services/location_service.dart';
import 'pin_request_service.dart';
import 'package:sese_core/sese_core.dart';

/// In-app incoming Peer-to-Peer Address Request overlay for registered SeSe Ride
/// recipients. Reuses SeSe theme tokens and `SeSeMapView` with zero hardcoded colors.
class IncomingPinRequestSheet extends StatefulWidget {
  final PendingPinRequest request;
  final String recipientUserId;
  final String? recipientName;
  final LatLng initialPosition;

  const IncomingPinRequestSheet({
    super.key,
    required this.request,
    required this.recipientUserId,
    this.recipientName,
    required this.initialPosition,
  });

  @override
  State<IncomingPinRequestSheet> createState() =>
      _IncomingPinRequestSheetState();
}

class _IncomingPinRequestSheetState extends State<IncomingPinRequestSheet> {
  final SeSeMapController _mapController = SeSeMapController();
  late LatLng _selectedPin;
  String _resolvedAddress = 'Detecting your current location...';
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _selectedPin = widget.initialPosition;
    _resolveCurrentGps();
  }

  Future<void> _resolveCurrentGps() async {
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 8),
        ),
      );
      if (!mounted) return;
      final ll = LatLng(pos.latitude, pos.longitude);
      setState(() => _selectedPin = ll);
      _mapController.recenterTo(ll, 16.5);
      await _reverseGeocode(ll);
    } catch (_) {
      final cached = LocationService.lastKnownPosition;
      if (cached != null && mounted) {
        setState(() => _selectedPin = cached);
        _mapController.recenterTo(cached, 16.5);
        await _reverseGeocode(cached);
      } else {
        await _reverseGeocode(_selectedPin);
      }
    }
  }

  Future<void> _reverseGeocode(LatLng pt) async {
    try {
      final addr = await LocationService.reverseGeocode(
        pt.latitude,
        pt.longitude,
      );
      if (!mounted) return;
      setState(() {
        _resolvedAddress = addr.trim().isNotEmpty
            ? addr.trim()
            : '${pt.latitude.toStringAsFixed(5)}, ${pt.longitude.toStringAsFixed(5)}';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _resolvedAddress =
            '${pt.latitude.toStringAsFixed(5)}, ${pt.longitude.toStringAsFixed(5)}';
      });
    }
  }

  Future<void> _accept() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await PinRequestService.instance.acceptPinRequest(
        requestId: widget.request.requestId,
        lat: _selectedPin.latitude,
        lng: _selectedPin.longitude,
        address: _resolvedAddress,
        targetUserId: widget.recipientUserId,
        targetName: widget.recipientName,
      );
      if (!mounted) return;
      Navigator.of(context).pop('accepted');
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Location shared! Calculating fare and broadcasting to nearby drivers...',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _submitting = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(FriendlyErrorMapper.format(e))),
      );
    }
  }

  Future<void> _decline() async {
    if (_submitting) return;
    setState(() => _submitting = true);
    try {
      await PinRequestService.instance.declinePinRequest(
        widget.request.requestId,
      );
    } catch (_) {}
    if (mounted) {
      Navigator.of(context).pop('declined');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final req = widget.request;

    return SafeArea(
      child: Container(
        decoration: BoxDecoration(
          color: cs.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 44,
                height: 4,
                decoration: BoxDecoration(
                  color: cs.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: cs.primaryContainer,
                  child: Icon(
                    Icons.pin_drop_rounded,
                    color: cs.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Location Request',
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        '${req.initiatorName} (${req.initiatorPhone})',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    req.orderTypeLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Icon(Icons.payments_outlined,
                    size: 16, color: cs.onSurfaceVariant),
                const SizedBox(width: 6),
                Text(
                  req.paymentInfoLabel,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: cs.onSurface,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: SizedBox(
                height: (MediaQuery.of(context).size.height * 0.42).clamp(280.0, 420.0),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    SeSeMapView(
                      mapContext: MapContext.browsing,
                      mapController: _mapController,
                      initialCenter: _selectedPin,
                      initialZoom: 16.5,
                      showMyLocation: true,
                      showRecenterFab: false,
                      showCenterBlueDot: false,
                      onCameraMove: req.allowWebPinAdjustment
                          ? (center) {
                              _selectedPin = center;
                            }
                          : null,
                      onCameraIdle: req.allowWebPinAdjustment
                          ? (center) {
                              _selectedPin = center;
                              _reverseGeocode(center);
                            }
                          : null,
                    ),
                    IgnorePointer(
                      child: Icon(
                        Icons.location_on_rounded,
                        size: 38,
                        color: cs.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              _resolvedAddress,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            if (req.allowWebPinAdjustment) ...[
              const SizedBox(height: 2),
              Text(
                'Drag the map slightly if you need to fine-tune your pin.',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              key: const Key('accept_pin_request_btn'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 15),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: _submitting ? null : _accept,
              icon: _submitting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check_circle_outline_rounded),
              label: const Text(
                'Accept & Share My Location',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
              ),
            ),
            const SizedBox(height: 10),
            OutlinedButton(
              key: const Key('decline_pin_request_btn'),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              onPressed: _submitting ? null : _decline,
              child: const Text('Decline'),
            ),
          ],
        ),
      ),
    );
  }
}
