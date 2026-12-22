import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:sese_core/sese_core.dart';

import '../../widgets/map_provider.dart';

/// Real-time Live SOS Tracking Map screen for Emergency Contacts, Parents,
/// and SeseHub Admins.
///
/// Streams `sos_alerts/{alertId}` in real time, rendering the moving sender
/// pin, breadcrumb trail polyline, speed, last-updated timestamp, active trip
/// driver/vehicle info, and 1-tap Call button.
class LiveSosTrackingScreen extends StatefulWidget {
  final String alertId;
  final String viewerUid;
  final bool canResolve;

  const LiveSosTrackingScreen({
    super.key,
    required this.alertId,
    required this.viewerUid,
    this.canResolve = false,
  });

  @override
  State<LiveSosTrackingScreen> createState() => _LiveSosTrackingScreenState();
}

class _LiveSosTrackingScreenState extends State<LiveSosTrackingScreen> {
  final SeSeMapController _mapCtrl = SeSeMapController();
  LatLng? _lastMovedTarget;

  String _formatUpdatedAgo(DateTime? dt) {
    if (dt == null) return 'Just now';
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 10) return 'Just now';
    if (diff.inSeconds < 60) return '${diff.inSeconds}s ago';
    return '${diff.inMinutes}m ago';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.red.shade800,
        foregroundColor: Colors.white,
        title: const Text('Live SOS Tracking'),
      ),
      body: StreamBuilder<SosAlert?>(
        stream: SosService.instance.streamSosAlertById(widget.alertId),
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting && !snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final alert = snap.data;
          if (alert == null) {
            return const Center(
              child: Text('SOS alert not found or access denied.'),
            );
          }

          final loc = alert.currentLocation;
          final target = loc != null
              ? LatLng(loc.lat, loc.lng)
              : const LatLng(6.5244, 3.3792); // Lagos fallback

          final trailPts = alert.locationTrail
              .map((p) => LatLng(p.lat, p.lng))
              .toList();

          if (loc != null &&
              (_lastMovedTarget == null ||
                  _lastMovedTarget!.latitude != target.latitude ||
                  _lastMovedTarget!.longitude != target.longitude)) {
            _lastMovedTarget = target;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) _mapCtrl.followTo(target);
            });
          }

          final speedKmh = loc != null ? (loc.speed * 3.6).clamp(0, 200) : 0.0;
          final showResolve = widget.canResolve ||
              alert.triggeredByUid == widget.viewerUid;

          return Column(
            children: [
              // ── Status Banner ───────────────────────────────────────────
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                color: alert.isActive
                    ? Colors.red.shade700
                    : Colors.green.shade700,
                child: Row(
                  children: [
                    Icon(
                      alert.isActive
                          ? Icons.warning_amber_rounded
                          : Icons.check_circle,
                      color: Colors.white,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        alert.isActive
                            ? 'ACTIVE SOS — ${alert.triggeredByName} (${alert.isMinor ? "Minor" : alert.triggeredByRole})'
                            : 'RESOLVED — ${alert.triggeredByName} is marked safe',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // ── Live Map (Unified Google Maps & Mapbox Provider Parity) ──
              Expanded(
                child: SeSeMapView(
                  mapContext: MapContext.realtimeTracking,
                  mapController: _mapCtrl,
                  initialCenter: target,
                  initialZoom: 16.0,
                  showMyLocation: false,
                  showRecenterFab: false,
                  userLocation: loc != null ? target : null,
                  markers: [
                    if (loc != null)
                      SeSeMapView.pin(
                        id: 'sos_sender',
                        point: target,
                        color: Colors.red,
                        label: alert.triggeredByName,
                        avatarName: alert.triggeredByName,
                      ),
                  ],
                  polylines: [
                    if (trailPts.length >= 2)
                      SeSeMapView.route(
                        id: 'sos_trail',
                        points: trailPts,
                        color: Colors.red,
                        width: 5,
                      ),
                  ],
                ),
              ),

              // ── Telemetry, Audio Recording, Trip Info & 1-Tap Actions ───
              SafeArea(
                top: false,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(context).size.height * 0.46,
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: _statChip(
                                Icons.speed,
                                '${speedKmh.toStringAsFixed(0)} km/h',
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: _statChip(
                                Icons.access_time,
                                _formatUpdatedAgo(loc?.updatedAt),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: _statChip(
                                Icons.timeline,
                                '${alert.locationTrail.length} pts',
                              ),
                            ),
                          ],
                        ),
                        if (alert.deviceTelemetry != null) ...[
                          const SizedBox(height: 8),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: SosTelemetryBadge(
                              telemetry: alert.deviceTelemetry,
                            ),
                          ),
                        ],
                        const SizedBox(height: 10),
                        SosAudioPlayerSection(
                          alert: alert,
                          mutePlayback:
                              alert.triggeredByUid == widget.viewerUid,
                        ),
                        if (alert.activeTripId != null) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Colors.orange.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              'Active Trip #${alert.activeTripId}'
                              '${alert.activeTripDriverName != null ? " • Driver: ${alert.activeTripDriverName}" : ""}'
                              '${alert.activeTripVehiclePlate != null ? " • Plate: ${alert.activeTripVehiclePlate}" : ""}',
                              style: const TextStyle(
                                  fontSize: 12.5, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: Colors.green.shade700,
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 14),
                                ),
                                onPressed: alert.triggeredByPhone.isEmpty
                                    ? null
                                    : () async {
                                        final uri = Uri(
                                          scheme: 'tel',
                                          path: alert.triggeredByPhone,
                                        );
                                        if (await canLaunchUrl(uri)) {
                                          await launchUrl(uri);
                                        }
                                      },
                                icon: const Icon(Icons.call),
                                label: Text('Call ${alert.triggeredByName}'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            IconButton.filledTonal(
                              tooltip: 'Share Tracking Link',
                              onPressed: () {
                                SharePlus.instance.share(
                                  ShareParams(
                                    text:
                                        'EMERGENCY SOS: Track ${alert.triggeredByName} live: ${alert.shareTrackingUrl}',
                                  ),
                                );
                              },
                              icon: const Icon(Icons.share),
                            ),
                          ],
                        ),
                        if (alert.isActive && showResolve) ...[
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            onPressed: () async {
                              await SosService.instance.resolveSos(
                                alertId: alert.alertId,
                                resolvedByUid: widget.viewerUid,
                              );
                            },
                            icon: const Icon(Icons.check_circle_outline),
                            label: const Text('Mark SOS Resolved'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _statChip(IconData icon, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 16),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }
}
