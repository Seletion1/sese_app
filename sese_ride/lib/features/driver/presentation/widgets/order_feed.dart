import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../../../core/services/remote_config_service.dart';
import '../../../trips/models/bid_models.dart';
import '../../../trips/models/trip_models.dart';
import '../../../trips/services/trip_service.dart';
import '../../services/driver_dispatch_service.dart';
import 'order_card.dart';
import 'order_empty_state.dart';
import 'order_pool_sheet.dart';

/// Vertical feed of incoming ride offers on the driver Home tab.
class OrderFeed extends StatefulWidget {
  final String driverId;
  final LatLng driverPosition;
  final String currencySymbol;
  final String streakTag;
  final DriverDispatchService streakService;
  final TripRepository? tripRepository;
  final bool isOnline;
  final String? activeVehicleCategory;

  const OrderFeed({
    super.key,
    required this.driverId,
    required this.driverPosition,
    required this.currencySymbol,
    this.streakTag = '',
    required this.streakService,
    this.tripRepository,
    required this.isOnline,
    this.activeVehicleCategory,
  });

  @override
  State<OrderFeed> createState() => OrderFeedState();
}

/// Exposed for widget tests (new-requests count, scroll-to-top).
class OrderFeedState extends State<OrderFeed> {
  late final ScrollController scrollController;
  int _unseenNew = 0;
  int _lastTripCount = 0;

  Stream<List<ActiveTrip>>? _marketplaceStream;

  @override
  void initState() {
    super.initState();
    scrollController = ScrollController();
    scrollController.addListener(_onScroll);
    if (widget.isOnline) {
      _marketplaceStream =
          widget.streakService.marketplaceStream(driverId: widget.driverId);
    }
  }

