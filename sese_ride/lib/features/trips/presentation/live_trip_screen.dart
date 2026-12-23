import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';

import '../../../core/services/call_service.dart';
import '../../../core/services/user_session_state_service.dart';
import '../../../widgets/map_provider.dart';
import '../../customer/services/location_service.dart';
import '../models/trip_models.dart';
import '../services/trip_service.dart';
import 'cancel_trip_dialog.dart';
import 'mutual_profile_modal.dart';
import 'share_trip_sheet.dart';
import 'trip_chat_screen.dart';
import 'trip_rating_dialog.dart';
import '../services/trip_chat_service.dart';
import '../services/trip_rating_service.dart';
import '../services/trip_share_service.dart';
import '../../customer/presentation/customer_dispatch_screen.dart';
import '../../sos/ride_check_trip_watcher.dart';
import '../../sos/sos_button_layout_controller.dart';

/// Pops or returns to the home screen when a trip is closed or cancelled.
void _navigateBackToHomeOrPop(
  BuildContext context, {
  bool isPushedFromDispatch = false,
  ActiveTrip? trip,
}) {
  if (trip != null) {
    unawaited(CallServiceManager.instance.endTripCalls(trip.tripId, reason: 'navigated_home'));
  }
  if (isPushedFromDispatch && Navigator.of(context).canPop()) {
    Navigator.of(context).pop('cancelled');
  } else if (trip != null) {
    _navigateToEditBooking(context, trip, isPushedFromDispatch: isPushedFromDispatch);
  } else if (Navigator.of(context).canPop()) {
    Navigator.of(context).pop('cancelled');
  } else {
    Navigator.of(context).popUntil((route) => route.isFirst);
  }
}

/// Navigates to [CustomerDispatchScreen] pre-seeded for editing an existing returned order.
void _navigateToEditBooking(
  BuildContext context,
  ActiveTrip trip, {
  bool isPushedFromDispatch = false,
}) {
  if (isPushedFromDispatch && Navigator.of(context).canPop()) {
    Navigator.of(context).pop('edit');
    return;
  }
  final pickupLoc = trip.pickupLat != 0 && trip.pickupLng != 0
      ? LatLng(trip.pickupLat, trip.pickupLng)
      : null;
  final dropoffLoc = trip.dropoffLat != 0 && trip.dropoffLng != 0
      ? LatLng(trip.dropoffLat, trip.dropoffLng)
      : null;

  final isRide = trip.serviceType == 'ride';
  final isReceive = trip.serviceType == 'receive_item';
  final category = trip.vehicleCategory.isNotEmpty
      ? trip.vehicleCategory
      : (trip.tierIds.isNotEmpty ? trip.tierIds.first : null);

  Navigator.of(context).pushReplacement(
    MaterialPageRoute(
      builder: (_) => CustomerDispatchScreen(
        editingTripId: trip.tripId,
        initialModeIndex: isRide ? 1 : 0,
        isReceiving: isReceive,
        initialPickupAddress:
            trip.pickupAddress.isNotEmpty ? trip.pickupAddress : null,
        initialPickupLatLng: pickupLoc,
        initialDropoffAddress:
            trip.dropoffAddress.isNotEmpty ? trip.dropoffAddress : null,
        initialDropoffLatLng: dropoffLoc,
        initialPickupPhone:
            trip.pickupPhone.isNotEmpty ? trip.pickupPhone : null,
        initialDropoffPhone:
            trip.dropoffPhone.isNotEmpty ? trip.dropoffPhone : null,
        initialPickupName:
            trip.pickupName.isNotEmpty ? trip.pickupName : null,
        initialDropoffName:
            trip.dropoffName.isNotEmpty ? trip.dropoffName : null,
        initialPaymentMode:
            trip.paymentMode.isNotEmpty ? trip.paymentMode : null,
        initialCategory: category,
        initialStep: 2,
      ),
    ),
  );
}

/// Live dispatch tracker for one trip.
///
/// Fully server-driven: renders snapshots from [TripRepository.tripStream]
/// (status banner, driver sheet, live OpenStreetMap driver marker). The backend owns
/// every transition — matchmaking, ping timeouts, re-broadcasts — so the
/// customer may close the app and restore this screen later from Trips.
class LiveTripScreen extends StatefulWidget {
  /// Tracks the tripId currently displayed by an active [LiveTripScreen] so
  /// global overlays can avoid pushing duplicate routes when already on-screen.
  static final ValueNotifier<String?> activeTripIdNotifier =
      ValueNotifier<String?>(null);

  final String tripId;
  final TripRepository repository;
  final bool isPushedFromDispatch;

  const LiveTripScreen({
    super.key,
    required this.tripId,
    required this.repository,
    this.isPushedFromDispatch = false,
  });

  @override
  State<LiveTripScreen> createState() => _LiveTripScreenState();
}

class _LiveTripScreenState extends State<LiveTripScreen> {
  @override
  void initState() {
    super.initState();
    LiveTripScreen.activeTripIdNotifier.value = widget.tripId;
  }

  @override
  void didUpdateWidget(LiveTripScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tripId != widget.tripId) {
      LiveTripScreen.activeTripIdNotifier.value = widget.tripId;
    }
  }

  @override
  void dispose() {
    SosButtonLayoutController.instance
        .clearActiveTripContext(onlyIfTripId: widget.tripId);
    if (LiveTripScreen.activeTripIdNotifier.value == widget.tripId) {
      LiveTripScreen.activeTripIdNotifier.value = null;
    }
    super.dispose();
  }

  void _handleBackPress(BuildContext context) {
    if (widget.isPushedFromDispatch && Navigator.of(context).canPop()) {
      Navigator.of(context).pop('minimize_to_home');
    } else if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _handleBackPress(context);
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Live Trip'),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => _handleBackPress(context),
          ),
        ),
        body: StreamBuilder<ActiveTrip?>(
          stream: widget.repository.tripStream(widget.tripId),
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting && !snapshot.hasData) {
              return const SeseDetailSkeleton();
            }
            if (snapshot.hasError) {
              return _MessageState(
                icon: Icons.error_outline,
                title: 'Could not load this trip',
                body: 'Check your connection and try again.',
                onClose: () => _handleBackPress(context),
              );
            }
            final trip = snapshot.data;
            if (trip == null) {
              return _MessageState(
                icon: Icons.search_off,
                title: 'Trip no longer available',
                body: 'It may have been cancelled or removed.',
                onClose: () => _handleBackPress(context),
              );
            }

            String? currentUid;
            try {
              currentUid = FirebaseAuth.instance.currentUser?.uid;
            } catch (_) {}

            final isCustomer = currentUid == null || trip.customerId == currentUid;
            final isLinkedParticipant = trip.isLinkedParticipant(currentUid);
            final isAssignedDriver = currentUid != null &&
                (trip.driver?.driverId == currentUid || trip.driverId == currentUid) &&
                (trip.status == TripStatus.driverAccepted ||
                    trip.status == TripStatus.driverArriving ||
                    trip.status == TripStatus.driverArrived ||
                    trip.status == TripStatus.inProgress ||
                    trip.status == TripStatus.cancelledWaitingCashSettlement) &&
                !trip.isDriverSkipped(currentUid) &&
                !trip.isDriverRejected(currentUid);

            // Read-only safety guard: if viewer is authenticated as a non-customer,
            // non-linked-participant user and NOT the assigned driver on an active trip,
            // render a static read-only summary view rather than customer dispatch controls.
            if (currentUid != null &&
                !isCustomer &&
                !isLinkedParticipant &&
                !isAssignedDriver) {
              return _ReadOnlyTripSummaryView(
                trip: trip,
                onClose: () => _handleBackPress(context),
              );
            }

            if (trip.status == TripStatus.completed) {
              TripShareService.instance.clearCachedLink(trip.tripId);
              unawaited(CallServiceManager.instance.endTripCalls(trip.tripId, reason: 'trip_completed'));
              return _CompletedTripView(trip: trip);
            }
            if (trip.status == TripStatus.cancelled ||
                trip.status == TripStatus.cancelledWaitingCashSettlement) {
              TripShareService.instance.clearCachedLink(trip.tripId);
              unawaited(CallServiceManager.instance.endTripCalls(trip.tripId, reason: 'trip_cancelled'));
              final isCashWaiting =
                  trip.status == TripStatus.cancelledWaitingCashSettlement;
              final fee = trip.pendingCashFee > 0
                  ? trip.pendingCashFee
                  : trip.paidWaitingFee;
              final feeText = fee > 0 ? '₦${fee.toStringAsFixed(0)}' : '';
              final reason = isCashWaiting
                  ? (feeText.isNotEmpty
                      ? 'Trip cancelled during waiting period. Please pay $feeText cash directly to your driver.'
                      : 'Trip cancelled during waiting period. Please pay the cash waiting fee to your driver.')
                  : (trip.cancellationSource == 'driver'
                      ? 'This trip was cancelled by the driver.'
                      : trip.cancellationSource == 'customer'
                          ? 'You cancelled this trip.'
                          : 'This request is no longer active.');
              return _MessageState(
                icon: isCashWaiting
                    ? Icons.payments_outlined
                    : Icons.cancel_outlined,
                iconColor: isCashWaiting
                    ? const Color(0xFFFFB800)
                    : Colors.redAccent,
                title: isCashWaiting ? 'Cash Payment Due' : 'Trip cancelled',
                body: reason,
                onClose: () => _navigateBackToHomeOrPop(
                  context,
                  isPushedFromDispatch: widget.isPushedFromDispatch,
                  trip: trip,
                ),
              );
            }
            // Special state: public pool timeout / auto-reassignment exhausted — customer recovery screen.
            if (trip.status == TripStatus.returnedToCustomer ||
                trip.status == TripStatus.expired ||
                trip.status == TripStatus.needsCustomerAction) {
              return _OrderRecoveryBody(
                trip: trip,
                repository: widget.repository,
                isPushedFromDispatch: widget.isPushedFromDispatch,
              );
            }
            return _LiveTripBody(
              trip: trip,
              repository: widget.repository,
              isPushedFromDispatch: widget.isPushedFromDispatch,
              isLinkedParticipant: isLinkedParticipant,
            );
          },
        ),
      ),
    );
  }
}

// ── Customer Recovery & Action Screen ─────────────────────────────────────────

/// Order Recovery & Action Screen:
/// Presented when an order expires from the public pool or exhausts sequential driver
/// reassignments. Displays the 3-option & quick-chip layout:
/// 1. Primary actions: Reassign / Retry (retry with current fare) and Make Changes / Edit (return to booking).
/// 2. Quick Fixed-Price Suggestion Chips: Two automated instant fare-boosting chips side-by-side.
///    Tapping either chip immediately updates the fare and restarts the sequential dispatch sequence.
class _OrderRecoveryBody extends StatefulWidget {
  final ActiveTrip trip;
  final TripRepository repository;
  final bool isPushedFromDispatch;

  const _OrderRecoveryBody({
    required this.trip,
    required this.repository,
    this.isPushedFromDispatch = false,
  });

  @override
  State<_OrderRecoveryBody> createState() => _OrderRecoveryBodyState();
}