  @override
  void didUpdateWidget(covariant OrderFeed oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.isOnline) {
      _marketplaceStream = null;
    } else if (_marketplaceStream == null ||
        oldWidget.driverId != widget.driverId ||
        oldWidget.streakService != widget.streakService) {
      _marketplaceStream =
          widget.streakService.marketplaceStream(driverId: widget.driverId);
    }
  }

  void _onScroll() {
    if (!scrollController.hasClients) return;
    if (scrollController.position.pixels <= 40 && _unseenNew > 0) {
      setState(() => _unseenNew = 0);
    }
  }

  @override
  void dispose() {
    scrollController.removeListener(_onScroll);
    scrollController.dispose();
    super.dispose();
  }

  /// Scrolls the feed list to the top (pool badge tap target).
  void scrollToTop() {
    if (!scrollController.hasClients) return;
    scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  bool _matchesActiveVehicleCategory(ActiveTrip trip) {
    final driverCat = widget.activeVehicleCategory?.trim().toLowerCase();
    if (driverCat == null || driverCat.isEmpty) return false;
    final normDriverCat = ActiveTrip.normalizeVehicleKey(driverCat);
    final reqCat = trip.vehicleCategory.trim().toLowerCase();
    final reqTiers = trip.effectiveSelectedVehicleTypes;
    if (reqCat.isNotEmpty &&
        (reqCat == driverCat ||
            ActiveTrip.normalizeVehicleKey(reqCat) == normDriverCat)) {
      return true;
    }
    if (reqTiers.any((s) =>
        s == driverCat || ActiveTrip.normalizeVehicleKey(s) == normDriverCat)) {
      return true;
    }
    return false;
  }

  /// Merges the driver's exclusive sequential offer (Step 1, 2, or 3) with Public Order Pool listings.
  ///
  /// Sequential offers are pushed exclusively to this driver only and take top priority.
  /// If all three nearest drivers reject or time out, orders drop into the Public Order Pool
  /// and appear in [marketplace] filtered within the extended pool radius (up to 15 km).
  List<ActiveTrip> _mergedOffers(
    ActiveTrip? exclusivePing,
    List<ActiveTrip> marketplace,
  ) {
    final byId = <String, ActiveTrip>{};
    if (exclusivePing != null &&
        exclusivePing.customerId != widget.driverId &&
        exclusivePing.status != TripStatus.returnedToCustomer &&
        exclusivePing.status != TripStatus.expired) {
      byId[exclusivePing.tripId] = exclusivePing;
    }
    for (final t in marketplace) {
      if (t.customerId != widget.driverId &&
          t.status != TripStatus.returnedToCustomer &&
          t.status != TripStatus.expired &&
          _withinPoolRadius(t) &&
          _matchesActiveVehicleCategory(t) &&
          !OrderPoolSession.isDismissed(t.tripId, t)) {
        byId.putIfAbsent(t.tripId, () => t);
      }
    }
    return byId.values.toList();
  }

  /// True when the trip pickup is within the marketplace outer pool
  /// (up to 15km Hub-configured radius) of the driver, or when either side lacks coordinates.
  static const double poolRadiusKm = 15.0;

  /// Shared by the feed merge and the pool badge so both agree on the count.
  static bool withinPoolRadius(ActiveTrip trip, LatLng driverPosition) {
    final plat = trip.pickupLat;
    final plng = trip.pickupLng;
    final dlat = driverPosition.latitude;
    final dlng = driverPosition.longitude;
    if ((plat == 0 && plng == 0) || (dlat == 0 && dlng == 0)) return true;
    final radius = RemoteConfigService.orderPoolRadiusKm > 0
        ? RemoteConfigService.orderPoolRadiusKm
        : poolRadiusKm;
    return haversineKm(dlat, dlng, plat, plng) <= radius;
  }

  bool _withinPoolRadius(ActiveTrip trip) =>
      withinPoolRadius(trip, widget.driverPosition);

  static double haversineKm(
      double lat1, double lng1, double lat2, double lng2) {
    // Zero coordinates mean "unknown" — sort last / treat as infinitely
    // far rather than computing a meaningless distance from Null Island.
    if ((lat1 == 0 && lng1 == 0) || (lat2 == 0 && lng2 == 0)) {
      return double.infinity;
    }
    const r = 6371.0;
    const rad = 0.017453292519943295;
    final dLat = (lat2 - lat1) * rad;
    final dLng = (lng2 - lng1) * rad;
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1 * rad) *
            math.cos(lat2 * rad) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return 2 * r * math.asin(math.sqrt(a));
  }

  /// Tracks arrivals for the "Show new requests" pill. UI-affecting
  /// mutations go through `setState` (this runs in a post-frame callback —
  /// a bare mutation would never rebuild, so the pill would never appear).
  /// `setState` fires only on an actual change, so the post-frame re-run
  /// after each rebuild is a no-op and cannot loop.
  void _maybeMarkUnseen(int nextCount) {
    final last = _lastTripCount;
    if (nextCount == last) return;
    final atTop =
        !scrollController.hasClients || scrollController.position.pixels <= 40;
    if (nextCount > last && !atTop) {
      setState(() {
        _unseenNew += nextCount - last;
        _lastTripCount = nextCount;
      });
    } else if (nextCount < last && _unseenNew > 0) {
      setState(() {
        _unseenNew = 0;
        _lastTripCount = nextCount;
      });
    } else {
      _lastTripCount = nextCount;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.isOnline) {
      return const SizedBox.shrink();
    }
    final repo = widget.tripRepository ?? FirestoreTripRepository();
    return StreamBuilder<BidModel?>(
      stream: repo.activeDriverBidStream(widget.driverId),
      builder: (context, bidSnap) {
        final activeBid = bidSnap.data;
        return StreamBuilder<ActiveTrip?>(
          stream: widget.streakService.pingStream(widget.driverId),
          builder: (context, pingSnap) {
            return StreamBuilder<List<ActiveTrip>>(
              stream: _marketplaceStream,
              builder: (context, marketSnap) {
                final offers = _mergedOffers(
                  pingSnap.data,
                  marketSnap.data ?? const [],
                );
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) _maybeMarkUnseen(offers.length);
                });
                return AnimatedSwitcher(
                  duration: const Duration(milliseconds: 350),
                  switchInCurve: Curves.easeOut,
                  switchOutCurve: Curves.easeIn,
                  child: offers.isEmpty
                      ? const OrderEmptyState(key: ValueKey('empty_state'))
                      : _buildOfferList(offers, activeBid),
                );
              },
            );
          },
        );
      },
    );
  }

  /// Scrollable order-card list with the floating "Show new requests" pill.
  /// Keyed so [AnimatedSwitcher] can cross-fade it against the empty state.
  Widget _buildOfferList(List<ActiveTrip> offers, BidModel? activeBid) {
    return Stack(
      key: const ValueKey('offer_list'),
      children: [
        ListView.builder(
          key: const Key('order_feed_list'),
          controller: scrollController,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          itemCount: offers.length,
          itemBuilder: (context, i) => OrderCard(
            trip: offers[i],
            driverPosition: widget.driverPosition,
            currencySymbol: widget.currencySymbol,
            streakService: widget.streakService,
            activeDriverBid: activeBid,
            streakTag: widget.streakTag,
            tripRepository: widget.tripRepository,
          ),
        ),
        if (_unseenNew > 0)
          Positioned(
            top: 4,
            left: 0,
            right: 0,
            child: Center(
              child: Material(
                color: Colors.black,
                borderRadius: BorderRadius.circular(20),
                elevation: 4,
                child: InkWell(
                  key: const Key('show_new_requests_pill'),
                  borderRadius: BorderRadius.circular(20),
                  onTap: () {
                    scrollController.animateTo(
                      0,
                      duration: const Duration(milliseconds: 300),
                      curve: Curves.easeOut,
                    );
                    setState(() => _unseenNew = 0);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.arrow_upward,
                          size: 14,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _unseenNew == 1
                              ? 'Show new request'
                              : 'Show $_unseenNew new requests',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Floating marketplace count badge for the dashboard header area.
///
/// Streams the same pool the feed renders (geo-filtered identically, so the
/// count always agrees with the list below). Shows `Order Pool (X)` with a
/// pulse animation while orders are available, `Order Pool (0)` inactive
/// otherwise. Tapping scrolls the feed to the top via [onTap].
class PoolBadge extends StatefulWidget {
  final DriverDispatchService streakService;
  final LatLng driverPosition;
  final String? driverId;
  final VoidCallback? onTap;

  const PoolBadge({
    super.key,
    required this.streakService,
    required this.driverPosition,
    this.driverId,
    this.onTap,
  });

  @override
  State<PoolBadge> createState() => _PoolBadgeState();
}

class _PoolBadgeState extends State<PoolBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;

  late Stream<List<ActiveTrip>> _badgeStream;

  @override
  void initState() {
    super.initState();
    _badgeStream =
        widget.streakService.marketplaceStream(driverId: widget.driverId);
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant PoolBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.driverId != widget.driverId ||
        oldWidget.streakService != widget.streakService) {
      _badgeStream =
          widget.streakService.marketplaceStream(driverId: widget.driverId);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<ActiveTrip>>(
      stream: _badgeStream,
      builder: (context, snap) {
        final trips = snap.data ?? const <ActiveTrip>[];
        final count = trips
            .where((t) => widget.driverId == null || widget.driverId!.isEmpty || t.customerId != widget.driverId)
            .where((t) => OrderFeedState.withinPoolRadius(
                t, widget.driverPosition))
            .where((t) => !OrderPoolSession.isDismissed(t.tripId, t))
            .length;
        final active = count > 0;

        // Gold gradient pill matching the brand "Quick Order" reference design.
        final badge = GestureDetector(
          onTap: widget.onTap,
          child: Container(
            key: const Key('pool_badge'),
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: active
                    ? const [Color(0xFFE59400), Color(0xFFFFB800)]
                    : const [Color(0xFF8A5C00), Color(0xFFAD7500)],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(24),
              boxShadow: [
                BoxShadow(
                  // ignore: deprecated_member_use
                  color: const Color(0xFFFFB800).withOpacity(active ? 0.40 : 0.15),
                  blurRadius: 14,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.shopping_bag_rounded,
                  size: 20,
                  color: Color(0xFF1A1200),
                ),
                const SizedBox(width: 8),
                Text(
                  count > 0 ? 'Quick Order ($count)' : 'Quick Order',
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: Color(0xFF1A1200),
                    letterSpacing: 0.2,
                  ),
                ),
              ],
            ),
          ),
        );

        if (!active) return badge;
        // Pulse-scale while orders are in the pool.
        return AnimatedBuilder(
          animation: _pulse,
          builder: (context, child) => Transform.scale(
            scale: 1.0 + _pulse.value * 0.05,
            child: Opacity(
              opacity: 0.93 + _pulse.value * 0.07,
              child: child,
            ),
          ),
          child: badge,
        );
      },
    );
  }
}