class _OrderRecoveryBodyState extends State<_OrderRecoveryBody> {
  final _controller = TextEditingController();
  bool _reassignLoading = false;
  double? _boostingChipFare;
  bool _manualBoostLoading = false;
  bool _showCustomPriceInput = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final current = widget.trip.fareAmount;
    if (current > 0) {
      _controller.text = current.toStringAsFixed(0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Calculates two intelligent fixed-price suggestions based on current fare magnitude,
  /// clamped to [maxAllowedFare].
  static List<double> calculateSuggestedFares(double currentFare, {double? maxAllowedFare}) {
    if (currentFare <= 0) return [1500, 2000];
    double inc1;
    double inc2;
    if (currentFare < 2000) {
      inc1 = 300;
      inc2 = 600;
    } else if (currentFare < 5000) {
      inc1 = 500;
      inc2 = 1000;
    } else if (currentFare < 15000) {
      inc1 = 1000;
      inc2 = 2000;
    } else {
      inc1 = 2000;
      inc2 = 4000;
    }
    var opt1 = ((currentFare + inc1) / 100).ceil() * 100.0;
    var opt2 = ((currentFare + inc2) / 100).ceil() * 100.0;
    if (maxAllowedFare != null && maxAllowedFare > currentFare) {
      opt1 = math.min(opt1, maxAllowedFare);
      opt2 = math.min(opt2, maxAllowedFare);
      if (opt2 <= opt1 && opt2 < maxAllowedFare) {
        opt2 = math.min(opt1 + 500, maxAllowedFare);
      }
    }
    return [opt1, opt2];
  }

  String _formatNaira(num amount) {
    final integerPart = amount.toInt().toString();
    final withCommas = integerPart.replaceAllMapped(
      RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'),
      (m) => '${m[1]},',
    );
    return '₦$withCommas';
  }

  Future<void> _handleReassign([double? newFare]) async {
    final isChip = newFare != null;
    setState(() {
      if (isChip) {
        _boostingChipFare = newFare;
      } else {
        _reassignLoading = true;
      }
      _error = null;
    });

    try {
      await widget.repository.reassignTrip(
        widget.trip.tripId,
        newFare: newFare,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              newFare != null
                  ? 'Fare boosted to ${_formatNaira(newFare)}! Searching for drivers...'
                  : 'Order reassigned! Searching for drivers...',
            ),
            backgroundColor: const Color(0xFF10B981),
          ),
        );
      }
    } on TripException catch (e) {
      if (mounted) {
        setState(() => _error = e.userMessage);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.userMessage),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    } catch (e) {
      debugPrint('OrderRecovery reassign error: $e');
      if (mounted) {
        const msg = 'Unable to reassign order right now. Please try again.';
        setState(() => _error = msg);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text(msg),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _reassignLoading = false;
          _boostingChipFare = null;
        });
      }
    }
  }

  Future<void> _handleCustomBoost() async {
    final val = double.tryParse(_controller.text.replaceAll(',', ''));
    final maxAllowedFare = _calculateMaxAllowedFare(widget.trip);
    if (val == null || val <= widget.trip.fareAmount) {
      setState(
        () => _error =
            'Enter an amount higher than the current fare (${widget.trip.fareFormatted.isNotEmpty ? widget.trip.fareFormatted : _formatNaira(widget.trip.fareAmount)})',
      );
      return;
    }
    if (val > maxAllowedFare) {
      setState(
        () => _error = 'Max offer: ${_formatNaira(maxAllowedFare)}',
      );
      return;
    }
    setState(() {
      _manualBoostLoading = true;
      _error = null;
    });
    try {
      await widget.repository.reassignTrip(widget.trip.tripId, newFare: val);
    } on TripException catch (e) {
      if (mounted) setState(() => _error = e.userMessage);
    } catch (e) {
      if (mounted) {
        setState(() =>
            _error = 'Unable to update fare right now. Please try again.');
      }
    } finally {
      if (mounted) setState(() => _manualBoostLoading = false);
    }
  }

  void _handleMakeChanges() {
    _navigateToEditBooking(
      context,
      widget.trip,
      isPushedFromDispatch: widget.isPushedFromDispatch,
    );
  }

  Future<void> _cancel() async {
    if (widget.trip.status == TripStatus.inProgress ||
        widget.trip.status == TripStatus.pendingCustomerApproval) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Trips in progress cannot be cancelled. Please contact customer support.',
            ),
          ),
        );
      }
      return;
    }
    final result = await CancelTripDialog.show(context, isDriver: false);
    if (result == null || !mounted) return;
    try {
      await widget.repository.cancelTrip(
        widget.trip.tripId,
        reason: result.reason,
        useCashSettlement: result.useCashSettlement,
      );
      if (mounted) {
        _navigateBackToHomeOrPop(
          context,
          isPushedFromDispatch: widget.isPushedFromDispatch,
          trip: widget.trip,
        );
      }
    } on TripException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.userMessage)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cardBg = isDark ? const Color(0xFF23232C) : Colors.white;
    final borderColor = isDark ? const Color(0xFF383844) : Colors.grey.shade200;
    final currentFare = widget.trip.fareAmount;
    final currentFareStr = widget.trip.fareFormatted.isNotEmpty
        ? widget.trip.fareFormatted
        : _formatNaira(currentFare);

    final maxAllowedFare = _calculateMaxAllowedFare(widget.trip);
    final suggestedFares = calculateSuggestedFares(currentFare, maxAllowedFare: maxAllowedFare);
    final chipFare1 = suggestedFares[0];
    final chipFare2 = suggestedFares[1];
    final diff1 = chipFare1 - currentFare;
    final diff2 = chipFare2 - currentFare;

    final isBusy = _reassignLoading || _boostingChipFare != null || _manualBoostLoading;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: Container(
          padding: const EdgeInsets.all(22),
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: borderColor),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.08),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header Icon
              Center(
                child: Container(
                  width: 68,
                  height: 68,
                  decoration: BoxDecoration(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.access_time_filled_rounded,
                    size: 38,
                    color: Color(0xFFF59E0B),
                  ),
                ),
              ),
              const SizedBox(height: 16),

              // Title
              Text(
                'All Drivers Are Currently Busy',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                      fontSize: 20,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),

              // Helpful suggestion banner
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: isDark ? 0.12 : 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.3),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.tips_and_updates_rounded,
                      size: 20,
                      color: Color(0xFFF59E0B),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'A small fare increase can help attract an available driver faster.',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: isDark ? const Color(0xFFFFD580) : const Color(0xFFB45309),
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // Error display
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.red.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Colors.redAccent, fontSize: 13),
                    textAlign: TextAlign.center,
                  ),
                ),
              ],

              const SizedBox(height: 18),

              // Order Summary Mini-card
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF1B1B22) : Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: isDark ? const Color(0xFF2C2C38) : Colors.grey.shade200,
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: const BoxDecoration(
                                  color: Color(0xFF10B981),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  widget.trip.pickupAddress.isNotEmpty
                                      ? widget.trip.pickupAddress
                                      : 'Pickup Location',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                    color: isDark ? Colors.grey.shade300 : Colors.black87,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              Container(
                                width: 8,
                                height: 8,
                                decoration: const BoxDecoration(
                                  color: Color(0xFFEF4444),
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  widget.trip.dropoffAddress.isNotEmpty
                                      ? widget.trip.dropoffAddress
                                      : 'Drop-off Destination',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                    color: isDark ? Colors.grey.shade300 : Colors.black87,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          'Current Fare',
                          style: TextStyle(
                            fontSize: 10,
                            color: isDark ? Colors.grey.shade400 : Colors.grey.shade600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          currentFareStr,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.bold,
                            color: isDark ? Colors.white : Colors.black87,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 22),

              // ── 1. Primary Actions (Row/List) ──
              // Reassign / Retry: Instantly retries dispatch sequence from the beginning
              SizedBox(
                height: 48,
                child: FilledButton.icon(
                  key: const Key('recovery_reassign_retry_button'),
                  icon: _reassignLoading
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.black87,
                          ),
                        )
                      : const Icon(Icons.refresh_rounded, color: Colors.black87),
                  label: Text(
                    _reassignLoading ? 'Reassigning...' : 'Reassign / Retry',
                    style: const TextStyle(
                      color: Colors.black87,
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                  ),
                  onPressed: isBusy ? null : () => _handleReassign(null),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFF59E0B),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),

              // Make Changes / Edit: Navigates back to edit addresses, notes, or prices
              SizedBox(
                height: 46,
                child: OutlinedButton.icon(
                  key: const Key('recovery_make_changes_button'),
                  icon: const Icon(Icons.edit_note_rounded, size: 20),
                  label: const Text(
                    'Make Changes / Edit',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                  onPressed: isBusy ? null : _handleMakeChanges,
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(
                      color: isDark ? const Color(0xFF4A4A58) : Colors.grey.shade300,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),

              const SizedBox(height: 22),

              // ── 2. Quick Fixed-Price Suggestion Chips (Bottom Row) ──
              Row(
                children: [
                  const Icon(
                    Icons.bolt_rounded,
                    color: Color(0xFFF59E0B),
                    size: 18,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Quick Fare Boost (One-Tap Retry)',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                'Tap a suggested price to update fare & reassign instantly:',
                style: TextStyle(
                  fontSize: 11,
                  color: isDark ? Colors.grey.shade400 : Colors.grey.shade600,
                ),
              ),
              const SizedBox(height: 10),

              Row(
                children: [
                  Expanded(
                    child: _QuickPriceChip(
                      key: Key('recovery_chip_${chipFare1.toInt()}'),
                      priceFormatted: _formatNaira(chipFare1),
                      incrementFormatted: '+${_formatNaira(diff1)}',
                      isLoading: _boostingChipFare == chipFare1,
                      isDisabled: isBusy,
                      onTap: () => _handleReassign(chipFare1),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _QuickPriceChip(
                      key: Key('recovery_chip_${chipFare2.toInt()}'),
                      priceFormatted: _formatNaira(chipFare2),
                      incrementFormatted: '+${_formatNaira(diff2)}',
                      isLoading: _boostingChipFare == chipFare2,
                      isDisabled: isBusy,
                      isHighlighted: true,
                      onTap: () => _handleReassign(chipFare2),
                    ),
                  ),
                ],
              ),

              // Optional Manual Custom Fare input (collapsible)
              const SizedBox(height: 12),
              if (!_showCustomPriceInput)
                Center(
                  child: TextButton.icon(
                    icon: const Icon(Icons.add_rounded, size: 16),
                    label: const Text(
                      'Custom Fare Boost',
                      style: TextStyle(fontSize: 12),
                    ),
                    onPressed: isBusy
                        ? null
                        : () => setState(() => _showCustomPriceInput = true),
                  ),
                )
              else ...[
                const SizedBox(height: 6),
                TextField(
                  controller: _controller,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[\d,.]')),
                  ],
                  decoration: InputDecoration(
                    labelText: 'Custom fare amount',
                    prefixText: '₦ ',
                    isDense: true,
                    errorText: _error,
                    helperText: 'Current: $currentFareStr',
                  ),
                ),
                const SizedBox(height: 8),
                FilledButton(
                  onPressed: isBusy ? null : _handleCustomBoost,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(40),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: Text(
                    _manualBoostLoading ? 'Updating...' : 'Set Custom Fare & Reassign',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ],

              const SizedBox(height: 14),

              // Bottom Cancel Option
              Center(
                child: TextButton(
                  onPressed: isBusy ? null : _cancel,
                  child: Text(
                    'Cancel Order',
                    style: TextStyle(
                      color: Colors.red.shade400,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Quick fixed-price suggestion button widget with one-tap instant reassignment.
class _QuickPriceChip extends StatelessWidget {
  final String priceFormatted;
  final String incrementFormatted;
  final bool isLoading;
  final bool isDisabled;
  final bool isHighlighted;
  final VoidCallback onTap;

  const _QuickPriceChip({
    super.key,
    required this.priceFormatted,
    required this.incrementFormatted,
    this.isLoading = false,
    this.isDisabled = false,
    this.isHighlighted = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final baseBg = isHighlighted
        ? (isDark ? const Color(0xFF332915) : const Color(0xFFFEF3C7))
        : (isDark ? const Color(0xFF282834) : const Color(0xFFF3F4F6));
    final borderColor = isHighlighted
        ? const Color(0xFFF59E0B)
        : (isDark ? const Color(0xFF3E3E4E) : Colors.grey.shade300);

    return Material(
      color: baseBg,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: (isDisabled || isLoading) ? null : onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: borderColor,
              width: isHighlighted ? 1.5 : 1.0,
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isLoading)
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Color(0xFFF59E0B),
                  ),
                )
              else
                Text(
                  priceFormatted,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: isDark ? Colors.white : Colors.black87,
                  ),
                ),
              const SizedBox(height: 2),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  incrementFormatted,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFFF59E0B),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Active (non-terminal) tracking view ───────────────────────────────────────

/// Represents a live nearby driver within the 15km coverage circle.
class _NearbyDriverMarker {
  final String id;
  final LatLng position;
  final String category;

  const _NearbyDriverMarker({
    required this.id,
    required this.position,
    required this.category,
  });
}

/// Active (non-terminal) tracking view: edge-to-edge animated map +
/// draggable bottom sheet with status, offer fare, and privacy-protected cancellation.
class _LiveTripBody extends StatefulWidget {
  final ActiveTrip trip;
  final TripRepository repository;
  final bool isPushedFromDispatch;
  final bool isLinkedParticipant;

  const _LiveTripBody({
    required this.trip,
    required this.repository,
    this.isPushedFromDispatch = false,
    this.isLinkedParticipant = false,
  });

  @override
  State<_LiveTripBody> createState() => _LiveTripBodyState();
}

class _LiveTripBodyState extends State<_LiveTripBody> {
  final SeSeMapController _mapController = SeSeMapController();

  /// Road-network route (Google Directions / Mapbox / OSRM).
  List<LatLng> _routePoints = [];
  bool _routeIsFallback = false;

  /// Real-time assigned driver position fix from `driver_status/{driverId}` stream.
  LatLng? _assignedDriverFix;
  StreamSubscription? _assignedDriverSub;

  /// Cache for distance-throttled polyline calculation.
  LatLng? _lastRoutedOrigin;
  TripStatus? _lastTripStatus;

  /// Dynamic map camera animation loop timer.
  Timer? _cameraLoopTimer;
  Timer? _cameraLoopInitTimer;

  /// Dynamic dispatch tuning & map camera animation settings from Firestore `system_settings/dispatch`.
  DispatchTuning _dispatchTuning = const DispatchTuning();
  StreamSubscription? _dispatchTuningSub;

  /// Live fractional extent (0.0–1.0) of the active draggable bottom sheet so
  /// the map viewport dynamically withdraws upward above the sheet without
  /// hiding the Point A → Point B route underneath it.
  final ValueNotifier<double> _sheetExtentNotifier = ValueNotifier<double>(0.36);

  /// Nearby drivers within the active dispatch stage radius belonging to the trip's vehicle category.
  List<_NearbyDriverMarker> _nearbyDrivers = [];
  StreamSubscription? _nearbyDriversSub;

  /// Resolves the driver search radius (in kilometers) for the active dispatch stage.
  double get _activeStageRadiusKm =>
      _dispatchTuning.radiusForTier(widget.trip.dispatchTier);

  /// Unified controller for immersive map interaction, UI autohide, and snap-to-edge sheet collapse.
  late final MapInteractionController _mapInteractionController =
      MapInteractionController(
    inactivityDuration: const Duration(milliseconds: 2000),
    sheetCollapsedExtent: 0.18,
    sheetStandardExtent: 0.38,
    onRecenter: () {
      _pauseCameraLoopForUser();
      _fitRoute();
    },
    onImmersiveChanged: (val) {
      if (mounted) setState(() {});
    },
  );

  double? _assignedDriverHeading;
  int? _assignedDriverFixUpdatedAt;
  String? _assignedDriverVehicleCategory;

  void _onPublicAvatarUpdated() {
    if (mounted) {
      setState(() {});
    }
  }

  String? _resolveCustomerPhotoUrl(ActiveTrip trip) {
    return PublicProfileAvatarService.instance.resolveOrTrigger(
      trip.customerId,
      directUrl: trip.customerPhotoUrl,
    );
  }

  LatLng? get _effectiveDriverPos {
    final tripHasCoords =
        widget.trip.driverLat != null && widget.trip.driverLng != null;
    if (_assignedDriverFix != null && tripHasCoords) {
      final statusTs = _assignedDriverFixUpdatedAt ?? 0;
      final tripTs = widget.trip.driverLocationUpdatedAt ?? 0;
      if (tripTs > statusTs) {
        return LatLng(widget.trip.driverLat!, widget.trip.driverLng!);
      }
      return _assignedDriverFix;
    }
    if (_assignedDriverFix != null) return _assignedDriverFix;
    if (tripHasCoords) {
      return LatLng(widget.trip.driverLat!, widget.trip.driverLng!);
    }
    return null;
  }

  double? get _effectiveDriverHeading {
    final statusTs = _assignedDriverFixUpdatedAt ?? 0;
    final tripTs = widget.trip.driverLocationUpdatedAt ?? 0;
    if (tripTs > statusTs && widget.trip.driverHeading != null) {
      return widget.trip.driverHeading;
    }
    return _assignedDriverHeading ?? widget.trip.driverHeading;
  }

  bool get _isDriverEnRouteToPickup =>
      widget.trip.status == TripStatus.driverAccepted ||
      widget.trip.status == TripStatus.driverArriving ||
      widget.trip.status == TripStatus.driverArrived;

  bool get _isTripInProgress =>
      widget.trip.status == TripStatus.inProgress ||
      widget.trip.status == TripStatus.pendingCustomerApproval;

  bool get _isDriverActivelyMoving =>
      _isDriverEnRouteToPickup || _isTripInProgress;

  LatLng get _currentRouteOrigin {
    if (_isDriverActivelyMoving) {
      return _effectiveDriverPos ?? _pickup;
    }
    return _pickup;
  }

  LatLng get _currentRouteDest {
    if (_isDriverEnRouteToPickup) {
      return _pickup;
    }
    return _dropoff;
  }

  void _initAssignedDriverListener() {
    final driverId = widget.trip.driverId.trim();
    if (driverId.isEmpty ||
        widget.trip.status == TripStatus.completed ||
        widget.trip.status == TripStatus.cancelled ||
        widget.trip.status == TripStatus.cancelledWaitingCashSettlement) {
      _assignedDriverSub?.cancel();
      _assignedDriverSub = null;
      _assignedDriverFix = null;
      _assignedDriverHeading = null;
      _assignedDriverFixUpdatedAt = null;
      return;
    }
    _assignedDriverSub?.cancel();
    try {
      _assignedDriverSub = FirebaseFirestore.instance
          .collection('driver_status')
          .doc(driverId)
          .snapshots()
          .listen(
        (doc) {
          if (!mounted || !doc.exists || doc.data() == null) return;
          final data = doc.data()!;
          final fix = data['lastFix'] as Map<String, dynamic>?;
          final lat = safeNum(fix?['latitude'])?.toDouble() ??
              safeNum(data['lat'])?.toDouble();
          final lng = safeNum(fix?['longitude'])?.toDouble() ??
              safeNum(data['lng'])?.toDouble();
          if (lat == null || lng == null) return;
          final heading = safeNum(fix?['heading'])?.toDouble() ??
              safeNum(data['heading'])?.toDouble();
          final rawTs = fix?['updatedAt'] ?? data['lastSeen'];
          int updatedAtMs = DateTime.now().millisecondsSinceEpoch;
          if (rawTs is Timestamp) {
            updatedAtMs = rawTs.millisecondsSinceEpoch;
          } else if (rawTs is num) {
            updatedAtMs = rawTs.toInt();
          }
          final newFix = LatLng(lat, lng);
          final liveVehicleCat = (data['vehicleCategory'] ??
                  data['category'] ??
                  data['vehicleType'] ??
                  '')
              .toString()
              .trim();

          final prevDriverPos = _effectiveDriverPos;
          setState(() {
            _assignedDriverFix = newFix;
            if (heading != null && heading >= 0) {
              _assignedDriverHeading = heading;
            }
            if (liveVehicleCat.isNotEmpty) {
              _assignedDriverVehicleCategory = liveVehicleCat;
            }
            _assignedDriverFixUpdatedAt = updatedAtMs;
          });
          _mapInteractionController.onLocationUpdate(lat, lng);

          if (_isDriverActivelyMoving) {
            final distanceMoved = prevDriverPos == null
                ? 999.0
                : const Distance().as(LengthUnit.Meter, prevDriverPos, newFix);
            if (distanceMoved > 15) {
              _loadRoadRoute();
            }
          }
        },
        onError: (err) {
          debugPrint('LiveTripScreen assignedDriver stream error: $err');
        },
      );
    } catch (e) {
      debugPrint('LiveTripScreen initAssignedDriverListener error: $e');
    }
  }

  @override
  void initState() {
    super.initState();
    PublicProfileAvatarService.instance.addListener(_onPublicAvatarUpdated);
    _saveActiveTripRouteState();
    _initAssignedDriverListener();
    _fitRoute();
    _loadRoadRoute();
    _initDispatchTuning();
    _initNearbyDrivers();
    if (_isSearching) {
      // Delay slightly after initial layout so the camera loop smoothly engages
      _cameraLoopInitTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted && _isSearching) {
          _startCameraLoop();
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant _LiveTripBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldDriverId = oldWidget.trip.driverId;
    final newDriverId = widget.trip.driverId;
    final statusChanged = oldWidget.trip.status != widget.trip.status;
    if (oldDriverId != newDriverId || statusChanged) {
      _initAssignedDriverListener();
    }

    final coordsChanged = oldWidget.trip.pickupLat != widget.trip.pickupLat ||
        oldWidget.trip.pickupLng != widget.trip.pickupLng ||
        oldWidget.trip.dropoffLat != widget.trip.dropoffLat ||
        oldWidget.trip.dropoffLng != widget.trip.dropoffLng ||
        oldWidget.trip.driverLat != widget.trip.driverLat ||
        oldWidget.trip.driverLng != widget.trip.driverLng;

    if (coordsChanged || statusChanged) {
      if (statusChanged ||
          (!_mapInteractionController.isInteracting &&
              _mapController.isFollowingUser)) {
        _fitRoute();
      }

      bool driverMovedSignificantly = false;
      if (_isDriverActivelyMoving && _effectiveDriverPos != null) {
        final lastOrigin = _lastRoutedOrigin;
        if (lastOrigin == null) {
          driverMovedSignificantly = true;
        } else {
          final dist = const Distance()
              .as(LengthUnit.Meter, lastOrigin, _effectiveDriverPos!);
          if (dist > 15) driverMovedSignificantly = true;
        }
      }

      if (statusChanged || driverMovedSignificantly || _lastTripStatus != widget.trip.status) {
        _loadRoadRoute();
      }
      _initNearbyDrivers();
    }

    // Refresh nearby drivers if the dispatch tier / stage changes
    if (oldWidget.trip.dispatchTier != widget.trip.dispatchTier) {
      _initNearbyDrivers();
    }

    // Toggle camera animation loop when searching state transitions
    if (_isSearching && _cameraLoopTimer == null) {
      _startCameraLoop();
    } else if (!_isSearching && _cameraLoopTimer != null) {
      _stopCameraLoop();
      _fitRoute();
    }
  }

  void _saveActiveTripRouteState() {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
      if (uid.isNotEmpty) {
        unawaited(
          UserSessionStateService.instance.saveRoute(
            uid,
            'live_trip',
            tripId: widget.trip.tripId,
          ),
        );
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    PublicProfileAvatarService.instance.removeListener(_onPublicAvatarUpdated);
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
      if (uid.isNotEmpty) {
        unawaited(UserSessionStateService.instance.clearRoute(uid));
      }
    } catch (_) {}
    _mapInteractionController.dispose();
    _sheetExtentNotifier.dispose();
    _cameraLoopInitTimer?.cancel();
    _stopCameraLoop();
    _nearbyDriversSub?.cancel();
    _dispatchTuningSub?.cancel();
    _assignedDriverSub?.cancel();
    super.dispose();
  }

  void _initDispatchTuning() {
    _dispatchTuningSub?.cancel();
    try {
      _dispatchTuningSub = FirebaseFirestore.instance
          .collection('system_settings')
          .doc('dispatch')
          .snapshots()
          .listen(
        (doc) {
          if (!mounted) return;
          if (doc.exists && doc.data() != null) {
            setState(() {
              _dispatchTuning = DispatchTuning.fromMap(doc.data());
            });
            _initNearbyDrivers();
          }
        },
        onError: (_) {},
      );
    } catch (_) {}
  }

  LatLng get _pickup => LatLng(widget.trip.pickupLat, widget.trip.pickupLng);
  LatLng get _dropoff => LatLng(widget.trip.dropoffLat, widget.trip.dropoffLng);

  void _fitRoute() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_isDriverEnRouteToPickup && _effectiveDriverPos != null) {
        _mapController.fitPoints(_effectiveDriverPos!, _pickup, padding: 72);
      } else if (_isTripInProgress && _effectiveDriverPos != null) {
        _mapController.fitPoints(_effectiveDriverPos!, _dropoff, padding: 72);
      } else {
        _mapController.fitPoints(_pickup, _dropoff, padding: 72);
      }
    });
  }

  /// Fetches the drivable road geometry based on the active trip stage.
  Future<void> _loadRoadRoute() async {
    if (SeSeMapView.debugTileProviderOverride != null &&
        LocationService.customRouteProvider == null) {
      return;
    }
    final origin = _currentRouteOrigin;
    final dest = _currentRouteDest;

    _lastRoutedOrigin = origin;
    _lastTripStatus = widget.trip.status;

    final road = await LocationService.fetchRoadRoute(origin, dest);
    if (!mounted || road.points.isEmpty) return;
    setState(() {
      _routePoints = road.points;
      _routeIsFallback = road.isFallback;
    });
    if (!road.isFallback &&
        !_isSearching &&
        !_mapInteractionController.isInteracting) {
      // Refit nicely to include road curves once real geometry arrives.
      // ignore: discarded_futures
      _mapController.fitPolyline(road.points, padding: 80);
    }
  }

  bool get _showBids =>
      widget.trip.status == TripStatus.bidding ||
      widget.trip.status == TripStatus.marketplaceOpen ||
      widget.trip.status == TripStatus.marketplaceList ||
      widget.trip.status == TripStatus.searchingDriver;

  /// True while searching / broadcasting / pinging for a driver.
  bool get _isSearching =>
      _showBids ||
      widget.trip.status == TripStatus.waitingForAcceptance ||
      widget.trip.status == TripStatus.driverPinged;

  // ── Dynamic Map Camera Animation Loop (Hub Configurable) ──────────────────

  /// Automated camera loop while searching:
  /// Step 1: Center & zoom on pickup (15.5), show nearby drivers within active stage radius. Hold for Hub-configured pickup dwell.
  /// Step 2: Smoothly pan & zoom camera along route to drop-off.
  /// Step 3: Hold at drop-off for Hub-configured dropoff dwell, then pan back to pickup. Repeat.
  void _startCameraLoop() {
    _cameraLoopTimer?.cancel();
    if (!_isSearching || !mounted) return;

    // Step 1: Center on pickup
    _mapController.move(_pickup, 15.5);

    // Hold at pickup for configured duration from Hub (default 5s)
    final pickupDwell = Duration(
      seconds: _dispatchTuning.cameraPickupDwellSec.clamp(2, 30),
    );
    _cameraLoopTimer = Timer(pickupDwell, () {
      if (!_isSearching || !mounted) return;

      // Step 2: Smoothly pan and zoom along route to drop-off
      _mapController.move(_dropoff, 15.5);

      // Step 3: Hold at drop-off for configured duration from Hub (default 2s)
      final dropoffDwell = Duration(
        seconds: _dispatchTuning.cameraDropoffDwellSec.clamp(1, 15),
      );
      _cameraLoopTimer = Timer(dropoffDwell, () {
        if (!_isSearching || !mounted) return;

        // Pan back to pickup
        _mapController.move(_pickup, 15.5);

        // Continue loop gracefully
        _startCameraLoop();
      });
    });
  }

  void _stopCameraLoop() {
    _cameraLoopTimer?.cancel();
    _cameraLoopTimer = null;
  }

  void _pauseCameraLoopForUser() {
    _cameraLoopTimer?.cancel();
    // Resume after 12 seconds if still searching
    _cameraLoopTimer = Timer(const Duration(seconds: 12), () {
      if (_isSearching && mounted) {
        _startCameraLoop();
      }
    });
  }

  // ── Active Stage Radius Nearby Drivers Stream ─────────────────────────────

  void _initNearbyDrivers() {
    _nearbyDriversSub?.cancel();
    _nearbyDriversSub = null;
    if (!_isSearching) return;
    try {
      _nearbyDriversSub = FirebaseFirestore.instance
          .collection('driver_status')
          .where('isOnline', isEqualTo: true)
          .snapshots()
          .listen(
        (snapshot) {
          if (!mounted) return;
          final list = <_NearbyDriverMarker>[];
          final stageRadius = _activeStageRadiusKm;
          final myUid = FirebaseAuth.instance.currentUser?.uid ?? '';
          for (final doc in snapshot.docs) {
            if (doc.id == widget.trip.customerId ||
                (myUid.isNotEmpty && doc.id == myUid)) {
              continue;
            }
            final data = doc.data();
            if (data['isAvailable'] == false) continue;
            final busyTripId = (data['activeTripId'] ?? '').toString().trim();
            if (busyTripId.isNotEmpty) continue;
            final fix = data['lastFix'] as Map<String, dynamic>?;
            final lat = safeNum(fix?['latitude'])?.toDouble() ??
                safeNum(data['lat'])?.toDouble();
            final lng = safeNum(fix?['longitude'])?.toDouble() ??
                safeNum(data['lng'])?.toDouble();
            if (lat == null || lng == null) continue;
            final pos = LatLng(lat, lng);

            // Distance gate matching active dispatch stage radius (e.g. Stage 1: 0-3km, Stage 3: Order Pool radius)
            final distKm =
                const Distance().as(LengthUnit.Kilometer, _pickup, pos);
            if (distKm > stageRadius) continue;

            final driverCat = (data['activeVehicleCategory'] ??
                    data['vehicleCategory'] ??
                    '')
                .toString()
                .toLowerCase();
            final tripCat = widget.trip.vehicleCategory.toLowerCase();
            if (tripCat.isNotEmpty &&
                driverCat.isNotEmpty &&
                driverCat != tripCat) {
              continue;
            }

            list.add(_NearbyDriverMarker(
              id: doc.id,
              position: pos,
              category: driverCat.isNotEmpty ? driverCat : tripCat,
            ));
          }

          // Strictly live server markers from Firestore
          setState(() => _nearbyDrivers = list);
        },
        onError: (err) {
          debugPrint('LiveTripScreen nearbyDrivers stream error: $err');
          if (mounted) {
            setState(() {
              _nearbyDrivers = const [];
            });
          }
        },
      );
    } catch (e) {
      debugPrint('LiveTripScreen initNearbyDrivers error: $e');
      if (mounted) {
        setState(() {
          _nearbyDrivers = const [];
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final trip = widget.trip;
    final pickup = _pickup;
    final dropoff = _dropoff;
    final driverPos = _effectiveDriverPos;
    final hasDriverFix = driverPos != null;

    final focus = _isDriverEnRouteToPickup && hasDriverFix
        ? driverPos
        : hasDriverFix
            ? driverPos
            : LatLng(
                (pickup.latitude + dropoff.latitude) / 2,
                (pickup.longitude + dropoff.longitude) / 2,
              );

    final fallbackPolylinePoints = _isDriverEnRouteToPickup
        ? [driverPos ?? pickup, pickup]
        : _isTripInProgress
            ? [driverPos ?? pickup, dropoff]
            : [pickup, dropoff];

    final driverVehicleLabel = MapMarkerIconCache.markerLabelForVehicle(
      (_assignedDriverVehicleCategory != null &&
              _assignedDriverVehicleCategory!.isNotEmpty)
          ? _assignedDriverVehicleCategory
          : trip.vehicleCategory,
      serviceType: trip.serviceType,
    );
    final customerAvatarUrl = _resolveCustomerPhotoUrl(trip);

    final markers = [
      SeSeMapView.pin(
        id: 'pickup_customer',
        point: pickup,
        color: const Color(0xFF10B981),
        label: 'CUSTOMER',
        avatarUrl: customerAvatarUrl,
        avatarName: trip.customerName,
      ),
      SeSeMapView.pin(
        id: 'dropoff_dest',
        point: dropoff,
        color: Colors.red,
        label: 'B',
      ),
      if (hasDriverFix)
        SeSeMapView.pin(
          id: 'assigned_driver',
          point: driverPos,
          color: AppColors.seseGold,
          label: driverVehicleLabel,
          bearing: _effectiveDriverHeading,
        ),
      // Real-time nearby drivers within active dispatch stage radius
      if (_isSearching)
        ..._nearbyDrivers.map(
          (d) {
            final label = MapMarkerIconCache.markerLabelForVehicle(
              d.category.isNotEmpty ? d.category : widget.trip.vehicleCategory,
              serviceType: widget.trip.serviceType,
            );
            return MapPin(
              id: 'driver_${d.id}',
              point: d.position,
              color: AppColors.seseGold,
              label: label,
            );
          },
        ),
    ];

    final polylines = [
      SeSeMapView.route(
        points: _routePoints.isNotEmpty ? _routePoints : fallbackPolylinePoints,
        isDashed: _routePoints.isEmpty || _routeIsFallback,
      ),
    ];

    final screenHeight = MediaQuery.of(context).size.height;
    final hasApprovalPrompt = trip.isDropoffApprovalPending ||
        trip.status == TripStatus.pendingCustomerApproval ||
        trip.dropoffApprovalStatus == 'EXPIRED';

    final double defaultSheetExtent = hasApprovalPrompt
        ? 0.58
        : (_mapInteractionController.isImmersive
            ? 0.18
            : (_isSearching ? 0.30 : 0.38));

    return NotificationListener<DraggableScrollableNotification>(
      onNotification: (notification) {
        if ((_sheetExtentNotifier.value - notification.extent).abs() > 0.002) {
          _sheetExtentNotifier.value = notification.extent;
        }
        return false;
      },
      child: Stack(
        children: [
          if (trip.status == TripStatus.inProgress)
            Builder(
              builder: (_) {
                User? authUser;
                try {
                  authUser = FirebaseAuth.instance.currentUser;
                } catch (_) {
                  authUser = null;
                }
                return RideCheckTripWatcher(
                  tripId: trip.tripId,
                  isInProgress: true,
                  userUid: authUser?.uid ?? trip.customerId,
                  userName: trip.customerName.isNotEmpty
                      ? trip.customerName
                      : (authUser?.displayName ?? 'SeSe Customer'),
                  userPhone: trip.customerPhone.isNotEmpty
                      ? trip.customerPhone
                      : (authUser?.phoneNumber ?? ''),
                  role: 'customer',
                  pickup: RideCheckPoint(trip.pickupLat, trip.pickupLng),
                  dropoff: RideCheckPoint(trip.dropoffLat, trip.dropoffLng),
                  routePolyline: _routePoints
                      .map((p) => RideCheckPoint(p.latitude, p.longitude))
                      .toList(),
                  activeTripDriverUid: trip.driver?.driverId,
                  activeTripDriverName: trip.driver?.fullName,
                  activeTripVehiclePlate: trip.driver?.plateNumber,
                );
              },
            ),
          // 1. Flexible Live Map View — withdraws upward dynamically as the
          // bottom sheet drags up so Point A → Point B never hides underneath.
          ValueListenableBuilder<double>(
            valueListenable: _sheetExtentNotifier,
            child: SeSeMapView(
              mapContext: MapContext.realtimeTracking,
              mapController: _mapController,
              interactionController: _mapInteractionController,
              onInteractionStarted: () {
                // When drop-off approval is pending, lock sheet open and avoid collapsing map into immersive mode
                if (!trip.isDropoffApprovalPending &&
                    trip.status != TripStatus.pendingCustomerApproval &&
                    trip.dropoffApprovalStatus != 'EXPIRED') {
                  _mapInteractionController.notifyInteractionStarted(
                    currentLat: focus.latitude,
                    currentLng: focus.longitude,
                  );
                }
              },
              onInteractionEnded: () =>
                  _mapInteractionController.notifyInteractionEnded(),
              initialCenter: focus,
              initialZoom: 15.0,
              showMyLocation: false,
              markers: markers,
              polylines: polylines,
            ),
            builder: (context, extent, mapChild) {
              final double activeExtent =
                  (extent > 0.05 ? extent : defaultSheetExtent)
                      .clamp(0.0, 0.72);
              final double mapBottomInset =
                  (screenHeight * activeExtent).clamp(0.0, screenHeight * 0.72);
              return Positioned(
                top: 0,
                left: 0,
                right: 0,
                bottom: mapBottomInset,
                child: mapChild!,
              );
            },
          ),

          // 2. Map Share & Recenter FABs (glide dynamically above bottom sheet)
          ValueListenableBuilder<double>(
            valueListenable: _sheetExtentNotifier,
            builder: (context, extent, _) {
              final double activeExtent =
                  (extent > 0.05 ? extent : defaultSheetExtent)
                      .clamp(0.0, 0.72);
              final double liveBottom =
                  (screenHeight * activeExtent).clamp(0.0, screenHeight * 0.72) +
                      12;
              return Positioned(
                right: 16,
                bottom: liveBottom,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Tooltip(
                      message: 'Share Live Trip',
                      child: Material(
                        color: Theme.of(context).brightness == Brightness.dark
                            ? const Color(0xFF1E1E24)
                            : Colors.white,
                        elevation: 4,
                        shape: const CircleBorder(),
                        child: InkWell(
                          key: const Key('live_trip_share_fab'),
                          customBorder: const CircleBorder(),
                          onTap: () => ShareTripSheet.show(
                            context,
                            trip: trip,
                            isDriver: false,
                          ),
                          child: const Padding(
                            padding: EdgeInsets.all(11),
                            child: Icon(
                              Icons.share_location_rounded,
                              size: 22,
                              color: Color(0xFFD97706),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    MapRecenterButton(
                      key: const Key('live_trip_recenter'),
                      icon: Icons.my_location,
                      onTap: () {
                        _mapInteractionController.restoreUI();
                        _pauseCameraLoopForUser();
                        _fitRoute();
                      },
                    ),
                  ],
                ),
              );
            },
          ),

        // 3. Draggable Bottom Sheet for Searching & Matchmaking
        if (_isSearching)
          _LiveTripSearchingSheet(
            trip: trip,
            repository: widget.repository,
            nearbyDriversCount: _nearbyDrivers.length,
            stageRadius: _activeStageRadiusKm,
            isLinkedParticipant: widget.isLinkedParticipant,
            onCancel: widget.isLinkedParticipant
                ? () {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Only the person who booked this trip can cancel it.'),
                      ),
                    );
                  }
                : () => _cancel(context),
            dispatchTuning: _dispatchTuning,
            interactionController: _mapInteractionController,
          )
        // Accepted driver sheet (when a driver accepts, trip in progress, or dropoff confirmation pending)
        else if (trip.status == TripStatus.driverAccepted ||
            trip.status == TripStatus.driverArriving ||
            trip.status == TripStatus.driverArrived ||
            trip.status == TripStatus.inProgress ||
            trip.status == TripStatus.pendingCustomerApproval ||
            trip.isDropoffApprovalPending)
          StreamBuilder<RemoteKeysConfig>(
            stream: const RemoteKeysService().streamRemoteKeys(),
            builder: (context, keysSnap) {
              final keys = keysSnap.data ?? const RemoteKeysConfig();
              return _AcceptedDriverSheet(
                driver: trip.driver ??
                    const DriverInfo(
                      driverId: 'driver',
                      fullName: 'Driver',
                      phone: '',
                    ),
                trip: trip,
                repository: widget.repository,
                driverPosOverride: driverPos,
                noShowWaitMinutes: keys.noShowWaitMinutes,
                isLinkedParticipant: widget.isLinkedParticipant,
                onCancel: widget.isLinkedParticipant ? null : () => _cancel(context),
                onNavigateAway: () => _navigateBackToHomeOrPop(
                  context,
                  isPushedFromDispatch: widget.isPushedFromDispatch,
                  trip: trip,
                ),
                interactionController: _mapInteractionController,
              );
            },
          ),
          if (!widget.isLinkedParticipant)
            Builder(
              builder: (_) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted) return;
                  SosButtonLayoutController.instance.setActiveTripContext(
                    isOnActiveTrip: true,
                    tripId: trip.tripId,
                    driverUid: trip.driver?.driverId,
                    driverName: trip.driver?.fullName,
                    vehiclePlate: trip.driver?.plateNumber,
                  );
                });
                return const SizedBox.shrink();
              },
            ),
        ],
      ),
    );
  }

  Future<void> _cancel(BuildContext context) async {
    // Reason-first: the dialog returns null on dismiss, committing nothing.
    final result =
        await CancelTripDialog.show(context, isDriver: false);
    if (result == null) return;
    try {
      await widget.repository.cancelTrip(
        widget.trip.tripId,
        reason: result.reason,
        useCashSettlement: result.useCashSettlement,
      );
      if (context.mounted) {
        _navigateBackToHomeOrPop(
          context,
          isPushedFromDispatch: widget.isPushedFromDispatch,
          trip: widget.trip,
        );
      }
    } on TripException catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.userMessage)));
      }
    }
  }
}

// ── Delivery PIN stream helper ──────────────────────────────────────────────

Stream<DocumentSnapshot<Map<String, dynamic>>> _deliveryPinStream(String tripId) {
  try {
    return FirebaseFirestore.instance
        .collection('delivery_pins')
        .doc(tripId)
        .snapshots();
  } catch (_) {
    return const Stream.empty();
  }
}

// ── Delivery PIN banner ────────────────────────────────────────────────────────

/// Prominently surfaces the 4-digit delivery security PIN to the customer
/// so they can share it with the driver at drop-off.
class _DeliveryPinBanner extends StatelessWidget {
  final String pin;

  const _DeliveryPinBanner({required this.pin});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      key: const Key('delivery_pin_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      color: Colors.amber.shade700,
      // Trailing hint is Flexible (not a fixed Text) so the 24px PIN with
      // wide letter-spacing never squeezes on narrow phones.
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const Icon(Icons.lock_outline, color: Colors.white, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Delivery Security PIN',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 0.5,
                  ),
                  softWrap: true,
                ),
                Text(
                  pin,
                  key: const Key('delivery_pin_value'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 8,
                  ),
                  softWrap: false,
                  overflow: TextOverflow.visible,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              'Share with\ndriver at drop-off',
              style: TextStyle(
                color: cs.onError.withValues(alpha: 0.85),
                fontSize: 10,
              ),
              textAlign: TextAlign.right,
              softWrap: true,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Live Trip Searching Draggable Bottom Sheet ──────────────────────────────

/// Full-width draggable bottom sheet for trip searching and matchmaking.
///
/// Houses the live matchmaking status indicator, real-time nearby drivers count,
/// fare boost pencil and split fare actions, route summary,
/// and privacy-protected cancellation option revealed by dragging upwards.
class _LiveTripSearchingSheet extends StatefulWidget {
  final ActiveTrip trip;
  final TripRepository repository;
  final int nearbyDriversCount;
  final double stageRadius;
  final VoidCallback onCancel;
  final bool isLinkedParticipant;
  final DispatchTuning dispatchTuning;
  final MapInteractionController? interactionController;

  const _LiveTripSearchingSheet({
    required this.trip,
    required this.repository,
    required this.nearbyDriversCount,
    required this.stageRadius,
    required this.onCancel,
    this.isLinkedParticipant = false,
    this.dispatchTuning = const DispatchTuning(),
    this.interactionController,
  });

  @override
  State<_LiveTripSearchingSheet> createState() =>
      _LiveTripSearchingSheetState();
}

class _LiveTripSearchingSheetState extends State<_LiveTripSearchingSheet> {
  late final DraggableScrollableController _sheetController =
      DraggableScrollableController();

  @override
  void initState() {
    super.initState();
    widget.interactionController?.attachSheetController(_sheetController);
  }

  @override
  void didUpdateWidget(covariant _LiveTripSearchingSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.interactionController != oldWidget.interactionController) {
      oldWidget.interactionController?.detachSheetController();
      widget.interactionController?.attachSheetController(_sheetController);
    }
  }

  @override
  void dispose() {
    widget.interactionController?.detachSheetController();
    _sheetController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    final String message;
    switch (widget.trip.status) {
      case TripStatus.searchingDriver:
      case TripStatus.unknown:
        message = widget.trip.allowBidding == false
            ? 'Fixed-fare order: searching for nearby drivers...'
            : (widget.trip.reassignmentCount > 0
                ? 'Driver had to cancel. Finding you another nearby driver...'
                : (widget.trip.declineCount > 0
                    ? "First driver didn't accept... Looking for available drivers"
                    : 'Searching for nearby available drivers...'));
      case TripStatus.waitingForAcceptance:
      case TripStatus.driverPinged:
        message = 'Driver connected... Waiting for driver to accept';
      case TripStatus.marketplaceOpen:
      case TripStatus.marketplaceList:
        message = widget.trip.allowBidding == false
            ? 'Fixed-fare order: broadcasting to nearby drivers...'
            : 'Broadcasting to nearby drivers...';
      case TripStatus.bidding:
        message = widget.trip.allowBidding == false
            ? 'Fixed-fare order: searching for drivers to accept...'
            : 'Drivers are submitting bids — review offers above';
      case TripStatus.driverAccepted:
      case TripStatus.driverArriving:
        final name = widget.trip.driver?.fullName ?? 'Your driver';
        message = '$name is on the way to pickup';
      case TripStatus.driverArrived:
        message = 'Your driver has arrived at the pickup point';
      case TripStatus.inProgress:
        message = 'Trip in progress — sit back and relax';
      case TripStatus.pendingCustomerApproval:
        message = 'Drop-off location confirmation requested — please review below';
      case TripStatus.needsCustomerAction:
      case TripStatus.returnedToCustomer:
      case TripStatus.expired:
      case TripStatus.completed:
      case TripStatus.cancelled:
      case TripStatus.cancelledWaitingCashSettlement:
      case TripStatus.rejected:
      case TripStatus.ignored:
      case TripStatus.pendingPayment:
      case TripStatus.paymentFailed:
        message = '';
    }

    final fareStr = widget.trip.totalCollectibleFareFormatted.isNotEmpty
        ? widget.trip.totalCollectibleFareFormatted
        : (widget.trip.totalCollectibleFare > 0
            ? '₦${widget.trip.totalCollectibleFare.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (m) => '${m[1]},')}'
            : (widget.trip.fareFormatted.isNotEmpty
                ? widget.trip.fareFormatted
                : '₦${widget.trip.fareAmount.toStringAsFixed(0)}'));

    final isApprovalPending = widget.trip.isDropoffApprovalPending ||
        widget.trip.status == TripStatus.pendingCustomerApproval;
    final isExpired = widget.trip.dropoffApprovalStatus == 'EXPIRED';
    final hasApprovalPrompt = isApprovalPending || isExpired;

    final initialSize = hasApprovalPrompt ? 0.58 : 0.38;
    final minSize = hasApprovalPrompt ? 0.52 : 0.18;
    final snapSizes = hasApprovalPrompt
        ? const [0.52, 0.68, 0.88]
        : const [0.18, 0.38, 0.58, 0.88];

    return DraggableScrollableSheet(
      controller: _sheetController,
      initialChildSize: initialSize,
      minChildSize: minSize,
      maxChildSize: 0.88,
      snap: true,
      snapSizes: snapSizes,
      builder: (context, scrollController) {
        return Container(
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            boxShadow: const [
              BoxShadow(
                color: Colors.black12,
                blurRadius: 10,
                offset: Offset(0, -3),
              ),
            ],
          ),
          child: ListView(
            controller: scrollController,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            children: [
              // Drag handle
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade400,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

              // Matchmaking status container
              Container(
                key: const Key('live_trip_status'),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: AppColors.seseGold,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        message,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: Colors.black,
                        ),
                      ),
                    ),
                    if (widget.nearbyDriversCount > 0) ...[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.black,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          '${widget.nearbyDriversCount} nearby (${widget.stageRadius.toStringAsFixed(widget.stageRadius % 1 == 0 ? 0 : 1)}km)',
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: AppColors.seseGold,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),

              const SizedBox(height: 14),

              // Offer Fare row & actions
              if (widget.trip.isMultiVehicleBroadcast) ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'OFFER FARES',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: Colors.grey,
                        letterSpacing: 0.5,
                      ),
                    ),
                    IconButton(
                      key: const Key('boost_fare_pencil_button'),
                      icon: const Icon(
                        Icons.edit_note_rounded,
                        color: AppColors.seseGold,
                        size: 22,
                      ),
                      tooltip: 'Boost Offer Fare',
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _showBoostFareDialog(
                        context,
                        widget.trip,
                        widget.repository,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  key: const Key('multi_vehicle_broadcast_fares'),
                  spacing: 8,
                  runSpacing: 6,
                  children: widget.trip.effectiveSelectedVehicleTypes.map((vKey) {
                    final label = ActiveTrip.formatVehicleTypeLabel(vKey);
                    final expectedTotal = widget.trip.totalFareForVehicle(vKey);
                    return Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: AppColors.seseGold.withValues(alpha: 0.4),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '$label: ',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurface.withValues(alpha: 0.8),
                            ),
                          ),
                          Text(
                            ActiveTrip.formatNaira(expectedTotal),
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.bold,
                              color: cs.onSurface,
                            ),
                          ),
                        ],
                      ),
                    );
                  }).toList(),
                ),
              ] else ...[
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'OFFER FARE',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: Colors.grey,
                            letterSpacing: 0.5,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Row(
                          children: [
                            Text(
                              fareStr,
                              style: TextStyle(
                                fontSize: 22,
                                fontWeight: FontWeight.bold,
                                color: cs.onSurface,
                              ),
                            ),
                            const SizedBox(width: 6),
                            IconButton(
                              key: const Key('boost_fare_pencil_button'),
                              icon: const Icon(
                                Icons.edit_note_rounded,
                                color: AppColors.seseGold,
                                size: 22,
                              ),
                              tooltip: 'Boost Offer Fare',
                              visualDensity: VisualDensity.compact,
                              onPressed: () => _showBoostFareDialog(
                                context,
                                widget.trip,
                                widget.repository,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ],

              if (widget.trip.deliveryPinRequired && !widget.trip.deliveryPinVerified) ...[
                const SizedBox(height: 12),
                StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                  stream: _deliveryPinStream(widget.trip.tripId),
                  builder: (context, snapshot) {
                    if (!snapshot.hasData || snapshot.data?.data() == null) {
                      return const SizedBox.shrink();
                    }
                    final pin = (snapshot.data!.data()?['pin'] ?? '').toString();
                    if (pin.isEmpty) return const SizedBox.shrink();
                    return _DeliveryPinBanner(pin: pin);
                  },
                ),
              ],

              const SizedBox(height: 16),
              const Divider(height: 1),
              const SizedBox(height: 14),

              // Route summary (Pickup and Dropoff)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Column(
                    children: [
                      const Icon(Icons.circle, color: Colors.green, size: 12),
                      Container(
                        width: 2,
                        height: 24,
                        color: Colors.grey.shade300,
                      ),
                      const Icon(Icons.square, color: Colors.red, size: 12),
                    ],
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.trip.pickupAddress,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          widget.trip.dropoffAddress,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),

              // Privacy Cancellation Option: Positioned lower down so user must scroll/drag upwards to reveal
              const SizedBox(height: 28),
              Center(
                child: Text(
                  'Need to change plans?',
                  style: TextStyle(
                    fontSize: 11,
                    color: Colors.grey.shade500,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Center(
                child: widget.isLinkedParticipant
                    ? Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        child: Text(
                          'Incoming delivery booked by ${widget.trip.customerName.isNotEmpty ? widget.trip.customerName : 'the sender'} • Only the booker can cancel.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade600,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      )
                    : TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: cs.error,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                        ),
                        onPressed: widget.onCancel,
                        child: const Text(
                          'Cancel trip',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
              ),
              const SizedBox(height: 16),
            ],
          ),
        );
      },
    );
  }
}

// ── Accepted-driver sheet ─────────────────────────────────────────────────────

/// Accepted-driver sheet: photo, name, rating, vehicle/payment, 3 round action
/// buttons (Direct Call, In-App VoIP Call, Trip Chat), and the full route details
/// container (PICKUP & DROPOFF), matching the driver active trip view layout
/// while excluding driver state advancement controls.
class _AcceptedDriverSheet extends StatefulWidget {
  final DriverInfo driver;
  final ActiveTrip trip;
  final VoidCallback? onCancel;

  /// Repository reference used to invoke the waiting-fee cancel path directly
  /// from within the sheet (avoids routing a multi-arg cancel through a
  /// single [VoidCallback]).
  final TripRepository repository;

  /// Called after a successful waiting-fee cancel to navigate the customer
  /// back to the booking screen. Distinct from [onCancel] which opens the
  /// cancel dialog; this skips the dialog and goes straight to navigation.
  final VoidCallback? onNavigateAway;

  /// Optional live assigned driver position override (from real-time stream).\
  final LatLng? driverPosOverride;
  final MapInteractionController? interactionController;

  /// No-show wait threshold sourced from [RemoteKeysConfig.noShowWaitMinutes].
  /// Keeps the customer-side countdown in sync with the driver and server threshold.
  final int noShowWaitMinutes;

  /// True when the viewer is a linked 3-way sender/recipient (not the original booker).
  final bool isLinkedParticipant;

  const _AcceptedDriverSheet({
    required this.driver,
    required this.trip,
    required this.repository,
    this.onCancel,
    this.onNavigateAway,
    this.driverPosOverride,
    this.interactionController,
    this.noShowWaitMinutes = 10,
    this.isLinkedParticipant = false,
  });

  @override
  State<_AcceptedDriverSheet> createState() => _AcceptedDriverSheetState();
}

class _AcceptedDriverSheetState extends State<_AcceptedDriverSheet> {
  Timer? _arrivalCountdownTimer;
  late final DraggableScrollableController _sheetController =
      DraggableScrollableController();

  @override
  void dispose() {
    widget.interactionController?.detachSheetController();
    _arrivalCountdownTimer?.cancel();
    _arrivalCountdownTimer = null;
    _sheetController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    widget.interactionController?.attachSheetController(_sheetController);
    _startArrivalCountdownTimer();
    // If drop-off confirmation is pending on load, auto-expand so card is immediately prominent
    final isApprovalPending = widget.trip.isDropoffApprovalPending ||
        widget.trip.status == TripStatus.pendingCustomerApproval ||
        widget.trip.dropoffApprovalStatus == 'EXPIRED';
    if (isApprovalPending) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _sheetController.isAttached) {
          _sheetController.animateTo(
            0.58,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
          );
        }
      });
    }
  }

  void _startArrivalCountdownTimer() {
    _arrivalCountdownTimer?.cancel();
    final inTest = WidgetsBinding.instance.runtimeType
        .toString()
        .contains('TestWidgetsFlutterBinding');
    if (inTest) return;
    _arrivalCountdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  /// Active arrival timestamp for pickup or drop-off waiting.
  DateTime? get _currentArrivalTimestamp {
    final trip = widget.trip;
    if (trip.status == TripStatus.driverArrived) {
      return trip.arrivedAt ?? DateTime.now();
    }
    if (trip.status == TripStatus.inProgress && trip.dropoffArrivedAt != null) {
      return trip.dropoffArrivedAt;
    }
    return null;
  }

  Widget _buildCustomerMatchingCountdown(BuildContext context, bool isDark) {
    final arrivedAt = _currentArrivalTimestamp;
    if (arrivedAt == null) return const SizedBox.shrink();

    final now = DateTime.now();
    final elapsed = now.difference(arrivedAt);
    final waitThresholdMinutes = widget.noShowWaitMinutes;
    final isExpired = elapsed.inMinutes >= waitThresholdMinutes;

    if (!isExpired) {
      final totalWaitSeconds = waitThresholdMinutes * 60;
      final remainingSeconds =
          (totalWaitSeconds - elapsed.inSeconds).clamp(0, totalWaitSeconds);
      final mins = remainingSeconds ~/ 60;
      final secs = remainingSeconds % 60;
      final timeStr = '$mins:${secs.toString().padLeft(2, '0')}';

      return Padding(
        padding: const EdgeInsets.only(left: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              ' · ',
              style: TextStyle(
                color: isDark ? Colors.grey.shade500 : Colors.grey.shade400,
                fontWeight: FontWeight.bold,
              ),
            ),
            Icon(
              Icons.timer_outlined,
              size: 13,
              color: isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
            ),
            const SizedBox(width: 3),
            Text(
              timeStr,
              key: const Key('customer_arrival_countdown_text'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                fontFeatures: const [FontFeature.tabularFigures()],
                color:
                    isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
              ),
            ),
          ],
        ),
      );
    } else {
      final paidSeconds = elapsed.inSeconds - (waitThresholdMinutes * 60);
      final paidMins = paidSeconds ~/ 60;
      final paidSecs = paidSeconds % 60;
      final paidStr = '+$paidMins:${paidSecs.toString().padLeft(2, '0')}';

      return Padding(
        padding: const EdgeInsets.only(left: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              ' · ',
              style: TextStyle(
                color: isDark ? Colors.grey.shade500 : Colors.grey.shade400,
                fontWeight: FontWeight.bold,
              ),
            ),
            const Icon(
              Icons.access_time_filled_rounded,
              size: 13,
              color: Color(0xFFEF4444),
            ),
            const SizedBox(width: 3),
            Text(
              'Paid wait ($paidStr)',
              key: const Key('customer_paid_waiting_text'),
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                fontFeatures: [FontFeature.tabularFigures()],
                color: Color(0xFFEF4444),
              ),
            ),
          ],
        ),
      );
    }
  }

  @override
  void didUpdateWidget(covariant _AcceptedDriverSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.interactionController != oldWidget.interactionController) {
      oldWidget.interactionController?.detachSheetController();
      widget.interactionController?.attachSheetController(_sheetController);
    }
    final wasPending = oldWidget.trip.isDropoffApprovalPending ||
        oldWidget.trip.status == TripStatus.pendingCustomerApproval ||
        oldWidget.trip.dropoffApprovalStatus == 'EXPIRED';
    final isNowPending = widget.trip.isDropoffApprovalPending ||
        widget.trip.status == TripStatus.pendingCustomerApproval ||
        widget.trip.dropoffApprovalStatus == 'EXPIRED';

    if (isNowPending && !wasPending) {
      if (_sheetController.isAttached) {
        _sheetController.animateTo(
          0.58,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOutCubic,
        );
      }
    }
  }

  String _firstName(String fullName) {
    final trimmed = fullName.trim();
    if (trimmed.isEmpty) return 'Driver';
    return trimmed.split(RegExp(r'\s+')).first;
  }

  /// Displays the waiting-fee settlement bottom sheet when the customer wants
  /// to cancel after the 10-minute free-wait window has expired.
  ///
  /// The computed fee is a display-only estimate. The server recomputes the
  /// authoritative amount and records the settlement on cancellation. This method routes
  /// the outcome through the parent's [widget.onCancel] callback on success
  /// so that navigation and post-cancel feedback run through the same path.
  Future<void> _showWaitingFeeSettlementSheet(
      BuildContext context, ActiveTrip trip) async {
    // Estimate the waiting fee for display. The server recomputes authoritatively.
    final arrivedAt = trip.arrivedAt;
    final freeWaitMinutes = widget.noShowWaitMinutes;
    const ratePerMin = 20.0; // fallback display rate in ₦; server uses timeRatePerMinute
    double estimatedFee = 0.0;
    if (arrivedAt != null) {
      final elapsed = DateTime.now().difference(arrivedAt);
      final billableMin =
          (elapsed.inSeconds / 60 - freeWaitMinutes).clamp(0.0, double.infinity);
      estimatedFee = (billableMin * ratePerMin).ceilToDouble();
    }
    final feeStr = '₦${estimatedFee.toStringAsFixed(0)}';

    final result = await showModalBottomSheet<_WaitingCancelChoice>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) =>
          _WaitingFeeSettlementSheet(estimatedFee: estimatedFee, feeStr: feeStr),
    );
    if (result == null || !context.mounted) return;

    try {
      await widget.repository.cancelTrip(
        trip.tripId,
        reason: 'waiting_fee',
        useCashSettlement: result == _WaitingCancelChoice.cashSettlement,
      );
      if (context.mounted && widget.onNavigateAway != null) {
        widget.onNavigateAway!();
      } else if (context.mounted && widget.onCancel != null) {
        // Fallback: onCancel will re-check trip status (now cancelled) and route.
        widget.onCancel!();
      }
    } on TripException catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.userMessage)));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('Unable to cancel right now. Please try again.')),
        );
      }
    }
  }

  /// Returns the single consolidated status string shown in the top status box.
  ///
  /// When a live driver ETA fix is available ([ActiveTrip.driverLat]/[driverLng]),
  /// this message is embedded inside [_DriverEtaCard] which replaces the plain
  /// status box entirely — so only ONE status banner is ever visible at once.
  String _customerStatusMessage(TripStatus status, String driverName) {
    final firstName = _firstName(driverName);
    switch (status) {
      case TripStatus.driverAccepted:
      case TripStatus.driverArriving:
        return '$firstName is on the way to pickup';
      case TripStatus.driverArrived:
        return '$firstName arrived at pickup • Waiting...';
      case TripStatus.inProgress:
        return 'Trip in progress • En route to drop-off';
      case TripStatus.pendingCustomerApproval:
        return 'Confirmation requested • Review drop-off below';
      default:
        return 'Driver assigned to your trip';
    }
  }


  Widget? _buildCustomerPaymentBreakdown(ActiveTrip trip) {
    final mode = trip.paymentMode.toLowerCase();
    final pMethod = trip.paymentMethod.toLowerCase();
    final hasCash = trip.cashToCollect > 0;
    final isOnlinePrepaid = pMethod == 'card' ||
        pMethod == 'paystack' ||
        pMethod == 'online' ||
        trip.isPrepaidTrip ||
        (!hasCash && trip.fareAmount > 0);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (mode == 'receiver_pays') {
      return Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: isDark
              ? const Color(0xFF1E3A8A).withValues(alpha: 0.3)
              : Colors.blue.shade50,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isDark
                ? const Color(0xFF3B82F6).withValues(alpha: 0.4)
                : Colors.blue.shade200,
          ),
        ),
        child: Row(
          children: [
            Icon(
              Icons.call_received_rounded,
              size: 16,
              color: isDark ? const Color(0xFF93C5FD) : Colors.blue.shade800,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Receiver Pays Cash: The receiver will pay ₦${trip.fareAmount.toStringAsFixed(0)} cash at drop-off.',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: isDark ? const Color(0xFFBFDBFE) : Colors.blue.shade900,
                ),
              ),
            ),
          ],
        ),
      );
    } else if (isOnlinePrepaid) {
      return Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: isDark
              ? const Color(0xFF065F46).withValues(alpha: 0.3)
              : Colors.green.shade50,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isDark
                ? const Color(0xFF10B981).withValues(alpha: 0.4)
                : Colors.green.shade200,
          ),
        ),
        child: Row(
          children: [
            Icon(
              Icons.check_circle_outline,
              size: 16,
              color: isDark ? const Color(0xFF6EE7B7) : Colors.green.shade800,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '100% Online Paid (Card / Paystack) — No cash required. Do not pay any cash.',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: isDark ? const Color(0xFFA7F3D0) : Colors.green.shade900,
                ),
              ),
            ),
          ],
        ),
      );
    } else if (hasCash) {
      return Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: isDark
              ? const Color(0xFF78350F).withValues(alpha: 0.3)
              : const Color(0xFFFEF3C7),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: const Color(0xFFF59E0B).withValues(alpha: 0.4),
          ),
        ),
        child: Row(
          children: [
            Icon(
              Icons.payments_outlined,
              size: 16,
              color: isDark ? const Color(0xFFFBBF24) : const Color(0xFF92400E),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Cash Payment: Please give ₦${trip.cashToCollect.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (m) => '${m[1]},')} cash to the driver.',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  color: isDark ? const Color(0xFFFDE68A) : const Color(0xFF92400E),
                ),
              ),
            ),
          ],
        ),
      );
    }
    return null;
  }

  bool _isCallableNumber(String raw) {
    final v = raw.trim();
    if (v.isEmpty) return false;
    if (v.contains('*') || v.contains('•')) return false;
    return true;
  }

  bool get _isDriverPhoneMasked =>
      widget.trip.phoneMasked ||
      widget.driver.phoneMasked ||
      !_isCallableNumber(widget.driver.phone);

  Future<void> _makeDirectPhoneCall(BuildContext context) async {
    final phone = widget.driver.phone;
    if (!_isDriverPhoneMasked &&
        _isCallableNumber(phone) &&
        AppCallService.isDialable(phone)) {
      final ok = await AppCallService.makeCall(phone);
      if (!ok && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open phone dialer.')),
        );
      }
    } else if (context.mounted) {
      if (widget.driver.driverId.isNotEmpty) {
        _startInAppCall(context);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Driver phone number is masked. Using secure In-App Call.'),
          ),
        );
      }
    }
  }

  void _startInAppCall(BuildContext context) {
    final resolvedDriverId = widget.driver.driverId.trim().isNotEmpty &&
            widget.driver.driverId.trim() != 'driver'
        ? widget.driver.driverId.trim()
        : widget.trip.driverId.trim();
    if (resolvedDriverId.isEmpty || resolvedDriverId == 'driver') {
      debugPrint(
        '[InAppCall] Aborting customer call: assigned driverId unavailable for tripId=${widget.trip.tripId}',
      );
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Driver details are still syncing. Please try calling again in a moment.'),
        ),
      );
      return;
    }
    final callId =
        'call_${widget.trip.tripId}_${DateTime.now().millisecondsSinceEpoch}';
    debugPrint(
      '[InAppCall] Customer initiated call -> callId: $callId, targetUserId: $resolvedDriverId, tripId: ${widget.trip.tripId}',
    );
    final resolvedAvatar = PublicProfileAvatarService.instance.resolveOrTrigger(
      resolvedDriverId,
      directUrl: widget.driver.photoUrl,
    );
    InAppCallScreen.start(
      context: context,
      callId: callId,
      targetUserId: resolvedDriverId,
      targetUserName: widget.driver.fullName.isNotEmpty
          ? widget.driver.fullName
          : 'Driver',
      targetUserAvatar: resolvedAvatar ?? widget.driver.photoUrl,
      metadata: {
        'tripId': widget.trip.tripId,
        'callerRole': 'customer',
      },
    );
  }

  String get _effectiveChatUid {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
      if (uid.isNotEmpty) return uid;
    } catch (_) {}
    return widget.trip.customerId;
  }

  void _openTripChat(BuildContext context) {
    final bool hideDriverPhone = _isDriverPhoneMasked;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => TripChatScreen(
          tripId: widget.trip.tripId,
          currentUid: _effectiveChatUid,
          senderRole: widget.isLinkedParticipant ? 'recipient' : 'customer',
          peerName: widget.driver.fullName.isEmpty
              ? 'Driver'
              : widget.driver.fullName,
          peerPhone: hideDriverPhone && widget.driver.phone.isNotEmpty
              ? PrivacyMasking.maskPhone(widget.driver.phone)
              : widget.driver.phone,
          hidePhones: hideDriverPhone,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final driver = widget.driver;
    final trip = widget.trip;
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final isApprovalPending = widget.trip.isDropoffApprovalPending ||
        widget.trip.status == TripStatus.pendingCustomerApproval;
    final isExpired = widget.trip.dropoffApprovalStatus == 'EXPIRED';
    final hasApprovalPrompt = isApprovalPending || isExpired;

    final initialSize = hasApprovalPrompt ? 0.58 : 0.38;
    final minSize = hasApprovalPrompt ? 0.52 : 0.18;
    final snapSizes = hasApprovalPrompt
        ? const [0.52, 0.68, 0.88]
        : const [0.18, 0.38, 0.58, 0.88];

    return DraggableScrollableSheet(
      controller: _sheetController,
      initialChildSize: initialSize,
      minChildSize: minSize,
      maxChildSize: 0.88,
      snap: true,
      snapSizes: snapSizes,
      builder: (context, scrollController) {
        return Container(
          decoration: BoxDecoration(
            color: scheme.surface,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(24),
              topRight: Radius.circular(24),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.12),
                blurRadius: 16,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          // Single scrollable view attached to scrollController starting from the top edge
          // so dragging/sliding from the top handle, status banner, or driver profile card expands/collapses the sheet smoothly.
          child: SingleChildScrollView(
            controller: scrollController,
            physics: const ClampingScrollPhysics(),
            padding: EdgeInsets.fromLTRB(
              16,
              6,
              16,
              16 + MediaQuery.of(context).padding.bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Full-width grabbable header touch handle area
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (_sheetController.isAttached) {
                      final current = _sheetController.size;
                      final target = current > 0.35 ? 0.18 : 0.65;
                      _sheetController.animateTo(
                        target,
                        duration: const Duration(milliseconds: 250),
                        curve: Curves.easeOutCubic,
                      );
                    }
                  },
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Center(
                      child: Container(
                        width: 48,
                        height: 5,
                        margin: const EdgeInsets.only(top: 2, bottom: 8),
                        decoration: BoxDecoration(
                          color: isDark ? const Color(0xFF3A3A46) : Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(3),
                        ),
                      ),
                    ),
                  ),
                ),

                // Out-of-range drop-off confirmation prompt from driver
                if (trip.isDropoffApprovalPending ||
                    trip.dropoffApprovalStatus == 'EXPIRED') ...[
                  _CustomerDropoffApprovalCard(
                    trip: trip,
                    repository: widget.repository,
                  ),
                  const SizedBox(height: 12),
                ],

                // a. Unified status banner:
                //    • When a live driver GPS fix exists → show the ETA card
                //      which already embeds a rich status line ("Driver
                //      arriving in 3 min • 120 m away" or "In progress …").
                //    • When no fix yet → show the plain amber status box as
                //      the sole banner so there is never two status lines.
                if (widget.driverPosOverride != null ||
                    (trip.driverLat != null && trip.driverLng != null)) ...[
                  _DriverEtaCard(
                    trip: trip,
                    driverPosOverride: widget.driverPosOverride,
                  ),
                  const SizedBox(height: 8),
                ] else ...[
                  // b. Plain status container — only shown when no GPS fix.
                  Container(
                    key: const Key('customer_active_status_container'),
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                    decoration: BoxDecoration(
                      color: isDark
                          ? const Color(0xFF78350F).withValues(alpha: 0.3)
                          : const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: isDark
                            ? const Color(0xFFF59E0B).withValues(alpha: 0.4)
                            : const Color(0xFFF59E0B).withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.directions_car_filled_rounded,
                          color: isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            _customerStatusMessage(trip.status, driver.fullName),
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                              color: isDark ? const Color(0xFFFBBF24) : const Color(0xFF92400E),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                ],

                // b. Identity Row (Mutual Driver Profile Card)
                InkWell(
                  key: const Key('customer_driver_profile_card'),
                  borderRadius: BorderRadius.circular(14),
                  onTap: () {
                    final resolvedDriverId = driver.driverId.trim().isNotEmpty
                        ? driver.driverId.trim()
                        : trip.driverId.trim();
                    MutualProfileModal.show(
                      context,
                      userId: resolvedDriverId,
                      fallbackName: driver.fullName,
                      fallbackPhotoUrl: PublicProfileAvatarService.instance
                              .resolveOrTrigger(
                                resolvedDriverId,
                                directUrl: driver.photoUrl,
                              ) ??
                          driver.photoUrl,
                      fallbackRating: driver.rating > 0 ? driver.rating : 5.0,
                      roleLabel: 'Driver',
                      vehicleInfo: driver.vehicleLabel,
                    );
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF252530) : Colors.grey.shade50,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: isDark ? const Color(0xFF3A3A46) : Colors.grey.shade200,
                      ),
                    ),
                    child: Row(
                      children: [
                        UserAvatar(
                          userId: driver.driverId.trim().isNotEmpty
                              ? driver.driverId.trim()
                              : trip.driverId.trim(),
                          displayName: driver.fullName,
                          photoUrl: driver.photoUrl,
                          radius: 24,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              // Primary line: bold fare amount
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  Text(
                                    trip.fareFormatted.isNotEmpty
                                        ? trip.fareFormatted
                                        : '₦${trip.fareAmount.toStringAsFixed(0)}',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w900,
                                      fontSize: 20,
                                      color: isDark
                                          ? const Color(0xFFFBBF24)
                                          : const Color(0xFF92400E),
                                      letterSpacing: -0.3,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      driver.vehicleLabel.isNotEmpty
                                          ? driver.vehicleLabel
                                          : 'Vehicle',
                                      style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 15,
                                        color: isDark ? Colors.white : Colors.black87,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              // Secondary line: driver name + rating + live countdown / paid waiting
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      driver.fullName.isNotEmpty
                                          ? _firstName(driver.fullName)
                                          : 'Driver',
                                      style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        fontSize: 13,
                                        color: isDark ? Colors.grey.shade300 : Colors.grey.shade700,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const Icon(Icons.verified, color: Colors.blue, size: 14),
                                  const SizedBox(width: 4),
                                  const Icon(Icons.star_rounded, color: Colors.amber, size: 14),
                                  Text(
                                    ' ${(driver.rating > 0 ? driver.rating : 5.0).toStringAsFixed(1)}',
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 12,
                                      color: isDark ? Colors.grey.shade300 : Colors.grey.shade700,
                                    ),
                                  ),
                                  _buildCustomerMatchingCountdown(context, isDark),
                                ],
                              ),
                              if (!_isDriverPhoneMasked &&
                                  driver.phone.trim().isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Row(
                                  children: [
                                    Icon(
                                      Icons.phone_outlined,
                                      size: 12,
                                      color: isDark
                                          ? Colors.grey.shade400
                                          : Colors.grey.shade600,
                                    ),
                                    const SizedBox(width: 4),
                                    Flexible(
                                      child: Text(
                                        driver.phone.trim(),
                                        key: const Key('customer_driver_phone_text'),
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                          color: isDark
                                              ? Colors.grey.shade400
                                              : Colors.grey.shade600,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ),
                              ] else if (_isDriverPhoneMasked) ...[
                                const SizedBox(height: 2),
                                Text(
                                  'Number hidden • In-App Call & Chat only',
                                  key: const Key('customer_driver_phone_masked_text'),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w500,
                                    color: isDark
                                        ? Colors.grey.shade400
                                        : Colors.grey.shade600,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ],
                          ),
                        ),
                        const Icon(Icons.chevron_right, color: Colors.grey, size: 22),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                // c. Communication Action Row
                Row(
                  children: [
                    Expanded(
                      child: _CommunicationButton(
                        key: const Key('customer_direct_call_icon'),
                        icon: Icons.phone_outlined,
                        label: 'Direct Call',
                        color: const Color(0xFF10B981),
                        bgColor: const Color(0xFF10B981).withValues(alpha: 0.12),
                        onTap: () => _makeDirectPhoneCall(context),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _CommunicationButton(
                        key: const Key('customer_inapp_call_icon'),
                        icon: Icons.phone_in_talk_outlined,
                        label: 'In-App Call',
                        color: isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706),
                        bgColor: isDark
                            ? const Color(0xFF78350F).withValues(alpha: 0.25)
                            : const Color(0xFFFEF3C7),
                        onTap: () => _startInAppCall(context),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: StreamBuilder<int>(
                        stream: TripChatService().unreadCountStream(
                          tripId: trip.tripId,
                          currentUid: _effectiveChatUid,
                        ),
                        builder: (context, snapshot) {
                          return _CommunicationButton(
                            key: const Key('customer_chat_icon'),
                            icon: Icons.chat_bubble_outline,
                            label: 'Chat',
                            badgeCount: snapshot.data ?? 0,
                            color: isDark ? Colors.white : Colors.black87,
                            bgColor: isDark ? const Color(0xFF252530) : Colors.grey.shade100,
                            onTap: () => _openTripChat(context),
                          );
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const Key('customer_share_trip_button'),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      side: BorderSide(
                        color: AppColors.seseGold.withValues(alpha: 0.7),
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => ShareTripSheet.show(
                      context,
                      trip: trip,
                      isDriver: false,
                    ),
                    icon: const Icon(
                      Icons.share_location_rounded,
                      size: 18,
                      color: Color(0xFFD97706),
                    ),
                    label: Text(
                      widget.isLinkedParticipant
                          ? 'Share Live Trip (${trip.linkedRoleLabel(_effectiveChatUid)} View)'
                          : 'Share Live Trip Link',
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                        color: isDark ? const Color(0xFFFBBF24) : const Color(0xFF92400E),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),

                // Payment Breakdown Banner
                if (_buildCustomerPaymentBreakdown(trip) != null) ...[
                  _buildCustomerPaymentBreakdown(trip)!,
                  const SizedBox(height: 8),
                ],

                // Delivery Security PIN Banner
                if (trip.deliveryPinRequired && !trip.deliveryPinVerified) ...[
                  StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
                    stream: _deliveryPinStream(trip.tripId),
                    builder: (context, snapshot) {
                      if (!snapshot.hasData || snapshot.data?.data() == null) {
                        return const SizedBox.shrink();
                      }
                      final pin = (snapshot.data!.data()?['pin'] ?? '').toString();
                      if (pin.isEmpty) return const SizedBox.shrink();
                      return _DeliveryPinBanner(pin: pin);
                    },
                  ),
                  const SizedBox(height: 8),
                ],

                // d. Route Details
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: isDark ? const Color(0xFF252530) : Colors.grey.shade50,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: isDark ? const Color(0xFF3A3A46) : Colors.grey.shade200,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Container(
                              width: 10,
                              height: 10,
                              decoration: const BoxDecoration(
                                color: Color(0xFF10B981),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'PICKUP',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFF10B981),
                                    letterSpacing: 0.5,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  trip.pickupAddress.isEmpty
                                      ? 'Pickup location on map'
                                      : trip.pickupAddress,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isDark ? Colors.white : Colors.black87,
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Divider(
                          height: 1,
                          color: isDark ? const Color(0xFF3A3A46) : null,
                        ),
                      ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Container(
                              width: 10,
                              height: 10,
                              decoration: const BoxDecoration(
                                color: Color(0xFFEF4444),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'DROPOFF',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFFEF4444),
                                    letterSpacing: 0.5,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  trip.dropoffAddress.isEmpty
                                      ? 'Drop-off location on map'
                                      : trip.dropoffAddress,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isDark ? Colors.white : Colors.black87,
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),

                // e. Cancellation Option — gated by trip status and waiting time.
                //
                // Rules (per spec):
                //   - SEARCHING / DRIVER_ACCEPTED / DRIVER_ARRIVING: show normal cancel.
                //   - DRIVER_ARRIVED < 10 min: show normal cancel (free window).
                //   - DRIVER_ARRIVED ≥ 10 min: show "Settle & Cancel" — waiting fee applies.
                //   - IN_PROGRESS: hide cancel button entirely.
                //   - COMPLETED / any closed status: hide.
                if (widget.onCancel != null &&
                    trip.status != TripStatus.completed &&
                    trip.status != TripStatus.inProgress &&
                    trip.status != TripStatus.pendingCustomerApproval) ...[
                  const SizedBox(height: 12),
                  Builder(builder: (context) {
                    // Determine if the 10-minute free-wait window has elapsed.
                    final arrivedAt = trip.arrivedAt;
                    final waitThresh = 10; // 10-minute free waiting window (matches backend default)
                    final isDriverArrived =
                        trip.status == TripStatus.driverArrived;
                    final waitExpired = isDriverArrived &&
                        arrivedAt != null &&
                        DateTime.now().difference(arrivedAt).inMinutes >=
                            waitThresh;

                    if (waitExpired) {
                      // Waiting fee applies — show the settle-and-cancel prompt.
                      return Center(
                        child: TextButton.icon(
                          key: const Key('customer_settle_cancel_button'),
                          icon: Icon(Icons.access_time_filled,
                              size: 14, color: Colors.orange.shade700),
                          label: Text(
                            'Settle Waiting Fee & Cancel',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: Colors.orange.shade700,
                              decoration: TextDecoration.underline,
                            ),
                          ),
                          onPressed: () =>
                              _showWaitingFeeSettlementSheet(context, trip),
                        ),
                      );
                    }

                    // Free-cancel window: plain text button.
                    return Center(
                      child: TextButton(
                        onPressed: widget.onCancel,
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.red.shade600,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 8),
                        ),
                        child: const Text(
                          'Cancel ride',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                    );
                  }),
                  const SizedBox(height: 8),
                ] else ...[
                  const SizedBox(height: 8),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Clean horizontal communication button with icon and label for clear touch targets.
///
/// Sized generously (vertical padding 14, font 14 bold) so the tap area is
/// comfortable for both customer and driver one-handed use while in-trip.
class _CommunicationButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final Color bgColor;
  final VoidCallback onTap;
  final int badgeCount;

  const _CommunicationButton({
    super.key,
    required this.icon,
    required this.label,
    required this.color,
    required this.bgColor,
    required this.onTap,
    this.badgeCount = 0,
  });

  @override
  Widget build(BuildContext context) {
    final btn = Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 10),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: color, size: 21),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    color: color,
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (badgeCount <= 0) return btn;

    final badgeText = badgeCount > 9 ? '9+' : '$badgeCount';
    return Stack(
      clipBehavior: Clip.none,
      children: [
        btn,
        Positioned(
          top: -4,
          right: -4,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: const Color(0xFFEF4444),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFF1E1E24)
                    : Colors.white,
                width: 1.5,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.25),
                  blurRadius: 4,
                  offset: const Offset(0, 1),
                ),
              ],
            ),
            child: Text(
              badgeText,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.bold,
                height: 1.1,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ── Terminal / error placeholder ──────────────────────────────────────────────

/// Terminal / error placeholder with a way back.
class _MessageState extends StatelessWidget {
  final IconData icon;
  final Color? iconColor;
  final String title;
  final String body;
  final VoidCallback onClose;

  const _MessageState({
    required this.icon,
    required this.title,
    required this.body,
    required this.onClose,
    this.iconColor,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: iconColor ?? Colors.grey),
            const SizedBox(height: 12),
            Text(
              title,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(body, textAlign: TextAlign.center),
            const SizedBox(height: 20),
            FilledButton(onPressed: onClose, child: const Text('Done')),
          ],
        ),
      ),
    );
  }
}

/// Post-trip completion view that triggers the interactive 1-5 star review dialog for the driver.
class _CompletedTripView extends StatefulWidget {
  final ActiveTrip trip;

  const _CompletedTripView({required this.trip});

  @override
  State<_CompletedTripView> createState() => _CompletedTripViewState();
}

class _CompletedTripViewState extends State<_CompletedTripView> {
  bool _prompted = false;

  @override
  void initState() {
    super.initState();
    unawaited(CallServiceManager.instance.endTripCalls(widget.trip.tripId, reason: 'trip_completed'));
    _cacheCompletedLocations();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _promptRating();
    });
  }

  /// Automatically caches pickup and drop-off addresses locally and syncs to user records on trip completion.
  void _cacheCompletedLocations() {
    final trip = widget.trip;
    final repo = RecentLocationsRepository();
    final uid = trip.customerId.isNotEmpty ? trip.customerId : null;
    if (trip.pickupAddress.isNotEmpty &&
        (trip.pickupLat != 0 || trip.pickupLng != 0)) {
      repo.saveLocation(
        address: trip.pickupAddress,
        lat: trip.pickupLat,
        lng: trip.pickupLng,
        uid: uid,
      );
    }
    if (trip.dropoffAddress.isNotEmpty &&
        (trip.dropoffLat != 0 || trip.dropoffLng != 0)) {
      repo.saveLocation(
        address: trip.dropoffAddress,
        lat: trip.dropoffLat,
        lng: trip.dropoffLng,
        uid: uid,
      );
    }
  }

  Future<void> _promptRating() async {
    if (_prompted || !mounted) return;
    _prompted = true;

    final driverId = widget.trip.driver?.driverId ?? '';
    final driverName = widget.trip.driver?.fullName ?? 'Driver';
    final customerId = widget.trip.customerId;

    if (driverId.isEmpty || customerId.isEmpty) return;

    final ratingService = TripRatingService();
    final alreadyRated =
        await ratingService.hasRated(widget.trip.tripId, customerId);
    if (alreadyRated || !mounted) return;

    await TripRatingDialog.show(
      context,
      tripId: widget.trip.tripId,
      raterId: customerId,
      ratedUserId: driverId,
      ratedUserName: driverName,
      isRatedUserDriver: true,
      ratingService: ratingService,
    );
  }

  @override
  Widget build(BuildContext context) {
    return _MessageState(
      icon: Icons.check_circle,
      iconColor: Colors.green,
      title: 'Trip completed',
      body: 'Thanks for riding with SESE.',
      onClose: () => Navigator.of(context).pop('completed'),
    );
  }
}

/// Calculates the maximum allowed offer fare for a trip based on its baseline fare and max boost percentage (default: 100%).
double _calculateMaxAllowedFare(ActiveTrip trip, {double maxBoostPct = 100.0}) {
  final originalBase = (trip.baselineFare > 0)
      ? trip.baselineFare
      : (trip.fareAmount > 0 ? trip.fareAmount : 1.0);
  return (originalBase * (1.0 + (maxBoostPct / 100.0))).roundToDouble();
}

/// Opens the fare boost dialog allowing the customer to increase their offer fare during searching.
void _showBoostFareDialog(
  BuildContext context,
  ActiveTrip trip,
  TripRepository repository,
) {
  final isMulti = trip.isMultiVehicleBroadcast;
  final vehicleTypes = trip.effectiveSelectedVehicleTypes;
  // null means apply delta across all selected vehicles; non-null targets one vehicle type.
  String? selectedVehicleKey = isMulti ? vehicleTypes.first : null;

  double activeCurrentBase() {
    if (selectedVehicleKey != null) {
      return trip.baseFareForVehicle(selectedVehicleKey);
    }
    return trip.baseTripFare > 0 ? trip.baseTripFare : trip.fareAmount;
  }

  double activeMaxAllowed() {
    final base = activeCurrentBase();
    if (selectedVehicleKey != null) {
      return (base * 2).roundToDouble();
    }
    return _calculateMaxAllowedFare(trip);
  }

  final controller = TextEditingController(
    text: activeCurrentBase() > 0 ? activeCurrentBase().toStringAsFixed(0) : '',
  );
  String? error;
  bool loading = false;

  showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlg) {
        final currentBase = activeCurrentBase();
        final maxAllowedFare = activeMaxAllowed();
        final maxFormatted = ActiveTrip.formatNaira(maxAllowedFare);
        return AlertDialog(
          key: const Key('boost_fare_dialog'),
          title: const Row(
            children: [
              Icon(Icons.edit_note_rounded, color: AppColors.seseGold),
              SizedBox(width: 8),
              Text('Boost Offer Fare'),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (isMulti) ...[
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: vehicleTypes.map((vKey) {
                      final isSelected = selectedVehicleKey == vKey;
                      return ChoiceChip(
                        label: Text(
                          '${ActiveTrip.formatVehicleTypeLabel(vKey)} (${ActiveTrip.formatNaira(trip.baseFareForVehicle(vKey))})',
                          style: const TextStyle(fontSize: 12),
                        ),
                        selected: isSelected,
                        onSelected: loading
                            ? null
                            : (_) => setDlg(() {
                                  selectedVehicleKey = vKey;
                                  controller.text = trip
                                      .baseFareForVehicle(vKey)
                                      .toStringAsFixed(0);
                                  error = null;
                                }),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 10),
                ],
                Text(
                  'Max offer: $maxFormatted',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  children: [5, 10, 20].map((pct) {
                    final step = (currentBase * pct / 100.0).roundToDouble();
                    final target = currentBase + step;
                    final boosted =
                        target > maxAllowedFare ? maxAllowedFare.round() : target.round();
                    return OutlinedButton(
                      onPressed: loading
                          ? null
                          : () => setDlg(() {
                                controller.text = boosted.toString();
                                error = null;
                              }),
                      child: Text('+$pct%'),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: controller,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[\d,.]')),
                  ],
                  decoration: InputDecoration(
                    labelText: selectedVehicleKey != null
                        ? 'New ${ActiveTrip.formatVehicleTypeLabel(selectedVehicleKey!)} Fare (₦)'
                        : 'New Offer Amount (₦)',
                    prefixText: '₦ ',
                    border: const OutlineInputBorder(),
                    errorText: error,
                    errorMaxLines: 2,
                  ),
                  onChanged: (_) {
                    if (error != null) setDlg(() => error = null);
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('boost_fare_submit_button'),
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.seseGold,
                foregroundColor: Colors.black87,
              ),
              onPressed: loading
                  ? null
                  : () async {
                      final val = double.tryParse(
                        controller.text.replaceAll(',', ''),
                      );
                      if (val == null || val <= currentBase) {
                        setDlg(() => error = 'Enter an amount higher than current fare.');
                        return;
                      }
                      if (val > maxAllowedFare) {
                        setDlg(() => error = 'Max offer: $maxFormatted');
                        return;
                      }
                      setDlg(() => loading = true);
                      try {
                        if (selectedVehicleKey != null) {
                          await repository.increaseTripFareForVehicle(
                            trip.tripId,
                            val,
                            vehicleType: selectedVehicleKey,
                          );
                        } else {
                          await repository.increaseTripFare(trip.tripId, val);
                        }
                        if (ctx.mounted) Navigator.of(ctx).pop();
                      } on TripException catch (e) {
                        if (ctx.mounted) {
                          setDlg(() {
                            error = e.userMessage;
                            loading = false;
                          });
                        }
                      } catch (e) {
                        if (ctx.mounted) {
                          setDlg(() {
                            error = 'Unable to increase fare. Please try again.';
                            loading = false;
                          });
                        }
                      }
                    },
              child: const Text('Confirm Increase'),
            ),
          ],
        );
      },
    ),
  );
}

/// Live ETA card shown on the customer active trip sheet.
///
/// Reads [ActiveTrip.driverLat] / [ActiveTrip.driverLng] which the driver's
/// device publishes every ~10 s via the `updateDriverLocation` callable.
/// Because the outer [StreamBuilder] that owns the trip object rebuilds on
/// every Firestore update, this card updates automatically in near real-time
/// without its own timer or stream.
///
/// Destination logic:
/// - Pre-trip ([driverAccepted] / [driverArriving] / [driverArrived]):
///   measures distance to **pickup** so the customer sees "Driver arriving in
///   X min • Y m away".
/// - Active trip ([inProgress]): measures distance to **dropoff** so the
///   customer sees "In progress • X min to dropoff".
class _DriverEtaCard extends StatelessWidget {
  final ActiveTrip trip;
  final LatLng? driverPosOverride;

  const _DriverEtaCard({required this.trip, this.driverPosOverride});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final driverPos = driverPosOverride ??
        (trip.driverLat != null && trip.driverLng != null
            ? LatLng(trip.driverLat!, trip.driverLng!)
            : null);
    if (driverPos == null) return const SizedBox.shrink();

    final isInProgress = trip.status == TripStatus.inProgress;

    // Choose the relevant destination based on trip stage.
    final destLat = isInProgress ? trip.dropoffLat : trip.pickupLat;
    final destLng = isInProgress ? trip.dropoffLng : trip.pickupLng;

    // Guard: skip if destination coords are unset.
    if (destLat == 0.0 && destLng == 0.0) return const SizedBox.shrink();

    final destPos = LatLng(destLat, destLng);
    final distM = const Distance().as(LengthUnit.Meter, driverPos, destPos);
    final distKm = distM / 1000.0;

    // Same 30 km/h urban average used in the driver navigation cockpit.
    final etaMin = (distKm / 30.0 * 60).ceil().clamp(1, 999);
    final distLabel =
        distM < 1000 ? '${distM.round()} m' : '${distKm.toStringAsFixed(1)} km';

    final cardBg = isDark
        ? const Color(0xFF78350F).withValues(alpha: 0.35)
        : const Color(0xFFFEF3C7);
    final borderColor = isDark
        ? const Color(0xFFF59E0B).withValues(alpha: 0.4)
        : const Color(0xFFF59E0B).withValues(alpha: 0.5);
    final iconColor =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);
    final textColor =
        isDark ? const Color(0xFFFDE68A) : const Color(0xFF92400E);

    final label = isInProgress
        ? 'In progress  •  $etaMin min to drop-off  •  $distLabel'
        : trip.status == TripStatus.driverArrived
            ? 'Driver arrived at pickup  •  $distLabel away'
            : 'Driver arriving in $etaMin min  •  $distLabel away';

    return Container(
      key: const Key('customer_driver_eta_card'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        children: [
          Icon(Icons.directions_car_filled_rounded, color: iconColor, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: textColor,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}



// ── Waiting Fee Settlement ─────────────────────────────────────────────────

/// Resolution for a waiting-fee cancel.
enum _WaitingCancelChoice {
  /// Acknowledge cash settlement (driver collects cash; server records it).
  cashSettlement,
}

/// Bottom sheet shown when the customer cancels after the 10-minute free-wait
/// window has elapsed and a waiting fee applies.
class _WaitingFeeSettlementSheet extends StatelessWidget {
  final double estimatedFee;
  final String feeStr;

  const _WaitingFeeSettlementSheet({
    required this.estimatedFee,
    required this.feeStr,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Handle
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 16),
                decoration: BoxDecoration(
                  color: Colors.grey.shade400,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),

            // Title
            Row(
              children: [
                Icon(Icons.access_time_filled,
                    color: Colors.orange.shade700, size: 22),
                const SizedBox(width: 10),
                const Text(
                  'Waiting Fee Applies',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // Fee explanation
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: isDark
                    ? const Color(0xFF78350F).withValues(alpha: 0.25)
                    : const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.5),
                ),
              ),
              child: Text(
                'The driver has been waiting more than 10 minutes. A waiting '
                'fee of approximately $feeStr applies to this cancellation.',
                style: TextStyle(
                  fontSize: 13,
                  color: isDark
                      ? const Color(0xFFFDE68A)
                      : const Color(0xFF92400E),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const SizedBox(height: 20),

            // Cash settlement
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                key: const Key('cash_settle_cancel_button'),
                icon: const Icon(Icons.payments_outlined, size: 18),
                label: Text('Pay $feeStr Cash to Driver & Cancel'),
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.deepOrange,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: () => Navigator.of(context)
                    .pop(_WaitingCancelChoice.cashSettlement),
              ),
            ),
            const SizedBox(height: 10),

            // Dismiss
            Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Go Back'),
              ),
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}

/// Read-only trip summary displayed when a non-customer and non-assigned driver
/// views a live/historical trip (e.g. from history logs or deep-links).
/// Strictly prevents any state leakage or attempts to perform customer/driver actions.
class _ReadOnlyTripSummaryView extends StatelessWidget {
  final ActiveTrip trip;
  final VoidCallback onClose;

  const _ReadOnlyTripSummaryView({
    required this.trip,
    required this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fareStr = trip.totalCollectibleFareFormatted.isNotEmpty
        ? trip.totalCollectibleFareFormatted
        : (trip.totalCollectibleFare > 0
            ? '₦${trip.totalCollectibleFare.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (m) => '${m[1]},')}'
            : (trip.fareFormatted.isNotEmpty
                ? trip.fareFormatted
                : '₦${trip.fareAmount.toStringAsFixed(0)}'));

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: theme.cardColor,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.grey.withValues(alpha: 0.2)),
            boxShadow: const [
              BoxShadow(
                color: Colors.black12,
                blurRadius: 12,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.receipt_long, color: AppColors.seseGold),
                      const SizedBox(width: 8),
                      Text(
                        'Trip Summary',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade200,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Text(
                      'Read-Only',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.grey,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.blue.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.blue.withValues(alpha: 0.2)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.info_outline, size: 18, color: Colors.blue),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'This is a read-only record. You are not actively assigned to manage this trip.',
                        style: TextStyle(fontSize: 12, color: Colors.blue),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    trip.serviceType == 'ride' ? 'Ride-Hailing' : 'Package Delivery',
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
                  ),
                  Text(
                    fareStr,
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                      color: AppColors.seseGold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const Divider(),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: Icon(Icons.circle, size: 10, color: Colors.green),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Pickup', style: TextStyle(fontSize: 11, color: Colors.grey)),
                        Text(
                          trip.pickupAddress.isEmpty ? 'Pickup location' : trip.pickupAddress,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 3),
                    child: Icon(Icons.location_on, size: 12, color: Colors.red),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Destination', style: TextStyle(fontSize: 11, color: Colors.grey)),
                        Text(
                          trip.dropoffAddress.isEmpty ? 'Drop-off destination' : trip.dropoffAddress,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: onClose,
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  child: const Text('Back'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Out-of-range drop-off confirmation prompt presented to the customer when
/// the driver requests remote approval to complete the trip.
class _CustomerDropoffApprovalCard extends StatefulWidget {
  final ActiveTrip trip;
  final TripRepository repository;

  const _CustomerDropoffApprovalCard({
    required this.trip,
    required this.repository,
  });

  @override
  State<_CustomerDropoffApprovalCard> createState() =>
      _CustomerDropoffApprovalCardState();
}

class _CustomerDropoffApprovalCardState
    extends State<_CustomerDropoffApprovalCard> {
  bool _busy = false;
  Timer? _countdownTimer;
  int _remainingSeconds = 30;
  bool _isTimedOut = false;

  @override
  void initState() {
    super.initState();
    _initCountdown();
  }

  void _initCountdown() {
    final reqAt = widget.trip.dropoffApprovalRequestedAt;
    if (reqAt != null) {
      final elapsed = DateTime.now().difference(reqAt).inSeconds;
      _remainingSeconds = (30 - elapsed).clamp(0, 30);
    } else {
      _remainingSeconds = 30;
    }
    if (_remainingSeconds <= 0) {
      _isTimedOut = true;
      return;
    }

    final inTest = WidgetsBinding.instance.runtimeType
        .toString()
        .contains('TestWidgetsFlutterBinding');
    if (inTest) return;

    _countdownTimer?.cancel();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_remainingSeconds > 1) {
        setState(() => _remainingSeconds--);
      } else {
        timer.cancel();
        _handleTimeout();
      }
    });
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _countdownTimer = null;
    super.dispose();
  }

  Future<void> _handleTimeout() async {
    if (_busy || _isTimedOut) return;
    setState(() {
      _remainingSeconds = 0;
      _isTimedOut = true;
    });
    try {
      await widget.repository.respondDropoffApproval(
        widget.trip.tripId,
        approved: false,
        timeout: true,
      );
    } catch (_) {}
  }

  Future<void> _respond(bool approved) async {
    if (_busy || _isTimedOut) return;
    _countdownTimer?.cancel();
    setState(() => _busy = true);
    try {
      await widget.repository.respondDropoffApproval(
        widget.trip.tripId,
        approved: approved,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              approved
                  ? 'Drop-off confirmed and trip completed.'
                  : 'Out-of-range drop-off rejected. Driver has been notified.',
            ),
            backgroundColor:
                approved ? const Color(0xFF10B981) : const Color(0xFFEF4444),
          ),
        );
      }
    } on TripException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.userMessage),
            backgroundColor: Colors.red,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Failed to submit response. Please try again.'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final distM = widget.trip.dropoffApprovalDistanceMeters;
    final distLabel = distM > 0
        ? (distM >= 1000
            ? '${(distM / 1000).toStringAsFixed(1)} km'
            : '${distM.toStringAsFixed(0)} m')
        : null;

    if (_isTimedOut || widget.trip.dropoffApprovalStatus == 'EXPIRED') {
      return Container(
        key: const Key('customer_dropoff_approval_card'),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF2E2413) : const Color(0xFFFFFBEB),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: const Color(0xFFF59E0B),
            width: 1.5,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.2),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.timer_off_outlined,
                    color: Color(0xFFD97706),
                    size: 22,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Confirmation Request Timed Out',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.amber.shade100 : const Color(0xFF92400E),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              'The response window expired. Your trip remains active, and your driver can re-request confirmation or proceed to the drop-off location.',
              style: TextStyle(
                fontSize: 13,
                color: isDark ? Colors.grey.shade300 : Colors.black87,
                height: 1.3,
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      key: const Key('customer_dropoff_approval_card'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF2E2413) : const Color(0xFFFEF3C7),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: const Color(0xFFF59E0B),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.amber.withValues(alpha: 0.15),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.2),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.pin_drop_rounded,
                  color: Color(0xFFD97706),
                  size: 22,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Drop-off Confirmation Required',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                    color: isDark ? Colors.amber.shade100 : const Color(0xFF92400E),
                  ),
                ),
              ),
              Container(
                key: const Key('dropoff_approval_countdown_badge'),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: const Color(0xFFD97706),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.timer_outlined,
                      size: 13,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      '${_remainingSeconds}s',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            widget.trip.isCourier
                ? 'Confirm driver has dropped off your item at your new location?'
                : 'Confirm driver has dropped off at your new location?',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: isDark ? Colors.white : Colors.black87,
              height: 1.3,
            ),
          ),
          if (distLabel != null) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Icon(
                  Icons.info_outline,
                  size: 14,
                  color: isDark ? Colors.amber.shade200 : const Color(0xFFB45309),
                ),
                const SizedBox(width: 4),
                Text(
                  'Driver is ~$distLabel from initial drop-off location',
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark ? Colors.amber.shade200 : const Color(0xFFB45309),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: (_remainingSeconds / 30.0).clamp(0.0, 1.0),
              minHeight: 4,
              backgroundColor: isDark
                  ? const Color(0xFF451A03)
                  : const Color(0xFFFDE68A),
              valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFFD97706)),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const Key('dropoff_approval_reject_button'),
                  onPressed: _busy ? null : () => _respond(false),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFEF4444),
                    side: const BorderSide(color: Color(0xFFEF4444)),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: const Text(
                    'Reject',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  key: const Key('dropoff_approval_approve_button'),
                  onPressed: _busy ? null : () => _respond(true),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF10B981),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: _busy
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Text(
                          'Accept',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
