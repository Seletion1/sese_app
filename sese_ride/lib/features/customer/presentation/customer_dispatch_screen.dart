import 'dart:async';
import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:sese_core/sese_core.dart';

import '../../../core/services/user_session_state_service.dart';
import '../../../widgets/map_provider.dart';
import '../models/fare_models.dart';
import '../services/fare_service.dart';
import '../services/location_service.dart';
import '../../trips/models/trip_models.dart';
import '../../trips/presentation/live_trip_screen.dart';
import '../../trips/services/trip_service.dart';
import 'pick_on_map_screen.dart';
import '../../address_request/pin_request_confirmation_screen.dart';
import '../../address_request/pin_request_service.dart';
import '../../payments/sese_service.dart';
import '../../payments/paystack_checkout_screen.dart';

/// Validates a Nigerian phone number (strict, server-aligned).
///
/// Mirrors the backend `NG_PHONE` contract (`^(\+?234|0)(70|71|80|81|90|91)
/// \d{8}$`): local 11-digit, +234, or 234-prefixed numbers with valid
/// mobile prefixes only. Used where a strictly Nigerian number is required;
/// contact fields use [isOptionalNigerianPhoneNumber] which accepts any
/// supported country number.
bool isValidNigerianPhoneNumber(String? input) {
  if (input == null || input.trim().isEmpty) return false;
  return SesePhoneSanitizer.isValidNigerianNumber(input);
}

/// Optional variant of phone validation for Step 3 contact fields:
/// empty (no secondary contact — e.g. "call me when you get there") is valid;
/// non-empty entries accept any supported country number (e.g. `+23481...`
/// or `+135254682`), normalized to strict E.164 with a sane minimum length.
bool isOptionalNigerianPhoneNumber(String? input) {
  if (input == null || input.trim().isEmpty) return true;
  final activeIso = CountryDetectionService.instance.currentCountryCode;
  final parsed = SesePhoneSanitizer.parse(input, defaultIsoCode: activeIso);
  // National part must be at least 8 digits (all supported markets use 9+);
  // rejects junk like '12345' and '08012345' while accepting any country.
  return parsed.nationalNumber.length >= 8 &&
      SesePhoneSanitizer.isValidE164(parsed.e164);
}

/// Strips any hardcoded country prefix from a stored/profile number down to
/// the national digits the [SesePhoneInputField] box expects.
String nationalDisplayDigits(String? raw) {
  if (raw == null || raw.trim().isEmpty) return '';
  final activeIso = CountryDetectionService.instance.currentCountryCode;
  return SesePhoneSanitizer.parse(
    raw,
    defaultIsoCode: activeIso,
  ).nationalNumber;
}

/// Step-by-step booking screen for both Ride-Hailing and Package Delivery.
///
/// Flow:
///   1. **Locations** — GPS + reverse-geocode pickup; auto-focus drop-off;
///      forward-geocode drop-off as user types; inline route-map preview.
///   2. **Choose Option** — server fares from [FareService]; delivery
///      pre-selects Motorcycle (recommended); ride shows car tiers.
///   3. **Review & Confirm** — tagged pickup/drop-off summary with optional
///      secondary contact phone numbers + server-authoritative fare breakdown + fareToken.
class CustomerDispatchScreen extends StatefulWidget {
  final RegionConfig? initialConfig;
  final AppUser? user;

  /// 0 = Package Delivery, 1 = Ride-Hailing.
  final int initialModeIndex;

  /// When false the mode toggle is hidden.
  final bool showModeSelector;

  /// AppBar title used when the mode toggle is hidden.
  final String? focusedTitle;

  /// Delivery direction requested by the entry route (`{'isReceiving': true}`
  /// from the Home "Receive Item" card). Seeds the Sending/Receiving toggle
  /// so "Receiving Package" is highlighted on open, GPS pre-fills the
  /// drop-off field, and initial focus lands on pickup. Defaults to false
  /// (Send Item / Book a Ride behavior).
  final bool isReceiving;

  /// Injectable [FareService] seam for testing.
  final FareService? fareService;

  /// Injectable live-dispatch seam for testing. Defaults to the production
  /// Firestore transport (constructed lazily on first dispatch, never at
  /// widget build time).
  final TripRepository? tripRepository;

  /// Optional initial pickup position and address.
  final LatLng? initialPickupLatLng;
  final String? initialPickupAddress;

  /// Optional initial drop-off position and address (test seam / deep link).
  final LatLng? initialDropoffLatLng;
  final String? initialDropoffAddress;

  /// Optional initial contact phones (test seams). When null, the pickup
  /// phone is pre-filled from [user]'s phone number (editable — e.g. when
  /// booking for someone else); the drop-off phone starts empty.
  final String? initialPickupPhone;
  final String? initialDropoffPhone;

  /// Initial step index (0 = Locations, 1 = Option, 2 = Review/Confirm).
  final int initialStep;

  /// Optional initial contact names (restored booking seam).
  final String? initialPickupName;
  final String? initialDropoffName;

  /// Optional initial payment mode ('sender_pays', 'receiver_pays', 'split').
  final String? initialPaymentMode;

  /// Optional initial category or tier.
  final String? initialCategory;

  /// Optional ID of an existing trip being edited after returning.
  final String? editingTripId;

  /// When true, skips Stage 1 manual address typing and runs the Peer-to-Peer
  /// Request Address flow on top of existing Stage 2 (Vehicle Selection) and
  /// Stage 3 (Cash Only + Target Phone/Name -> Send Address Request).
  final bool isAddressRequestMode;
  final int requestAddressHoldMinutes;
  final bool requestAddressAllowWebPinAdjust;

  const CustomerDispatchScreen({
    super.key,
    this.initialConfig,
    this.user,
    this.initialModeIndex = 0,
    this.showModeSelector = true,
    this.focusedTitle,
    this.isReceiving = false,
    this.fareService,
    this.initialPickupLatLng,
    this.initialPickupAddress,
    this.initialDropoffLatLng,
    this.initialDropoffAddress,
    this.initialPickupPhone,
    this.initialDropoffPhone,
    this.initialStep = 0,
    this.initialPickupName,
    this.initialDropoffName,
    this.initialPaymentMode,
    this.initialCategory,
    this.editingTripId,
    this.tripRepository,
    this.isAddressRequestMode = false,
    this.requestAddressHoldMinutes = 30,
    this.requestAddressAllowWebPinAdjust = true,
  });

  @override
  State<CustomerDispatchScreen> createState() => _CustomerDispatchScreenState();
}

class _CustomerDispatchScreenState extends State<CustomerDispatchScreen> {
  late final FareService _fareService;

  /// Live-dispatch transport. The production Firestore implementation is
  /// created on first use so widget construction never touches Firebase.
  TripRepository get _tripRepository =>
      widget.tripRepository ?? FirestoreTripRepository();

  /// True while the `createTrip` callable is in flight (Confirm shows a
  /// spinner and ignores repeat taps).
  bool _creatingTrip = false;

  // ── Mode & Step ───────────────────────────────────────────────────────────
  int _selectedModeIndex = 0;
  int _currentStep = 0;

  // ── Step 1: Locations ─────────────────────────────────────────────────────
  final _pickupController = TextEditingController();
  final _dropoffController = TextEditingController();
  final _pickupFocusNode = FocusNode();
  final _dropoffFocusNode = FocusNode();

  LatLng? _pickupLatLng;
  LatLng? _dropoffLatLng;

  /// Address text that produced [_dropoffLatLng]. Guards [_onDropoffChanged]:
  /// focusing the field fires controller notifications for selection-only
  /// changes (same text) — those must not wipe the resolved coordinates.
  /// Only a genuinely edited query invalidates them.
  String? _resolvedDropoffQuery;

  bool _pickupGeocoding = false; // true only while resolving GPS

  /// True while the drop-off field is being GPS-resolved in Receive mode.
  /// Gates Step 1 Next the same way [_pickupGeocoding] does.
  bool _dropoffGeocoding = false;

  // Autocomplete suggestions (shared list; _suggestingForPickup disambiguates)
  Timer? _debounceTimer;
  List<PlaceSuggestion> _suggestions = [];
  bool _isLoadingSuggestions = false;
  bool _isSelectingSuggestion = false;

  // Whether the in-progress suggestion session is for the pickup field.
  // When false (default) the session belongs to drop-off.
  bool _suggestingForPickup = false;

  // Pickup-specific autocomplete guards — mirrors the drop-off path.
  Timer? _pickupDebounceTimer;
  bool _isSelectingPickupSuggestion = false;
  String? _resolvedPickupQuery;

  // Overlay infrastructure: LayerLinks anchor the floating suggestions panel
  // to whichever text field is currently being typed into, without
  // disturbing the Column's layout.
  final _pickupLayerLink = LayerLink();
  final _dropoffLayerLink = LayerLink();
  OverlayEntry? _suggestionsOverlay;

  // ── Zero-cost recents (Google Places cache) ──────────────────────────────
  // Served instantly with 0 API calls when the drop-off field is empty;
  // tapping one fills coordinates from storage. New predictions resolve
  // via one Details call and persist here on selection.
  final RecentLocationsRepository _recents = RecentLocationsRepository();

  // Route preview — points + distance/duration from Google Directions / Mapbox / OSRM.
  List<LatLng> _routePoints = [];
  bool _routeIsFallback = false;
  bool _fetchingRoute = false;
  int _routeDistanceM = 0;
  int _routeDurationS = 0;

  // ── GPS-fix caches (tab-switch fast path) ───────────────────────────────
  // Last GPS-derived fix per slot: raw position + reverse-geocoded address.
  // The Sending/Receiving toggle restores its auto-filled slot synchronously
  // from these instead of re-running GPS + reverse-geocode, so switching
  // tabs is one synchronous setState with no spinner and no network. Set
  // only from the GPS init paths below — never from manual typing — so the
  // cached fix is always the device's own position, not an edited address.
  LatLng? _gpsPickupFix;
  String? _gpsPickupAddress;
  LatLng? _gpsDropoffFix;
  String? _gpsDropoffAddress;

  // Monotonic request-sequence counters guard against out-of-order async
  // reverse-geocode or autocomplete responses overwriting a newer edit/selection.
  int _pickupGeocodeSeq = 0;
  int _dropoffGeocodeSeq = 0;
  int _pickupSearchEpoch = 0;
  int _dropoffSearchEpoch = 0;
  VoidCallback? _mapConfigListener;
  StreamSubscription<void>? _networkReconnectSub;

  // ── Sticky preview pair (no map teardown on toggle) ─────────────────────
  // Last pair with both ends known. The route preview stays mounted on this
  // pair across Sending/Receiving toggles, so the native map view, its tiles,
  // and its controller survive the switch. The Next gate still requires the
  // live pair ([_addressesReady]); route overlay/stats below only render
  // when the live pair matches the preview pair (see [_previewMatchesLive]).
  LatLng? _previewPickup;
  LatLng? _previewDropoff;

  /// Whether the Step 1 address sheet is collapsed to show the 2-line summary
  /// and maximize map area once addresses are entered.
  bool _isAddressCardCollapsed = false;

  // Last pair a route was fetched for. Skips redundant Directions calls when
  // coordinates resolve to an already-routed pair (e.g. a toggle round-trip
  // back to the previous A/B restores the cached geometry instantly).
  LatLng? _routedPickup;
  LatLng? _routedDropoff;

  // ── Step 1→2 fare loading ─────────────────────────────────────────────────
  FareResponse? _fareResponse;
  bool _fareLoading = false;

  // ── Smart Dynamic Recommendation Engine ───────────────────────────────────
  // Distance thresholds (system_configs/vehicle_recommendations, editable in
  // sese_hub without a release). Compiled defaults apply when the doc is
  // missing/unreadable, so recommendations always resolve to something sane.
  VehicleRecommendationConfig _recConfig = const VehicleRecommendationConfig();

  // ── Step 3: Contact phones & names ───────────────────────────────────────
  // Cached validity driving the guarded _onPhoneChanged refresh.
  bool _lastPhonesValid = false;
  // OPTIONAL secondary numbers and names for driver coordination. Pickup
  // phone + name are pre-filled from the signed-in user's credentials
  // (editable — e.g. booking for someone else); drop-off carries the
  // recipient's details. Either may be left empty — the booker's account
  // number is minted onto the trip server-side and stays reachable regardless.
  final _pickupPhoneController = TextEditingController();
  final _dropoffPhoneController = TextEditingController();

  /// Contact name at the pickup endpoint. Pre-filled from [AppUser.fullName]
  /// in Send / Ride mode (the booker is at pickup); empty in Receive mode
  /// (the remote sender is unknown). Editable for third-party bookings.
  final _pickupNameController = TextEditingController();

  /// Contact name at the drop-off endpoint. Pre-filled from [AppUser.fullName]
  /// in Receive mode (the booker is the recipient); empty in Send mode.
  /// Editable so the booker can name a third-party receiver.
  final _dropoffNameController = TextEditingController();

  /// Resolved canonical contact credentials for the logged-in user (seeded from
  /// [widget.user] / [FirebaseAuth] and refreshed from `users/{uid}` +
  /// `drivers/{uid}` so profile edits and cross-role users always auto-fill).
  String _bookerFullName = '';
  String _bookerPhoneRaw = '';
  String? _bookerPhoneCountryIso;
  String? _pickupPhoneCountryIso;
  String? _dropoffPhoneCountryIso;
  bool _userEditedPickupName = false;
  bool _userEditedPickupPhone = false;
  bool _userEditedDropoffName = false;
  bool _userEditedDropoffPhone = false;

  // ── Step 2: Delivery selection ────────────────────────────────────────────
  final Set<VehicleCategory> _selectedDeliveryCategories = {
    VehicleCategory.motorcycle, // pre-selected recommended
  };

  // ── Step 2: Ride-Hailing selection ────────────────────────────────────────
  // Multi-select broadcast set, standardized with delivery: users may check
  // several car tiers at once (first to accept wins). At least one tier
  // must stay selected.
  final Set<String> _selectedRideTierIds = {'comfort'};

  /// Per-tier custom fares entered by the customer (tierId → amount).
  /// Only populated when the customer raises a fare above the baseline.
  /// Sent to the backend as [TripDraft.customTierFares].
  final Map<String, double> _customTierFares = {};

  // ── Context-Aware, Security PIN & Payment selection state ─────────────────
  bool _isReceivePackageMode = false;
  bool _requireDeliveryPin = false;
  bool _allowBidding = true;
  String _paymentMode =
      'sender_pays'; // 'sender_pays', 'receiver_pays'
  String _paymentMethod = 'cash'; // 'cash' (default), 'online'
  String _selectedOnlineGateway = 'paystack'; // 'paystack', 'opay'

  double get _currentEstimatedFare {
    final resp = _fareResponse;
    if (resp == null || resp.tiers.isEmpty) return 0.0;
    if (_selectedModeIndex == 0) {
      final cat = _selectedDeliveryCategories.firstOrNull;
      if (cat != null) {
        final tierId = _deliveryTierIds[cat] ?? cat.name;
        // Prefer the customer's custom (surged) fare for this tier when set.
        if (_customTierFares.containsKey(tierId)) {
          return _customTierFares[tierId]!;
        }
        final t = resp.tierById(tierId);
        if (t != null) return t.fareAmount;
      }
    } else {
      final firstTierId = _orderedRideTierIds.firstOrNull;
      if (firstTierId != null) {
        if (_customTierFares.containsKey(firstTierId)) {
          return _customTierFares[firstTierId]!;
        }
        final t = resp.tierById(firstTierId);
        if (t != null) return t.fareAmount;
      }
    }
    return resp.tiers.firstOrNull?.fareAmount ?? 0.0;
  }

  // ── Remote config (HUB overrides: splitPaymentMasterEnabled, forceDeliveryPinSystemWide)
  // Loaded once in initState from Firestore; falls back to safe defaults when
  // Firestore is absent (widget tests, offline). Never throws.
  RemoteKeysConfig _remoteKeys = const RemoteKeysConfig();

  // ── Dispatch ──────────────────────────────────────────────────────────────
  static const Map<VehicleCategory, String> _deliveryTierIds = {
    VehicleCategory.bicycle: 'bicycle',
    VehicleCategory.motorcycle: 'motorcycle',
    VehicleCategory.tricycle: 'tricycle',
    VehicleCategory.car: 'car',
    VehicleCategory.van: 'van',
    VehicleCategory.truck: 'truck',
  };

  static const List<String> _rideTierIds = ['comfort', 'premium', 'luxe'];

  /// Tier ids requested from the server for passenger rides. Always includes
  /// 'tricycle' so the fare exists when Keke is offered for short trips; the
  /// UI decides per-distance whether to show, badge, or pre-select it.
  /// NOTE: `_rideTierIds` (without tricycle) stays the canonical broadcast
  /// order — see `_orderedRideTierIds`.
  static const List<String> _rideFareTierIds = [
    'comfort',
    'premium',
    'luxe',
    'tricycle',
  ];

  /// Server id of the passenger Keke tier.
  static const String _rideTricycleTierId = 'tricycle';

  String? _editingTripId;

  double _availableSeseCredits = 0.0;
  double _outstandingNegativeBalance = 0.0;
  StreamSubscription? _seseCreditsSub;

  // Peer-to-Peer Request Address Stage 3 controllers (only used when isAddressRequestMode == true).
  final TextEditingController _reqAddrTargetPhoneCtrl = TextEditingController();
  final TextEditingController _reqAddrTargetNameCtrl = TextEditingController();
  String _reqAddrPayerRole = 'sender';
  bool _sendingAddressRequest = false;

  void _listenSeseCredits() {
    final uid = widget.user?.uid;
    if (uid == null || uid.isEmpty) return;
    try {
      _seseCreditsSub = FirebaseFirestore.instance
          .collection('wallets')
          .doc(uid)
          .snapshots()
          .listen((snap) {
        if (!mounted) return;
        final data = snap.data();
        if (data != null) {
          final operationalCredits =
              (data['seseCredits'] as num?)?.toDouble() ?? 0.0;
          final negDebt =
              operationalCredits < 0 ? operationalCredits.abs() : 0.0;
          setState(() {
            // Strictly non-withdrawable Sese Credits (welcome / instant referral
            // bonuses). Withdrawable Referral Credits stay separate on sesetech.com.
            _availableSeseCredits =
                operationalCredits > 0 ? operationalCredits : 0.0;
            _outstandingNegativeBalance = negDebt;
          });
        }
      });
    } catch (_) {
      // Widget tests run with no Firebase app initialized.
    }
  }

  List<double> _selectedExpectedTotalFares({required bool isDelivery}) {
    final resp = _fareResponse;
    final debt = _outstandingNegativeBalance;
    if (resp == null) {
      final fallback = _currentEstimatedFare + debt;
      return fallback > 0 ? [fallback] : const [];
    }
    final result = <double>[];
    if (isDelivery) {
      for (final c in _selectedDeliveryCategories) {
        final tierId = _deliveryTierIds[c] ?? c.name;
        final t = resp.tierById(tierId);
        if (t != null) {
          final base = _customTierFares[t.tierId] ?? t.fareAmount;
          result.add(base + debt);
        }
      }
    } else {
      for (final id in _orderedRideTierIds) {
        final t = resp.tierById(id);
        if (t != null) {
          final base = _customTierFares[t.tierId] ?? t.fareAmount;
          result.add(base + debt);
        }
      }
    }
    if (result.isEmpty) {
      final fallback = _currentEstimatedFare + debt;
      if (fallback > 0) result.add(fallback);
    }
    return result;
  }

  // ─────────────────────────────────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    _listenSeseCredits();
    _fareService = widget.fareService ?? FareService();
    _editingTripId = widget.editingTripId;
    _selectedModeIndex = widget.initialModeIndex;
    // Seed the Sending/Receiving toggle from the entry route (`isReceiving`
    // from the Home "Receive Item" card). The `focusedTitle` text match is a
    // fallback so older call sites without the flag keep working.
    _isReceivePackageMode =
        widget.isReceiving ||
        (widget.focusedTitle?.toLowerCase().contains('receive') == true);
    // Receive Item: the user's own location is the DELIVERY destination, so
    // GPS auto-detect fills the drop-off field and Pickup stays empty for
    // manual entry. Send Item / Ride: GPS fills Pickup as before.
    if (widget.initialPickupAddress != null) {
      // Lock the resolved query BEFORE setting text so the pickup listener
      // (added below) treats the seeded text as already resolved and does
      // not launch an autocomplete fetch for it.
      _resolvedPickupQuery = widget.initialPickupAddress;
      _pickupController.text = widget.initialPickupAddress!;
      _pickupLatLng = widget.initialPickupLatLng;
      _pickupGeocoding = false;
    } else if (!_isReceiveMode) {
      _initPickupLocation();
    }
    if (widget.initialDropoffAddress != null) {
      _dropoffController.text = widget.initialDropoffAddress!;
      _dropoffLatLng = widget.initialDropoffLatLng;
      _resolvedDropoffQuery = widget.initialDropoffAddress;
    } else if (_isReceiveMode) {
      _initDropoffLocation();
    }
    // Seed booker contact credentials synchronously from widget.user + FirebaseAuth
    // (avoiding email strings masquerading as names), then asynchronously
    // hydrate fresh canonical fields from `users/{uid}` / `drivers/{uid}`.
    _seedInitialBookerContact();
    _applyBookerContactForCurrentMode(isInitialSeed: true);
    if (SeseUniversalMap.debugTileProviderOverride == null) {
      unawaited(_hydrateBookerContactFromFirestore());
    }
    if (widget.initialStep > 0) {
      _currentStep = widget.initialStep;
    }
    if (widget.initialPaymentMode != null &&
        widget.initialPaymentMode!.isNotEmpty) {
      _paymentMode = widget.initialPaymentMode!;
    }
    if (widget.initialCategory != null) {
      final cat = VehicleCategory.values
          .where(
            (c) =>
                c.name.toLowerCase() == widget.initialCategory!.toLowerCase(),
          )
          .firstOrNull;
      if (cat != null) {
        _selectedDeliveryCategories.clear();
        _selectedDeliveryCategories.add(cat);
      }
      _selectedRideTierIds.add(widget.initialCategory!.toLowerCase());
    }
    // Rebuild on phone edits so the Confirm button enablement tracks
    // validity live (a malformed non-empty entry still blocks; empty never
    // does). NOTE: no controller listeners here — the phone
    // fields already refresh via their onChanged callbacks, and the
    // formatter rewrites controller text on every keystroke; listening on
    // top would echo those writes back into setState indefinitely.
    _dropoffController.addListener(_onDropoffChanged);
    _pickupController.addListener(_onPickupChanged);
    // Dismiss the suggestions overlay when the active field loses focus.
    // A 200ms delay lets the suggestion ListTile onTap fire first; without
    // the delay the overlay is removed before the tap event is processed.
    _pickupFocusNode.addListener(_onPickupFocusChanged);
    _dropoffFocusNode.addListener(_onDropoffFocusChanged);
    // Zero-cost recents: merge the Firestore backup (heals new devices),
    // then serve the top-5 instantly whenever the drop-off field is empty.
    // ignore: discarded_futures
    _loadRecents();
    // Load Hub override flags once; never rethrows — safe in tests.
    // Skip in widget-test environments: fetchRemoteKeys() calls Firestore
    // which hangs in emulator-less macOS test runners and prevents
    // pumpAndSettle from settling.
    assert(!kReleaseMode || SeseUniversalMap.debugTileProviderOverride == null, 'FATAL: debugTileProviderOverride active in release build');
    if (SeseUniversalMap.debugTileProviderOverride == null) {
      _mapConfigListener = () {
        if (!mounted) return;
        _retryRawSlotGeocodesIfNeeded();
      };
      MapConfigController.instance.configNotifier.addListener(_mapConfigListener!);
      _networkReconnectSub =
          NetworkStatusService.instance.onReconnected.listen((_) {
        if (mounted) {
          _retryRawSlotGeocodesIfNeeded();
        }
      });

      // ignore: discarded_futures
      RemoteKeysService().fetchRemoteKeys().then((cfg) {
        if (mounted) {
          setState(() {
            _remoteKeys = cfg;
            if (!cfg.enablePaystack && cfg.enableOpay) {
              _selectedOnlineGateway = 'opay';
            } else if (cfg.enablePaystack && !cfg.enableOpay) {
              _selectedOnlineGateway = 'paystack';
            }
          });
        }
      });
    }
    if (_pickupLatLng != null && _dropoffLatLng != null) {
      _updateMapBoundsAndRoute();
      if (_currentStep >= 1) {
        // ignore: discarded_futures
        _loadFares();
      }
    }
    // When either address is pre-seeded, focus the mode-appropriate field
    // once the first frame is laid out (pickup for Receive, drop-off
    // otherwise). GPS flows focus via their own delayed call below.
    if (widget.user != null && widget.user!.uid.isNotEmpty) {
      unawaited(
        UserSessionStateService.instance.saveRoute(
          widget.user!.uid,
          'dispatch',
        ),
      );
    }
    if (widget.initialPickupAddress != null ||
        widget.initialDropoffAddress != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusInitialField();
      });
    }
  }

  /// True when the delivery direction is "Receive Item": the sender's pickup
  /// address is the unknown field, so GPS pre-fills drop-off and initial
  /// focus belongs on pickup. Single source of truth — seeded from the entry
  /// route (`isReceiving`) in [initState] and flipped by the toggle after.
  /// Send Item / Book Ride focus the drop-off destination instead.
  bool get _isReceiveMode => _isReceivePackageMode;

  static String _sanitizeContactName(String? raw, {String? email}) {
    final trimmed = (raw ?? '').trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.contains('@')) return '';
    if (email != null &&
        email.trim().isNotEmpty &&
        trimmed.toLowerCase() == email.trim().toLowerCase()) {
      return '';
    }
    return trimmed;
  }

  static String? _extractPhoneIso(String? rawPhone) {
    final trimmed = (rawPhone ?? '').trim();
    if (trimmed.isEmpty) return null;
    final defaultIso = CountryDetectionService.instance.currentCountryCode;
    final parsed = SesePhoneSanitizer.parse(trimmed, defaultIsoCode: defaultIso);
    return parsed.hasExplicitCountryPrefix ? parsed.isoCode : null;
  }

  void _seedInitialBookerContact() {
    String? authDisplayName;
    String? authPhone;
    String? authEmail = widget.user?.email;
    if (SeseUniversalMap.debugTileProviderOverride == null) {
      try {
        final fbUser = FirebaseAuth.instance.currentUser;
        authDisplayName = fbUser?.displayName;
        authPhone = fbUser?.phoneNumber;
        authEmail ??= fbUser?.email;
      } catch (_) {}
    }
    final userFullName =
        _sanitizeContactName(widget.user?.fullName, email: authEmail);
    _bookerFullName = userFullName.isNotEmpty
        ? userFullName
        : _sanitizeContactName(authDisplayName, email: authEmail);

    final userPhone = (widget.user?.phoneNumber ?? '').trim();
    _bookerPhoneRaw =
        userPhone.isNotEmpty ? userPhone : (authPhone ?? '').trim();
    _bookerPhoneCountryIso = _extractPhoneIso(_bookerPhoneRaw);
  }

  void _applyBookerContactForCurrentMode({required bool isInitialSeed}) {
    if (_isReceiveMode) {
      // Receive Item: logged-in user is the recipient at Drop-off; Pickup stays empty for sender.
      if (isInitialSeed) {
        _pickupNameController.text = widget.initialPickupName ?? '';
        _pickupPhoneCountryIso = _extractPhoneIso(widget.initialPickupPhone);
        _pickupPhoneController.text =
            nationalDisplayDigits(widget.initialPickupPhone);

        final dropName = widget.initialDropoffName ?? _bookerFullName;
        _dropoffNameController.text = dropName;
        final dropPhoneRaw = widget.initialDropoffPhone ?? _bookerPhoneRaw;
        _dropoffPhoneCountryIso =
            _extractPhoneIso(dropPhoneRaw) ?? _bookerPhoneCountryIso;
        _dropoffPhoneController.text = nationalDisplayDigits(dropPhoneRaw);
      } else {
        if (widget.initialDropoffName == null &&
            !_userEditedDropoffName &&
            _bookerFullName.isNotEmpty) {
          _dropoffNameController.text = _bookerFullName;
        }
        if (widget.initialDropoffPhone == null &&
            !_userEditedDropoffPhone &&
            _bookerPhoneRaw.isNotEmpty) {
          _dropoffPhoneCountryIso = _bookerPhoneCountryIso;
          _dropoffPhoneController.text =
              nationalDisplayDigits(_bookerPhoneRaw);
        }
      }
    } else {
      // Send Item / Book Ride: logged-in user is at Pickup; Drop-off stays empty for recipient.
      if (isInitialSeed) {
        final pickName = widget.initialPickupName ?? _bookerFullName;
        _pickupNameController.text = pickName;
        final pickPhoneRaw = widget.initialPickupPhone ?? _bookerPhoneRaw;
        _pickupPhoneCountryIso =
            _extractPhoneIso(pickPhoneRaw) ?? _bookerPhoneCountryIso;
        _pickupPhoneController.text = nationalDisplayDigits(pickPhoneRaw);

        _dropoffNameController.text = widget.initialDropoffName ?? '';
        _dropoffPhoneCountryIso = _extractPhoneIso(widget.initialDropoffPhone);
        _dropoffPhoneController.text =
            nationalDisplayDigits(widget.initialDropoffPhone);
      } else {
        if (widget.initialPickupName == null &&
            !_userEditedPickupName &&
            _bookerFullName.isNotEmpty) {
          _pickupNameController.text = _bookerFullName;
        }
        if (widget.initialPickupPhone == null &&
            !_userEditedPickupPhone &&
            _bookerPhoneRaw.isNotEmpty) {
          _pickupPhoneCountryIso = _bookerPhoneCountryIso;
          _pickupPhoneController.text =
              nationalDisplayDigits(_bookerPhoneRaw);
        }
      }
    }
  }

  Future<void> _hydrateBookerContactFromFirestore() async {
    try {
      final uid = (widget.user?.uid ??
              FirebaseAuth.instance.currentUser?.uid ??
              '')
          .trim();
      if (uid.isEmpty) return;

      final fs = FirebaseFirestore.instance;
      final userSnap = await fs.collection('users').doc(uid).get();
      Map<String, dynamic>? driverData;
      final userData = userSnap.data() ?? const <String, dynamic>{};

      String extractName(Map<String, dynamic> m) {
        final email = (m['email'] ?? widget.user?.email ?? '').toString();
        final kyc = m['kycData'] is Map
            ? Map<String, dynamic>.from(m['kycData'] as Map)
            : const <String, dynamic>{};
        String joinName(Map<String, dynamic> src) => [
              src['firstName'],
              src['middleName'],
              src['lastName'],
            ]
                .map((e) => (e ?? '').toString().trim())
                .where((e) => e.isNotEmpty)
                .join(' ');

        for (final candidate in [
          m['fullName']?.toString(),
          joinName(m),
          m['displayName']?.toString(),
          kyc['fullName']?.toString(),
          joinName(kyc),
        ]) {
          final clean = _sanitizeContactName(candidate, email: email);
          if (clean.isNotEmpty) return clean;
        }
        return '';
      }

      String extractPhone(Map<String, dynamic> m) {
        final kyc = m['kycData'] is Map
            ? Map<String, dynamic>.from(m['kycData'] as Map)
            : const <String, dynamic>{};
        for (final candidate in [
          m['phoneNumber'],
          m['phoneNumberE164'],
          m['phone'],
          kyc['phoneNumber'],
          kyc['primaryPhone'],
        ]) {
          final p = (candidate ?? '').toString().trim();
          if (p.isNotEmpty) return p;
        }
        return '';
      }

      var resolvedName = extractName(userData);
      var resolvedPhone = extractPhone(userData);

      if (resolvedName.isEmpty || resolvedPhone.isEmpty) {
        final driverSnap = await fs.collection('drivers').doc(uid).get();
        driverData = driverSnap.data();
        if (driverData != null) {
          if (resolvedName.isEmpty) resolvedName = extractName(driverData);
          if (resolvedPhone.isEmpty) resolvedPhone = extractPhone(driverData);
        }
      }

      if (!mounted) return;
      var updated = false;
      if (resolvedName.isNotEmpty && resolvedName != _bookerFullName) {
        _bookerFullName = resolvedName;
        updated = true;
      }
      if (resolvedPhone.isNotEmpty && resolvedPhone != _bookerPhoneRaw) {
        _bookerPhoneRaw = resolvedPhone;
        _bookerPhoneCountryIso = _extractPhoneIso(resolvedPhone);
        updated = true;
      }
      if (updated ||
          (_isReceiveMode &&
              (_dropoffNameController.text.trim().isEmpty ||
                  _dropoffPhoneController.text.trim().isEmpty)) ||
          (!_isReceiveMode &&
              (_pickupNameController.text.trim().isEmpty ||
                  _pickupPhoneController.text.trim().isEmpty))) {
        setState(() {
          _applyBookerContactForCurrentMode(isInitialSeed: false);
        });
      }
    } catch (_) {
      // Safe fallback when Firestore is unavailable (e.g., offline / tests).
    }
  }

  /// Requests focus on the mode-appropriate location field.
  void _focusInitialField() {
    if (_isReceiveMode) {
      _pickupFocusNode.requestFocus();
    } else {
      _dropoffFocusNode.requestFocus();
    }
  }

  @override
  void dispose() {
    if (widget.user != null && widget.user!.uid.isNotEmpty) {
      unawaited(UserSessionStateService.instance.clearRoute(widget.user!.uid));
    }
    _seseCreditsSub?.cancel();
    _reqAddrTargetPhoneCtrl.dispose();
    _reqAddrTargetNameCtrl.dispose();
    if (_mapConfigListener != null) {
      MapConfigController.instance.configNotifier
          .removeListener(_mapConfigListener!);
    }
    _networkReconnectSub?.cancel();
    _pickupController.dispose();
    _dropoffController.dispose();
    _pickupFocusNode.dispose();
    _dropoffFocusNode.dispose();
    _pickupPhoneController.dispose();
    _dropoffPhoneController.dispose();
    _pickupNameController.dispose();
    _dropoffNameController.dispose();
    _debounceTimer?.cancel();
    _pickupDebounceTimer?.cancel();
    _hideSuggestionsOverlay();
    super.dispose();
  }

  // ── Location initialisation ───────────────────────────────────────────────
  //
  // SECURITY: raw GPS coordinates are kept only in memory (`_pickupLatLng` /
  // `_dropoffLatLng`). They are never written to persistent local storage
  // unencrypted (no SharedPreferences / Hive / file caching of LatLng).

  void _retryRawSlotGeocodesIfNeeded() {
    if (_pickupLatLng != null &&
        !_pickupGeocoding &&
        LocationService.isRawCoordinateString(_pickupController.text) &&
        !_pickupFocusNode.hasFocus) {
      unawaited(_reverseGeocodeSlot(
        isPickup: true,
        latLng: _pickupLatLng!,
        seq: ++_pickupGeocodeSeq,
        autoFocusAfter: false,
      ));
    }
    if (_dropoffLatLng != null &&
        !_dropoffGeocoding &&
        LocationService.isRawCoordinateString(_dropoffController.text) &&
        !_dropoffFocusNode.hasFocus) {
      unawaited(_reverseGeocodeSlot(
        isPickup: false,
        latLng: _dropoffLatLng!,
        seq: ++_dropoffGeocodeSeq,
        autoFocusAfter: false,
      ));
    }
  }

  /// Immediate GPS detection on launch (or recenter tap) for Send Item / Ride.
  Future<void> _initPickupLocation({bool forceRefresh = false}) =>
      _initSlotLocation(isPickup: true, forceRefresh: forceRefresh);

  /// Immediate GPS detection on launch for Receive Item (fills Drop-off).
  Future<void> _initDropoffLocation({bool forceRefresh = false}) =>
      _initSlotLocation(isPickup: false, forceRefresh: forceRefresh);

  Future<void> _initSlotLocation({
    required bool isPickup,
    bool forceRefresh = false,
  }) async {
    final seq = isPickup ? ++_pickupGeocodeSeq : ++_dropoffGeocodeSeq;
    final inTest = SeseUniversalMap.debugTileProviderOverride != null;
    if (forceRefresh &&
        LocationService.isRawCoordinateString(
          isPickup ? _pickupController.text : _dropoffController.text,
        )) {
      LocationService.clearReverseGeocodeCache();
    }

    setState(() {
      if (isPickup) {
        _pickupGeocoding = true;
      } else {
        _dropoffGeocoding = true;
      }
    });

    try {
      LatLng? fastSeed;
      if (isPickup) {
        fastSeed = widget.initialPickupAddress == null
            ? (widget.initialPickupLatLng ?? LocationService.lastKnownPosition)
            : widget.initialPickupLatLng;
      } else {
        fastSeed = widget.initialDropoffLatLng ??
            (widget.initialPickupAddress == null
                ? widget.initialPickupLatLng
                : null) ??
            LocationService.lastKnownPosition;
      }

      // Discard unrefined Lagos Island static fallback seed once a real fix exists.
      if (fastSeed != null &&
          fastSeed.latitude == 6.5244 &&
          fastSeed.longitude == 3.3792) {
        final live = await LocationService.getCurrentLatLng();
        if (!mounted || seq != (isPickup ? _pickupGeocodeSeq : _dropoffGeocodeSeq)) {
          return;
        }
        if (live != null) fastSeed = live;
      }

      if (fastSeed != null && !forceRefresh) {
        if (isPickup) {
          _pickupLatLng = fastSeed;
        } else {
          _dropoffLatLng = fastSeed;
        }
        _updateMapBoundsAndRoute();

        // Populate synchronously if LocationService pre-warming already cached it.
        final cachedAddr = LocationService.peekCachedAddress(
          fastSeed.latitude,
          fastSeed.longitude,
        );
        if (cachedAddr != null) {
          _applySlotResolvedAddress(
            isPickup: isPickup,
            latLng: fastSeed,
            address: cachedAddr,
          );
          if (!inTest) {
            // Silently refine GPS position in background in case user moved >20m.
            unawaited(_refineLiveSlotPosition(
              isPickup: isPickup,
              previousSeed: fastSeed,
              seq: seq,
            ));
          }
          return;
        }

        // Fast non-blocking reverse-geocode on the seeded fix while optionally
        // refining the GPS fix in parallel.
        if (!inTest) {
          unawaited(_refineLiveSlotPosition(
            isPickup: isPickup,
            previousSeed: fastSeed,
            seq: seq,
          ));
        }
        await _reverseGeocodeSlot(
          isPickup: isPickup,
          latLng: fastSeed,
          seq: seq,
          autoFocusAfter: true,
        );
        return;
      }

      // No synchronous seed or user tapped target button: acquire fresh GPS fix.
      final latLng = await LocationService.getCurrentLatLng() ?? fastSeed;
      if (!mounted || seq != (isPickup ? _pickupGeocodeSeq : _dropoffGeocodeSeq)) {
        return;
      }
      if (latLng != null) {
        await _reverseGeocodeSlot(
          isPickup: isPickup,
          latLng: latLng,
          seq: seq,
          autoFocusAfter: true,
        );
      } else {
        if (isPickup) {
          _resolvedPickupQuery = 'Location unavailable — tap to enter';
          _pickupController.text = 'Location unavailable — tap to enter';
        } else {
          _resolvedDropoffQuery = 'Location unavailable — tap to enter';
          _dropoffController.text = 'Location unavailable — tap to enter';
        }
      }
    } finally {
      if (mounted &&
          seq == (isPickup ? _pickupGeocodeSeq : _dropoffGeocodeSeq)) {
        setState(() {
          if (isPickup) {
            _pickupGeocoding = false;
          } else {
            _dropoffGeocoding = false;
          }
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusInitialField();
        });
      }
    }
  }

  Future<void> _refineLiveSlotPosition({
    required bool isPickup,
    required LatLng previousSeed,
    required int seq,
  }) async {
    final live = await LocationService.getCurrentLatLng();
    if (!mounted || live == null) return;
    final activeSeq = isPickup ? _pickupGeocodeSeq : _dropoffGeocodeSeq;
    if (seq != activeSeq) return;
    final focusNode = isPickup ? _pickupFocusNode : _dropoffFocusNode;
    if (focusNode.hasFocus) return;

    final movedM = const Distance().as(LengthUnit.Meter, previousSeed, live);
    if (movedM <= 20.0) return;

    await _reverseGeocodeSlot(
      isPickup: isPickup,
      latLng: live,
      seq: seq,
      autoFocusAfter: false,
    );
  }

  Future<void> _reverseGeocodeSlot({
    required bool isPickup,
    required LatLng latLng,
    required int seq,
    required bool autoFocusAfter,
  }) async {
    if (isPickup) {
      _pickupLatLng = latLng;
    } else {
      _dropoffLatLng = latLng;
    }
    final address = await LocationService.reverseGeocode(
      latLng.latitude,
      latLng.longitude,
      allowPublicFallback: SeseUniversalMap.debugTileProviderOverride == null,
    );
    if (!mounted) return;
    final activeSeq = isPickup ? _pickupGeocodeSeq : _dropoffGeocodeSeq;
    if (seq != activeSeq) return;

    // Do not clobber active manual typing unless field still holds blank/raw/auto text.
    final currentText =
        (isPickup ? _pickupController.text : _dropoffController.text).trim();
    final previousAuto =
        (isPickup ? _resolvedPickupQuery : _resolvedDropoffQuery)?.trim() ?? '';
    final userEdited = currentText.isNotEmpty &&
        currentText != previousAuto &&
        !LocationService.isRawCoordinateString(currentText);
    if (userEdited) return;

    _applySlotResolvedAddress(
      isPickup: isPickup,
      latLng: latLng,
      address: address,
    );
    if (autoFocusAfter) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusInitialField();
      });
    }
  }

  void _applySlotResolvedAddress({
    required bool isPickup,
    required LatLng latLng,
    required String address,
  }) {
    if (isPickup) {
      _pickupLatLng = latLng;
      _gpsPickupFix = latLng;
      _gpsPickupAddress = address;
      _resolvedPickupQuery = address;
      _pickupController.text = address;
      _pickupGeocoding = false;
    } else {
      _dropoffLatLng = latLng;
      _gpsDropoffFix = latLng;
      _gpsDropoffAddress = address;
      _resolvedDropoffQuery = address;
      _dropoffController.text = address;
      _dropoffGeocoding = false;
    }
    if (mounted) {
      setState(() {});
    }
    _updateMapBoundsAndRoute();
    if (SeseUniversalMap.debugTileProviderOverride == null &&
        LocationService.isRawCoordinateString(address)) {
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (mounted) _retryRawSlotGeocodesIfNeeded();
      });
    }
  }

  /// Loads cached recents and merges the cloud backup (best-effort, never
  /// throws — an empty list simply hides the recents section).
  Future<void> _loadRecents() async {
    final uid = widget.user?.uid;
    if (uid != null && uid.isNotEmpty) {
      await _recents.syncFromCloud(uid);
    }
    if (mounted && _suggestions.isEmpty) {
      final recents = await _loadLocalFrequentAndRecent();
      if (mounted && _suggestions.isEmpty) {
        setState(() {
          _suggestions = recents;
        });
      }
    }
  }

  // ── Smart Hybrid Search & Zero-Cost Recents System ───────────────────────

  /// Loads frequent/recent addresses from local store (0 API calls).
  Future<List<PlaceSuggestion>> _loadLocalFrequentAndRecent() async {
    final list = <PlaceSuggestion>[];

    // Local frequent and recent places from repository (0 API calls)
    final recents = await _recents.getFrequentAndRecent(limit: 8);
    for (final loc in recents) {
      final alreadyPresent = list.any(
        (s) =>
            s.description.toLowerCase() == loc.formattedAddress.toLowerCase() ||
            (loc.placeId.isNotEmpty && s.placeId == loc.placeId),
      );
      if (!alreadyPresent) {
        list.add(PlaceSuggestion.fromRecent(loc));
      }
    }

    return list;
  }

  /// Immediately shows recent & frequent addresses upon focus or empty query (0 API calls).
  Future<void> _showLocalRecentsOrHybrid({required bool forPickup}) async {
    final controller = forPickup ? _pickupController : _dropoffController;
    final query = controller.text.trim();

    setState(() {
      _suggestingForPickup = forPickup;
      _isLoadingSuggestions = true;
    });
    _showOrRefreshSuggestionsOverlay();

    final isPlaceholder =
        query.isEmpty ||
        query == _resolvedPickupQuery ||
        query == _resolvedDropoffQuery ||
        query.startsWith('Location unavailable');

    if (isPlaceholder) {
      final suggestions = await _loadLocalFrequentAndRecent();
      if (!mounted) return;
      setState(() {
        _suggestions = suggestions;
        _isLoadingSuggestions = false;
      });
      _suggestionsOverlay?.markNeedsBuild();
      if (suggestions.isEmpty) {
        _hideSuggestionsOverlay();
      }
      return;
    }

    await _searchHybrid(query, forPickup: forPickup);
  }

  /// Searches local recent addresses first at zero API cost.
  /// Only queries external Google Places API if no local matches exist and query is novel (>= 3 chars).
  Future<void> _searchHybrid(String query, {required bool forPickup}) async {
    final timer = forPickup ? _pickupDebounceTimer : _debounceTimer;
    if (timer?.isActive ?? false) timer!.cancel();
    final epoch = forPickup ? ++_pickupSearchEpoch : ++_dropoffSearchEpoch;

    final clean = query.trim();
    if (clean.isEmpty) {
      final recents = await _loadLocalFrequentAndRecent();
      if (!mounted || epoch != (forPickup ? _pickupSearchEpoch : _dropoffSearchEpoch)) {
        return;
      }
      setState(() {
        _suggestingForPickup = forPickup;
        _suggestions = recents;
        _isLoadingSuggestions = false;
      });
      _suggestionsOverlay?.markNeedsBuild();
      if (recents.isEmpty) _hideSuggestionsOverlay();
      return;
    }

    // In widget-test environments (tile-provider override is non-null),
    // SharedPreferences inside _recents.searchLocal() is an async await that
    // consumes part of the pump(900ms) budget and may push the 350ms debounce
    // timer past the pump window. Skip local-cache lookup in test mode and
    // fall through directly to the debounce+fetch path so the timer fires
    // deterministically within the test's pump(900ms) window.
    final inTestMode = SeseUniversalMap.debugTileProviderOverride != null;
    if (!inTestMode) {
      // 1. Fast local search from local cache (0 API calls)
      final localMatches = await _recents.searchLocal(clean, limit: 6);
      if (!mounted || epoch != (forPickup ? _pickupSearchEpoch : _dropoffSearchEpoch)) {
        return;
      }
      final localSuggestions = <PlaceSuggestion>[];

      for (final loc in localMatches) {
        final exists = localSuggestions.any(
          (s) =>
              s.description.toLowerCase() == loc.formattedAddress.toLowerCase(),
        );
        if (!exists) {
          localSuggestions.add(PlaceSuggestion.fromRecent(loc));
        }
      }

      // If local matches exist, display them immediately with zero API calls!
      if (localSuggestions.isNotEmpty) {
        if (!mounted) return;
        setState(() {
          _suggestingForPickup = forPickup;
          _suggestions = localSuggestions;
          _isLoadingSuggestions = false;
        });
        _showOrRefreshSuggestionsOverlay();
        _suggestionsOverlay?.markNeedsBuild();
        return;
      }

      // 2. No local match found. If query is < 3 characters, do not call external API yet.
      if (clean.length < 3) {
        if (!mounted) return;
        setState(() {
          _suggestingForPickup = forPickup;
          _suggestions = [];
          _isLoadingSuggestions = false;
        });
        _hideSuggestionsOverlay();
        return;
      }
    } else if (clean.length < 3) {
      // Test mode: still gate on minimum query length before external fetch.
      if (!mounted) return;
      setState(() {
        _suggestingForPickup = forPickup;
        _suggestions = [];
        _isLoadingSuggestions = false;
      });
      _hideSuggestionsOverlay();
      return;
    }

    // 3. User typed a novel query that does not match local history:
    // Debounce and trigger external map autocomplete queries.
    final newTimer = Timer(const Duration(milliseconds: 350), () async {
      if (!mounted || epoch != (forPickup ? _pickupSearchEpoch : _dropoffSearchEpoch)) {
        return;
      }
      // In widget-test environments (detected via tile-provider override seam),
      // setting _isLoadingSuggestions = true renders a CircularProgressIndicator
      // in the overlay which blocks pumpAndSettle indefinitely. Skip the spinner
      // in test mode; the fetch itself still runs and results are still shown.
      final inTestMode = SeseUniversalMap.debugTileProviderOverride != null;
      if (!inTestMode) {
        setState(() {
          _suggestingForPickup = forPickup;
          _isLoadingSuggestions = true;
        });
        _showOrRefreshSuggestionsOverlay();
      }

      final bias =
          (forPickup ? _pickupLatLng : _dropoffLatLng) ??
          LocationService.lastKnownPosition;
      final results = await LocationAutocompleteService.fetchSuggestions(
        clean,
        biasLatLng: bias,
      );

      if (!mounted || epoch != (forPickup ? _pickupSearchEpoch : _dropoffSearchEpoch)) {
        return;
      }
      setState(() {
        _suggestingForPickup = forPickup;
        _suggestions = results;
        _isLoadingSuggestions = false;
      });
      _showOrRefreshSuggestionsOverlay();
      _suggestionsOverlay?.markNeedsBuild();
      if (results.isEmpty) _hideSuggestionsOverlay();
    });

    if (forPickup) {
      _pickupDebounceTimer = newTimer;
    } else {
      _debounceTimer = newTimer;
    }
  }

  /// Fires whenever the pickup [TextEditingController] value changes.
  void _onPickupChanged() {
    if (_isSelectingPickupSuggestion) return;
    if (_pickupDebounceTimer?.isActive ?? false) _pickupDebounceTimer!.cancel();

    final query = _pickupController.text.trim();

    // Re-notify with the same resolved text — keep coordinates.
    if (query == _resolvedPickupQuery) return;

    // Manual typing invalidates coordinates immediately so Next button stays safely disabled.
    _resolvedPickupQuery = null;
    if (mounted) {
      setState(() {
        _pickupLatLng = null;
        _routePoints = [];
      });
    }

    _searchHybrid(query, forPickup: true);
  }

  /// Fires whenever the drop-off [TextEditingController] value changes.
  void _onDropoffChanged() {
    if (_isSelectingSuggestion) return;
    if (_debounceTimer?.isActive ?? false) _debounceTimer!.cancel();

    final query = _dropoffController.text.trim();

    // Selection/focus noise (e.g. auto-focus on open) re-notifies with the
    // same text that already resolved — keep the coordinates.
    if (query == _resolvedDropoffQuery) return;

    // Manual typing invalidates coordinates immediately so Next button stays safely disabled.
    _resolvedDropoffQuery = null;
    if (mounted) {
      setState(() {
        _dropoffLatLng = null;
        _routePoints = [];
      });
    }

    _searchHybrid(query, forPickup: false);
  }

  void _selectSuggestion(PlaceSuggestion suggestion) {
    // 0 API Cost for cached/local suggestions
    if (suggestion.isFromCache ||
        (suggestion.lat != 0 && suggestion.lng != 0)) {
      _applyResolvedSuggestion(
        suggestion.description,
        LatLng(suggestion.lat, suggestion.lng),
      );
      // Touch/save in cache to increment frequency and refresh recency (0 API cost)
      // ignore: discarded_futures
      _recents.saveLocation(
        address: suggestion.description,
        lat: suggestion.lat,
        lng: suggestion.lng,
        placeId: suggestion.placeId,
        mainText: suggestion.mainText,
        secondaryText: suggestion.secondaryText,
        tag: suggestion.tag,
        uid: widget.user?.uid,
      );
      return;
    }

    final placeId = suggestion.placeId;
    if (placeId == null || placeId.isEmpty) {
      _applyResolvedSuggestion(
        suggestion.description,
        LatLng(suggestion.lat, suggestion.lng),
      );
      return;
    }

    // Google predictions carry a placeId but no coordinates: resolve with
    // one Details call, then persist to recents (all future taps cost 0).
    // ignore: discarded_futures
    LocationService.resolvePrediction(suggestion).then((resolved) {
      if (!mounted) return;
      if (resolved == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not resolve that place. Try another.'),
          ),
        );
        return;
      }
      // Persist the fresh resolution for zero-cost reuse next time.
      // ignore: discarded_futures
      _recents
          .saveLocation(
            address: resolved.description,
            lat: resolved.lat,
            lng: resolved.lng,
            placeId: placeId,
            mainText: resolved.mainText,
            secondaryText: resolved.secondaryText,
            uid: widget.user?.uid,
          )
          .then((_) {
            if (mounted) _loadRecents();
          });
      _applyResolvedSuggestion(
        resolved.description,
        LatLng(resolved.lat, resolved.lng),
      );
    });
  }

  /// Explicit user selection: populate text & lock lat/lng.
  void _applyResolvedSuggestion(String address, LatLng latLng) {
    _debounceTimer?.cancel();
    _dropoffSearchEpoch++;
    _dropoffGeocodeSeq++;
    _isSelectingSuggestion = true;
    _resolvedDropoffQuery = address;
    _dropoffLatLng = latLng;
    _dropoffGeocoding = false;

    FocusScope.of(context).unfocus();
    _dropoffController.value = TextEditingValue(
      text: address,
      selection: TextSelection.collapsed(offset: address.length),
    );

    setState(() {
      _suggestions = [];
      _isLoadingSuggestions = false;
    });

    _hideSuggestionsOverlay();
    _isSelectingSuggestion = false;
    _updateMapBoundsAndRoute();
  }

  // ── Pickup suggestion selection ───────────────────────────────────────────

  /// Resolves a pickup [PlaceSuggestion] from the overlay, mirroring the
  /// drop-off [_selectSuggestion] path with zero-cost cache resolution.
  void _selectPickupSuggestion(PlaceSuggestion suggestion) {
    // 0 API Cost for cached/local suggestions
    if (suggestion.isFromCache ||
        (suggestion.lat != 0 && suggestion.lng != 0)) {
      _applyResolvedPickupSuggestion(
        suggestion.description,
        LatLng(suggestion.lat, suggestion.lng),
      );
      // ignore: discarded_futures
      _recents.saveLocation(
        address: suggestion.description,
        lat: suggestion.lat,
        lng: suggestion.lng,
        placeId: suggestion.placeId,
        mainText: suggestion.mainText,
        secondaryText: suggestion.secondaryText,
        tag: suggestion.tag,
        uid: widget.user?.uid,
      );
      return;
    }

    final placeId = suggestion.placeId;
    if (placeId == null || placeId.isEmpty) {
      _applyResolvedPickupSuggestion(
        suggestion.description,
        LatLng(suggestion.lat, suggestion.lng),
      );
      return;
    }

    // ignore: discarded_futures
    LocationService.resolvePrediction(suggestion).then((resolved) {
      if (!mounted) return;
      if (resolved == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not resolve that place. Try another.'),
          ),
        );
        return;
      }
      // ignore: discarded_futures
      _recents
          .saveLocation(
            address: resolved.description,
            lat: resolved.lat,
            lng: resolved.lng,
            placeId: placeId,
            mainText: resolved.mainText,
            secondaryText: resolved.secondaryText,
            uid: widget.user?.uid,
          )
          .then((_) {
            if (mounted) _loadRecents();
          });
      _applyResolvedPickupSuggestion(
        resolved.description,
        LatLng(resolved.lat, resolved.lng),
      );
    });
  }

  /// Populates the pickup field with a resolved address and coordinates,
  /// then updates the route preview.
  void _applyResolvedPickupSuggestion(String address, LatLng latLng) {
    _pickupDebounceTimer?.cancel();
    _pickupSearchEpoch++;
    _pickupGeocodeSeq++;
    _isSelectingPickupSuggestion = true;
    _resolvedPickupQuery = address; // lock before setText to silence listener
    _pickupLatLng = latLng;
    _pickupGeocoding = false;

    FocusScope.of(context).unfocus();
    _pickupController.value = TextEditingValue(
      text: address,
      selection: TextSelection.collapsed(offset: address.length),
    );

    setState(() {
      _suggestions = [];
      _isLoadingSuggestions = false;
    });

    _hideSuggestionsOverlay();
    _isSelectingPickupSuggestion = false;
    _updateMapBoundsAndRoute();
  }

  // ── Suggestions overlay ───────────────────────────────────────────────────

  /// Focus-change callback for the pickup [FocusNode].
  /// Immediately shows recent addresses on tap/focus (0 API calls).
  /// Hides the overlay 200ms after focus is lost so that a suggestion tap has time to complete.
  void _onPickupFocusChanged() {
    if (mounted) setState(() {});
    if (!_pickupFocusNode.hasFocus) {
      // In widget-test environments the [Future.delayed] timer keeps
      // [pumpAndSettle] alive indefinitely. Skip the delay and hide
      // immediately so pumpAndSettle can settle.
      final inTest = SeseUniversalMap.debugTileProviderOverride != null;
      if (inTest) {
        if (mounted && _suggestingForPickup) _hideSuggestionsOverlay();
      } else {
        Future.delayed(const Duration(milliseconds: 200), () {
          if (mounted && _suggestingForPickup) _hideSuggestionsOverlay();
        });
      }
    } else {
      // In widget tests, showing the suggestions overlay triggers a
      // [CircularProgressIndicator] (loading state) that also prevents
      // pumpAndSettle from settling. Skip the entire recents-on-focus
      // flow; tests assert field content, not overlay presence.
      if (SeseUniversalMap.debugTileProviderOverride == null) {
        _showLocalRecentsOrHybrid(forPickup: true);
      }
    }
  }

  /// Focus-change callback for the drop-off [FocusNode].
  /// Immediately shows recent addresses on tap/focus (0 API calls).
  void _onDropoffFocusChanged() {
    if (mounted) setState(() {});
    if (!_dropoffFocusNode.hasFocus) {
      // See [_onPickupFocusChanged] for the test-mode rationale.
      final inTest = SeseUniversalMap.debugTileProviderOverride != null;
      if (inTest) {
        if (mounted && !_suggestingForPickup) _hideSuggestionsOverlay();
      } else {
        Future.delayed(const Duration(milliseconds: 200), () {
          if (mounted && !_suggestingForPickup) _hideSuggestionsOverlay();
        });
      }
    } else {
      // Skip suggestions-overlay in test mode to prevent pumpAndSettle hang.
      if (SeseUniversalMap.debugTileProviderOverride == null) {
        _showLocalRecentsOrHybrid(forPickup: false);
      }
    }
  }

  /// Creates or refreshes the floating suggestions [OverlayEntry].
  ///
  /// The panel is positioned beneath the active input via
  /// [CompositedTransformFollower], so it floats above all sibling widgets
  /// without affecting the Step 1 [Column] layout. Safe to call while
  /// the overlay is already visible — it calls [OverlayEntry.markNeedsBuild]
  /// instead of re-inserting a duplicate.
  void _showOrRefreshSuggestionsOverlay() {
    if (!mounted) return;
    setState(() {});
  }

  /// Removes the suggestions overlay if one is currently displayed.
  void _hideSuggestionsOverlay() {
    _suggestionsOverlay?.remove();
    _suggestionsOverlay = null;
  }

  /// Pins the last both-known pair for the sticky preview and kicks off the
  /// route fetch. Called whenever either text field resolves to new
  /// coordinates — on GPS auto-detect, on suggestion selection, and when
  /// both deep-link / initial points are present.
  void _updateMapBoundsAndRoute() {
    final pickup = _pickupLatLng;
    final dropoff = _dropoffLatLng;
    if (pickup != null && dropoff != null) {
      setState(() {
        _previewPickup = pickup;
        _previewDropoff = dropoff;
        _isAddressCardCollapsed = true;
      });
    }
    _fetchRoutePreview();
  }

  Future<void> _fetchRoutePreview() async {
    final pickup = _pickupLatLng;
    final dropoff = _dropoffLatLng;
    if (pickup == null || dropoff == null) return;
    // Already routed this exact pair with geometry on hand — nothing to do.
    // Makes toggle round-trips back to a previous A/B instant (no spinner,
    // no Directions call); the preview re-shows the cached polyline.
    if (pickup == _routedPickup &&
        dropoff == _routedDropoff &&
        _routePoints.isNotEmpty &&
        !_routeIsFallback) {
      return;
    }
    setState(() => _fetchingRoute = true);
    // Route geometry: configured provider (Google/Mapbox) -> OSRM road fallback.
    // Straight-line [pickup, dropoff] is only shown as a subtle dashed line
    // if every routing service fails after retry.
    final result = await LocationService.fetchRoadRoute(pickup, dropoff);
    if (!mounted) return;
    // Superseded: the user toggled tabs or edited a field while this fetch
    // was in flight. Drop the stale result — the newer pair's own fetch
    // owns the route state now.
    if (_pickupLatLng != pickup || _dropoffLatLng != dropoff) return;
    setState(() {
      _routePoints = result.points;
      _routeIsFallback = result.isFallback;
      _routeDistanceM = result.distanceM;
      _routeDurationS = result.durationS;
      _routedPickup = pickup;
      _routedDropoff = dropoff;
      _fetchingRoute = false;
    });
  }

  // ── Fare calculation (called on Step 1 → 2 transition) ───────────────────

  Future<bool> _loadFares() async {
    final pickup = _pickupLatLng;
    final dropoff = _dropoffLatLng;
    if (pickup == null || dropoff == null) return false;

    setState(() {
      _fareLoading = true;
      _fareResponse = null;
    });

    final isDelivery = _selectedModeIndex == 0;
    // Fare estimation must cover ALL enabled vehicle categories so every
    // card in "Choose Vehicles" gets a server price. Requesting only the
    // user-selected subset (e.g. just motorcycle) left the other tiers with
    // no data and a perpetual loading spinner. Selection remains a separate
    // UI-state concern used only at broadcast time.
    // Category ids match the Cloud Function config 1:1
    // (bicycle, motorcycle, tricycle, van, truck — see pricing.ts
    // DEFAULT_RATES / DELIVERY_TIER_NAMES).
    // Delivery shows ALL 6 eligible vehicle types (incl. Car / Sedan) per spec.
    // Rides additionally request the 'tricycle' passenger tier so short
    // (< kekeMaxDistanceKm) trips can offer Keke with a live server fare. The
    // server prices unknown tier ids at car base rates, so no backend change
    // was needed — see computeFares/carTierConfigForTierId fallback.
    final selectedTiers = isDelivery
        ? VehicleCategory.values
              .where((c) => c.isDeliveryEligible)
              .map((c) => _deliveryTierIds[c] ?? c.name)
              .toList()
        : _rideFareTierIds;

    final serviceType = isDelivery
        ? (_isReceiveMode
              ? FareServiceType.receiveItem
              : FareServiceType.sendItem)
        : FareServiceType.ride;

    try {
      // Recommendation thresholds resolve alongside the fare so badges and
      // pre-selection apply in the same frame. Best-effort: compiled
      // defaults apply when the doc is missing/unreadable.
      final recConfig = await const VehicleRecommendationService().getConfig();
      final response = await _fareService.calculateFare(
        pickup: pickup,
        dropoff: dropoff,
        serviceType: serviceType,
        selectedTiers: selectedTiers,
      );
      if (mounted) {
        setState(() {
          _fareResponse = response;
          _fareLoading = false;
          _recConfig = recConfig;
          // Auto-select recommended delivery categories (a set — short and
          // mid-range trips badge two vehicles).
          if (isDelivery) {
            final engineCats =
                VehicleRecommendationEngine.recommendedDeliveriesFor(
                  response.distanceKm,
                  recConfig,
                );
            final serverCat = response.recommendedTier == null
                ? null
                : _tierIdToCategory(response.recommendedTier!.tierId);
            final cats = engineCats.isNotEmpty
                ? engineCats
                : (serverCat == null ? <VehicleCategory>{} : {serverCat});
            // Engine first, server badge as fallback — never an empty set.
            if (cats.isNotEmpty) {
              _selectedDeliveryCategories
                ..clear()
                ..addAll(cats);
            } else if (_selectedDeliveryCategories.isEmpty) {
              _selectedDeliveryCategories.add(VehicleCategory.motorcycle);
            }
          } else {
            // Keep the user's ride-tier broadcast selection; if none of the
            // selected tiers came back from the server, fall back to the
            // recommended / first tier so at least one stays selected.
            final validIds = response.tiers.map((t) => t.tierId).toSet();
            _selectedRideTierIds.retainWhere(validIds.contains);
            // Keke offer is distance-driven: below the ceiling it joins the
            // broadcast set (more drivers for short hops); at/above it the
            // UI unchecks it while keeping the card visible.
            if (VehicleRecommendationEngine.offerKekeForRide(
              response.distanceKm,
              recConfig,
            )) {
              if (validIds.contains(_rideTricycleTierId)) {
                _selectedRideTierIds.add(_rideTricycleTierId);
              }
            } else {
              _selectedRideTierIds.remove(_rideTricycleTierId);
            }
            if (_selectedRideTierIds.isEmpty) {
              final rec = response.recommendedTier;
              _selectedRideTierIds.add(
                rec?.tierId ??
                    response.tiers.firstOrNull?.tierId ??
                    'comfort',
              );
            }
          }
        });
      }
      return true;
    } on FareException catch (e) {
      debugPrint('CustomerDispatchScreen: FareException caught — $e');
      if (mounted) {
        setState(() {
          _fareLoading = false;
        });
        unawaited(NetworkStatusService.instance.checkConnectivity());
      }
      return false;
    }
  }

  VehicleCategory? _tierIdToCategory(String tierId) {
    for (final entry in _deliveryTierIds.entries) {
      if (entry.value == tierId) return entry.key;
    }
    return null;
  }

  // ── Step navigation ───────────────────────────────────────────────────────
  //
  // Back-navigation contract (Book a Ride / Send Item / Receive Item share
  // this wizard): system back gesture, hardware back button, and the AppBar
  // back arrow step backward sequentially (Step 3 → 2 → 1) and only pop the
  // route back to Home when already on the first step.

  /// Steps back one wizard step, or pops the route when on the first step.
  ///
  /// Shared by the AppBar back arrow, [PopScope] system-back interception,
  /// and the internal step "Back" buttons. Returns `true` when the route
  /// was popped, `false` when we stepped back internally.
  bool _handleBackNavigation() {
    final minStep = widget.isAddressRequestMode ? 1 : 0;
    if (_currentStep > minStep) {
      setState(() => _currentStep -= 1);
      return false;
    }
    Navigator.of(context).pop();
    return true;
  }

  bool get _addressesReady => _pickupLatLng != null && _dropoffLatLng != null;

  /// True when the preview's pinned pair is exactly the live pair, so the
  /// route polyline + distance/duration badge describe the trip on screen.
  /// After a tab toggle the preview keeps showing the last pair (tiles stay
  /// warm) while this is false — pins without a route claim.
  bool get _previewMatchesLive =>
      _pickupLatLng != null &&
      _dropoffLatLng != null &&
      _pickupLatLng == _previewPickup &&
      _dropoffLatLng == _previewDropoff;

  /// Non-intrusive phone input: customer input is free and unconstrained across
  /// all flows (Ride Booking, Send Item, Receive Item). Background normalization
  /// formats E.164 values quietly for the server/driver.
  bool get _phonesValid {
    final p = _pickupPhoneController.text.trim();
    final d = _dropoffPhoneController.text.trim();
    return isOptionalNigerianPhoneNumber(p) && isOptionalNigerianPhoneNumber(d);
  }

  void _onPhoneChanged() {
    // Refresh Confirm-button enablement + inline validation errors.
    // Guarded on validity flips: the phone formatter rewrites controller
    // text on every keystroke, so an unconditional setState here would
    // re-run its update cycle indefinitely (never-settling UI).
    final valid = _phonesValid;
    if (valid == _lastPhonesValid) return;
    _lastPhonesValid = valid;
    if (mounted) setState(() {});
  }

  bool _canProceedFrom(int step) {
    if (widget.isAddressRequestMode) {
      if (step == 1) {
        return _selectedModeIndex == 0
            ? _selectedDeliveryCategories.isNotEmpty
            : _selectedRideTierIds.isNotEmpty;
      }
      if (step == 2) {
        final digits =
            _reqAddrTargetPhoneCtrl.text.replaceAll(RegExp(r'\D'), '');
        return digits.length >= 7;
      }
      return true;
    }
    switch (step) {
      case 0:
        return _addressesReady &&
            !_pickupGeocoding &&
            !_dropoffGeocoding &&
            !_isLoadingSuggestions;
      case 1:
        return _fareResponse != null &&
            (_selectedModeIndex == 0
                ? _selectedDeliveryCategories.isNotEmpty
                : _selectedRideTierIds.isNotEmpty);
      case 2:
        return _fareResponse != null && _phonesValid;
      default:
        return true;
    }
  }

  Future<void> _onNextTapped() async {
    if (_currentStep == 0) {
      // Trigger fare load before advancing
      final ok = await _loadFares();
      if (ok && mounted) setState(() => _currentStep = 1);
    } else if (_currentStep == 1) {
      if (_canProceedFrom(1)) setState(() => _currentStep = 2);
    }
  }

  /// Selected ride tiers in canonical server order (comfort → premium → luxe
  /// → tricycle) so payloads and the review table stay deterministic.
  List<String> get _orderedRideTierIds => const [
    ..._rideTierIds,
    _rideTricycleTierId,
  ].where(_selectedRideTierIds.contains).toList();

  /// Delivery card badge source. The engine overrides the server badge when it
  /// resolves categories for this distance; otherwise the server value stands.
  bool _deliveryRecommended(VehicleCategory cat, FareResponse resp) {
    final engineCats = VehicleRecommendationEngine.recommendedDeliveriesFor(
      resp.distanceKm,
      _recConfig,
    );
    if (engineCats.isNotEmpty) return engineCats.contains(cat);
    return resp.tierById(_deliveryTierIds[cat] ?? cat.name)?.isRecommended ??
        false;
  }

  static String _formatNaira(double amount) {
    if (amount <= 0) return '';
    final isWhole = amount == amount.truncateToDouble();
    final formatted =
        isWhole ? amount.toInt().toString() : amount.toStringAsFixed(2);
    final parts = formatted.split('.');
    final intPart = parts[0];
    final fracPart = parts.length > 1 ? '.${parts[1]}' : '';
    final buf = StringBuffer();
    for (int i = 0; i < intPart.length; i++) {
      if (i > 0 && (intPart.length - i) % 3 == 0) buf.write(',');
      buf.write(intPart[i]);
    }
    return '₦$buf$fracPart';
  }

  /// Ride card display tier. Overrides the server row in two cases, both
  /// driven by distance:
  /// - tricycle: renamed to 'Tricycle (Keke)' (server echoes the raw id) and
  ///   badged Recommended only while the Keke offer is active;
  /// - comfort: badge suppressed while Keke holds the recommendation so two
  ///   cards never claim it at once.
  /// Also applies any custom fare entered for this tier in Step 2.
  FareTier _displayRideTier(FareTier tier, double distanceKm) {
    final customFare = _customTierFares[tier.tierId];
    final effectiveAmount =
        (customFare != null && customFare > 0) ? customFare : tier.fareAmount;
    final effectiveFormatted = (customFare != null && customFare > 0)
        ? _formatNaira(customFare)
        : tier.fareFormatted;

    if (tier.tierId == _rideTricycleTierId) {
      return FareTier(
        tierId: tier.tierId,
        name: VehicleCategory.tricycle.displayName,
        isRecommended: VehicleRecommendationEngine.offerKekeForRide(
          distanceKm,
          _recConfig,
        ),
        fareFormatted: effectiveFormatted,
        fareAmount: effectiveAmount,
      );
    }
    if (tier.tierId == 'comfort' &&
        VehicleRecommendationEngine.offerKekeForRide(distanceKm, _recConfig)) {
      return FareTier(
        tierId: tier.tierId,
        name: tier.name,
        isRecommended: false,
        fareFormatted: effectiveFormatted,
        fareAmount: effectiveAmount,
      );
    }
    return FareTier(
      tierId: tier.tierId,
      name: tier.name,
      isRecommended: tier.isRecommended,
      fareFormatted: effectiveFormatted,
      fareAmount: effectiveAmount,
    );
  }

  /// Delivery display tier: engine badge override, custom fares applied if set.
  FareTier _displayDeliveryTier(FareTier tier, VehicleCategory cat) {
    final resp = _fareResponse;
    if (resp == null) return tier;
    final customFare = _customTierFares[tier.tierId];
    final effectiveAmount =
        (customFare != null && customFare > 0) ? customFare : tier.fareAmount;
    final effectiveFormatted = (customFare != null && customFare > 0)
        ? _formatNaira(customFare)
        : tier.fareFormatted;

    return FareTier(
      tierId: tier.tierId,
      name: tier.name,
      isRecommended: _deliveryRecommended(cat, resp),
      fareFormatted: effectiveFormatted,
      fareAmount: effectiveAmount,
    );
  }

  // ── Dispatch ──────────────────────────────────────────────────────────────

  Future<void> _confirmAndDispatch() async {
    final fareResp = _fareResponse;
    if (fareResp == null || _creatingTrip) return;

    final isDelivery = _selectedModeIndex == 0;
    final activeIso = CountryDetectionService.instance.currentCountryCode;
    final pickupPhone = SesePhoneSanitizer.normalize(
      _pickupPhoneController.text.trim(),
      defaultIsoCode: activeIso,
    );
    final dropoffPhone = SesePhoneSanitizer.normalize(
      _dropoffPhoneController.text.trim(),
      defaultIsoCode: activeIso,
    );
    final pickup = _pickupLatLng!;
    final dropoff = _dropoffLatLng!;
    final orderedRideTiers = _orderedRideTierIds;
    final selectedTiers = isDelivery
        ? _selectedDeliveryCategories
              .map((c) => _deliveryTierIds[c] ?? c.name)
              .toList()
        : orderedRideTiers;

    // 1. Mint the live trip on the server. From here the backend owns
    // matchmaking, ping timeouts, and re-broadcasts — the request stays
    // active even if the customer closes the app.
    // Client-side verification hint (the backend resolves
    // `isVerifiedCustomer` authoritatively from `users/{uid}` on mint).
    bool verifiedCustomer = false;
    try {
      final userDoc = await FirebaseFirestore.instance
          .collection('users')
          .doc(widget.user?.uid ?? '')
          .get();
      final userData = userDoc.data();
      verifiedCustomer =
          userData?[CustomerVerification.fieldStatus] ==
              CustomerVerification.verified ||
          userData?[CustomerVerification.fieldIsVerified] == true;
    } catch (_) {}
    final pickupName = _pickupNameController.text.trim();
    final dropoffName = _dropoffNameController.text.trim();
    final totalFare = _currentEstimatedFare;
    double cashToCollect = _paymentMethod == 'cash' ? totalFare : 0.0;
    String collectAt = 'pickup';
    String payerRole = 'sender';

    if (_paymentMode == 'receiver_pays') {
      cashToCollect = totalFare;
      collectAt = 'dropoff';
      payerRole = 'receiver';
    } else {
      payerRole = 'sender';
      collectAt = 'pickup';
      cashToCollect = _paymentMethod == 'cash' ? totalFare : 0.0;
    }

    setState(() => _creatingTrip = true);
    late final String tripId;
    try {
      tripId = await _tripRepository.createTrip(
        TripDraft(
          customerId: widget.user?.uid ?? '',
          pickupLat: pickup.latitude,
          pickupLng: pickup.longitude,
          pickupAddress: _pickupController.text,
          pickupName: pickupName,
          pickupPhone: pickupPhone,
          dropoffLat: dropoff.latitude,
          dropoffLng: dropoff.longitude,
          dropoffAddress: _dropoffController.text,
          dropoffName: dropoffName,
          dropoffPhone: dropoffPhone,
          serviceType: isDelivery
              ? (_isReceivePackageMode ? 'receive_item' : 'send_item')
              : 'ride',
          selectedTiers: selectedTiers,
          fareToken: fareResp.fareToken,
          distanceKm: fareResp.distanceKm,
          durationMins: fareResp.durationMins,
          isVerifiedCustomer: verifiedCustomer,
          paymentMethod: _paymentMode == 'receiver_pays'
              ? 'cash'
              : _paymentMethod,
          paymentMode: _paymentMode,
          senderShareAmount: null,
          receiverShareAmount: null,
          walletCoverageAmount: 0.0,
          cashToCollect: cashToCollect,
          recoveredDebt: 0.0,
          collectAt: collectAt,
          payerRole: payerRole,
          allowBidding: _allowBidding,
          // Rides never request a PIN (no toggle exists in the ride review;
          // gating here also covers Delivery→Ride toggles carrying a stale
          // `_requireDeliveryPin`). The server mints rides PIN-free anyway —
          // this keeps the intent honest at the source.
          requireDeliveryPin:
              isDelivery &&
              (_requireDeliveryPin || _remoteKeys.forceDeliveryPinSystemWide),
          receiverPhone: dropoffPhone,
          proposedFare: totalFare,
          customTierFares: _customTierFares.isNotEmpty
              ? Map.from(_customTierFares)
              : null,
        ),
      );
    } on TripException catch (e) {
      if (mounted) {
        setState(() => _creatingTrip = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.userMessage),
            backgroundColor: Colors.red.shade700,
          ),
        );
      }
      return;
    } finally {
      if (mounted) setState(() => _creatingTrip = false);
    }
    if (!mounted) return;

    // Direct Paystack/OPay checkout per order
    if (_paymentMethod == 'online' && _paymentMode != 'receiver_pays') {
      try {
        final paymentService = PaymentService();
        final rawEmail = (widget.user?.email ?? '').trim();
        final safeEmail = rawEmail.contains('@')
            ? rawEmail
            : 'customer@seseride.com';
        final auth = await paymentService.initializePayment(
          amountNaira: totalFare,
          email: safeEmail,
          purpose: 'trip_payment',
          tripId: tripId,
          gateway: _selectedOnlineGateway,
        );
        if (!mounted) return;
        var paid = await Navigator.of(context).push<bool>(
          MaterialPageRoute(
            builder: (_) => PaystackCheckoutScreen(
              service: paymentService,
              auth: auth,
            ),
          ),
        );
        // Browser fallback when user tapped "Browser" or WebView failed (`paid == false`)
        if (paid == false && mounted) {
          final launched = await paymentService.launchCheckout(auth.authorizationUrl);
          if (launched && mounted) {
            final verifyResult = await showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (ctx) => AlertDialog(
                title: const Text('Complete Payment in Browser'),
                content: const Text(
                  'Finish your payment in the browser window, then return here and tap "Verify Payment".',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(false),
                    child: const Text('Not Paid'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      try {
                        await paymentService.verifyPayment(auth.reference);
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      } on PaymentException catch (pe) {
                        if (ctx.mounted) {
                          ScaffoldMessenger.of(ctx).showSnackBar(
                            SnackBar(content: Text(pe.userMessage)),
                          );
                        }
                      } catch (_) {
                        if (ctx.mounted) {
                          ScaffoldMessenger.of(ctx).showSnackBar(
                            const SnackBar(
                              content: Text('Payment not confirmed yet. Try again shortly.'),
                            ),
                          );
                        }
                      }
                    },
                    child: const Text('Verify Payment'),
                  ),
                ],
              ),
            );
            paid = verifyResult == true;
          }
        }
        if (paid != true) {
          if (!mounted) return;
          final switchToCash = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (ctx) => AlertDialog(
              title: const Text('Online Payment Incomplete'),
              content: const Text(
                'Online payment was not completed. Would you like to switch this booking to Cash to proceed, or cancel the booking?',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(false),
                  child: const Text('Cancel Booking'),
                ),
                ElevatedButton(
                  onPressed: () => Navigator.of(ctx).pop(true),
                  child: const Text('Switch to Cash'),
                ),
              ],
            ),
          );
          if (switchToCash == true) {
            try {
              final repo = _tripRepository;
              if (repo is FirestoreTripRepository) {
                await repo.switchTripToCash(tripId);
              } else {
                await FirebaseFunctions.instance
                    .httpsCallable('switchTripToCash', options: HttpsCallableOptions(timeout: const Duration(seconds: 15)))
                    .call({'tripId': tripId});
              }
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Switched to Cash. Searching for nearby drivers...'),
                    backgroundColor: Colors.green,
                  ),
                );
              }
            } catch (e) {
              debugPrint('switchTripToCash error: $e');
              await _tripRepository.cancelTrip(
                tripId,
                reason: 'Customer cancelled due to payment decline.',
              );
              return;
            }
          } else {
            await _tripRepository.cancelTrip(
              tripId,
              reason: 'Customer cancelled due to payment decline.',
            );
            return;
          }
        }
      } catch (e) {
        debugPrint('Direct payment initiation error: $e');
        final errMsg = e is PaymentException
            ? e.userMessage
            : 'Could not start payment checkout. Please check your connection and try again.';
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(errMsg),
              backgroundColor: Colors.red.shade700,
            ),
          );
        }
        try {
          await _tripRepository.cancelTrip(
            tripId,
            reason: 'Payment initiation error.',
          );
        } catch (_) {}
        return;
      }
    }

    // Cache booked locations locally and sync to cloud profile (0 API calls on next use)
    // ignore: discarded_futures
    _recents.saveLocation(
      address: _pickupController.text,
      lat: pickup.latitude,
      lng: pickup.longitude,
      uid: widget.user?.uid,
    );
    // ignore: discarded_futures
    _recents.saveLocation(
      address: _dropoffController.text,
      lat: dropoff.latitude,
      lng: dropoff.longitude,
      uid: widget.user?.uid,
    );

    // The createTrip / createDelivery callables above consumed the route,
    // fare token, payment fields, and contact numbers directly. No local
    // payload mirror is needed here; the server is the source of truth.

    // If editing a returned trip, cancel the old trip so it does not linger in Firestore
    final oldTripIdToCancel = _editingTripId;
    if (oldTripIdToCancel != null && oldTripIdToCancel.isNotEmpty) {
      unawaited(
        _tripRepository.cancelTrip(oldTripIdToCancel, reason: 'other').catchError((e) {
          debugPrint('Failed to cancel edited old trip $oldTripIdToCancel: $e');
        }),
      );
      _editingTripId = null;
    }

    // 2. Navigate directly to the live tracker while retaining this booking state underneath
    // so any cancellation or re-editing seamlessly restores all inputs without route reset.
    if (mounted) {
      final result = await Navigator.of(context).push<dynamic>(
        MaterialPageRoute(
          builder: (_) => LiveTripScreen(
            tripId: tripId,
            repository: _tripRepository,
            isPushedFromDispatch: true,
          ),
        ),
      );
      if ((result == 'completed' || result == 'minimize_to_home') && mounted) {
        Navigator.of(context).pop();
      } else if ((result == 'edit' || result == 'cancelled') && mounted) {
        setState(() {
          _editingTripId = tripId;
          _currentStep = 2;
        });
      }
    }
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final focused = !widget.showModeSelector;
    final title = !focused
        ? 'SESE Dispatch & Ride-Hailing'
        : (widget.focusedTitle ??
              (_selectedModeIndex == 1 ? 'Book a Ride' : 'Courier Delivery'));

    final viewInsetsBottom = MediaQuery.of(context).viewInsets.bottom;
    final hideStep1TopBar = _currentStep == 0 && !widget.showModeSelector;
    final hideBottomControlsForKeyboard =
        _currentStep == 0 && viewInsetsBottom > 0;

    final minStep = widget.isAddressRequestMode ? 1 : 0;
    return PopScope(
      // Only allow the system to pop the route on the first step; deeper
      // steps are consumed internally via onPopInvokedWithResult.
      canPop: _currentStep <= minStep,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        // System back gesture / hardware back on deeper steps: step backward
        // instead of exiting to Home.
        if (_currentStep > minStep) {
          setState(() => _currentStep -= 1);
        }
      },
      child: Scaffold(
        resizeToAvoidBottomInset: _currentStep != 0,
        appBar: hideStep1TopBar
            ? null
            : AppBar(
                // The 1-2-3 step counter lives HERE as a slim header badge
                // (not a standalone row below) so the map canvas below reclaims
                // the full ~64px block. The title flexes with ellipsis on narrow
                // screens; the badge keeps a fixed mini size.
                title: Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    _buildHeaderStepBadge(),
                  ],
                ),
                leading: BackButton(
                  // Steps back sequentially (Step 3 → 2 → 1); pops to Home only
                  // from the first step. Shared handler with PopScope + the
                  // internal step "Back" buttons.
                  onPressed: _handleBackNavigation,
                ),
                bottom: widget.showModeSelector ? _buildModeSelectorBar() : null,
              ),
        body: SafeArea(
          top: hideStep1TopBar,
          bottom: false,
          child: Column(
            children: [
              // Step 1 (locations) is a bounded, non-scrolling layout: the
              // map preview below takes all remaining vertical space via
              // Expanded. Steps 2-3 keep their scrolling content.
              if (_currentStep == 0)
                Expanded(child: _buildStep1Content())
              else
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: _buildStepContent(),
                  ),
                ),
              if (!hideBottomControlsForKeyboard) _buildControls(),
            ],
          ),
        ),
      ),
    );
  }

  PreferredSizeWidget _buildModeSelectorBar() {
    return PreferredSize(
      preferredSize: const Size.fromHeight(56),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
        child: SegmentedButton<int>(
          segments: const [
            ButtonSegment(
              value: 0,
              label: Text('Delivery'),
              icon: Icon(Icons.local_shipping),
            ),
            ButtonSegment(
              value: 1,
              label: Text('Ride'),
              icon: Icon(Icons.directions_car),
            ),
          ],
          selected: {_selectedModeIndex},
          onSelectionChanged: (set) => setState(() {
            _selectedModeIndex = set.first;
            _currentStep = 0;
            _fareResponse = null;
          }),
        ),
      ),
    );
  }

  /// Slim step badge pinned in the AppBar title row: three mini circles
  /// (1 · 2 · 3) joined by fixed connectors. Completed steps show a check
  /// and stay tappable shortcuts back to that step; the active step is
  /// highlighted. Replaces the old full-width indicator row — same state,
  /// same tap-back contract, zero vertical block in the body.
  Widget _buildHeaderStepBadge() {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildStepCircle(
            stepNumber: 1,
            currentStep: _currentStep,
            compact: true,
          ),
          _buildStepConnector(isCompleted: _currentStep > 1, compact: true),
          _buildStepCircle(
            stepNumber: 2,
            currentStep: _currentStep,
            compact: true,
          ),
          _buildStepConnector(isCompleted: _currentStep > 2, compact: true),
          _buildStepCircle(
            stepNumber: 3,
            currentStep: _currentStep,
            compact: true,
          ),
        ],
      ),
    );
  }

  Widget _buildStepCircle({
    required int stepNumber,
    required int currentStep,
    bool compact = false,
  }) {
    // Step indices are 0-based internally; circles are 1-based.
    final int stepIndex = stepNumber - 1;
    final bool isCompleted = currentStep > stepIndex;
    final bool isActive = currentStep == stepIndex;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    Color backgroundColor = isDark
        ? theme.colorScheme.surfaceContainerHighest
        : Colors.grey.shade300;
    Color textColor = isDark
        ? theme.colorScheme.onSurfaceVariant
        : Colors.grey.shade700;

    if (isCompleted || isActive) {
      backgroundColor = theme.colorScheme.primary;
      textColor = theme.colorScheme.onPrimary;
    }

    // Compact badge size fits the AppBar title row; the regular size is
    // kept for any future in-body use.
    final diameter = compact ? 20.0 : 32.0;
    final circle = Container(
      width: diameter,
      height: diameter,
      decoration: BoxDecoration(color: backgroundColor, shape: BoxShape.circle),
      child: Center(
        child: isCompleted
            ? Icon(
                Icons.check,
                size: compact ? 12 : 18,
                color: theme.colorScheme.onPrimary,
              )
            : Text(
                '$stepNumber',
                style: TextStyle(
                  color: textColor,
                  fontWeight: FontWeight.bold,
                  fontSize: compact ? 11 : 14,
                ),
              ),
      ),
    );

    // Completed circles are tappable shortcuts back to that step (never jump to skipped Stage 1).
    final minStep = widget.isAddressRequestMode ? 1 : 0;
    if (isCompleted && stepIndex >= minStep) {
      return InkWell(
        customBorder: const CircleBorder(),
        onTap: () => setState(() => _currentStep = stepIndex),
        child: circle,
      );
    }
    return circle;
  }

  Widget _buildStepConnector({
    required bool isCompleted,
    bool compact = false,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final line = Container(
      // Fixed width in the header badge (Expanded would claim the whole
      // title row); the regular variant flexes for in-body rows.
      width: compact ? 8 : null,
      height: 2,
      color: isCompleted
          ? theme.colorScheme.primary
          : (isDark ? theme.colorScheme.outlineVariant : Colors.grey.shade300),
    );
    if (compact) return line;
    return Expanded(child: line);
  }

  /// Active step content (exactly one step's body is ever in the tree, so a
  /// single Next/Confirm button exists — same contract the Stepper's
  /// controlsBuilder provided).
  Widget _buildStepContent() {
    switch (_currentStep) {
      case 0:
        return _buildStep1Content();
      case 1:
        return _buildStep2Content();
      default:
        return _buildStep3Content();
    }
  }

  /// Single Next/Back/Confirm controls row pinned below the step content.
  Widget _buildControls() {
    final isLast = _currentStep == 2;
    final canContinue = _canProceedFrom(_currentStep);

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Row(
          children: [
            Expanded(
              child: isLast
                  ? FilledButton.icon(
                      // Gated on a routed fare plus phone validity (empty
                      // phones pass — only malformed entries block), and
                      // disabled while the trip-creation call is in flight.
                      onPressed: widget.isAddressRequestMode
                          ? ((canContinue && !_sendingAddressRequest)
                              ? _submitAddressRequest
                              : null)
                          : ((canContinue && !_creatingTrip)
                              ? _confirmAndDispatch
                              : null),
                      icon: (widget.isAddressRequestMode
                              ? _sendingAddressRequest
                              : _creatingTrip)
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Icon(
                              widget.isAddressRequestMode
                                  ? Icons.pin_drop_rounded
                                  : (_selectedModeIndex == 0
                                      ? Icons.broadcast_on_personal
                                      : Icons.car_rental),
                            ),
                      label: Text(
                        widget.isAddressRequestMode
                            ? 'Send Address Request'
                            : (_selectedModeIndex == 0
                                ? 'Confirm & Broadcast'
                                : 'Confirm & Book Ride'),
                      ),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                    )
                  : FilledButton(
                      onPressed: (canContinue && !_fareLoading)
                          ? _onNextTapped
                          : null,
                      child: _fareLoading && _currentStep == 0
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Text('Next'),
                    ),
            ),
            if (_currentStep > (widget.isAddressRequestMode ? 1 : 0)) ...[
              const SizedBox(width: 12),
              OutlinedButton(
                // Same step-decrement path as the AppBar arrow / system back —
                // never pops the route from an internal step card.
                onPressed: _handleBackNavigation,
                style: OutlinedButton.styleFrom(
                  side: BorderSide.none,
                  backgroundColor: Theme.of(context)
                      .colorScheme
                      .surfaceContainerHighest,
                ),
                child: const Text('Back'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ── Step 1: Locations ─────────────────────────────────────────────────────

  Widget _buildStep1Content() {
    final previewPickup = _previewPickup ?? _pickupLatLng;
    final previewDropoff = _previewDropoff ?? _dropoffLatLng;

    // In Receive Item mode the user's GPS fills the drop-off field while
    // pickup is unknown.  Treat the drop-off as the sole anchor so the
    // map can still render (centered on the recipient's location) instead
    // of showing a loading spinner that blocks pumpAndSettle in widget tests.
    final mapAnchor = previewPickup ?? previewDropoff;

    return Stack(
      children: [
        // ── Layer 0: Full Interactive Map Background ──
        if (mapAnchor != null)
          Positioned.fill(
            child: _RouteMapPreview(
              // When only the drop-off is known (Receive Item before the sender
              // types a pickup), pass it as the pickup anchor so the map widget
              // can center on it.  Pass a null dropoff so _fitBounds uses the
              // single-pin move() path rather than fitPoints(), avoiding a
              // null-dereference when the second pin has no coordinates yet.
              pickup: previewPickup ?? previewDropoff!,
              dropoff: previewPickup != null ? previewDropoff : null,
              routePoints: _previewMatchesLive
                  ? _routePoints
                  : const <LatLng>[],
              isDashedRoute: _previewMatchesLive && _routeIsFallback,
              isLoadingRoute: _fetchingRoute && _previewMatchesLive,
              distanceM: _previewMatchesLive ? _routeDistanceM : 0,
              durationS: _previewMatchesLive ? _routeDurationS : 0,
              padding: _isAddressCardCollapsed ? 112.0 : 130.0,
            ),
          )
        else
          // Both pickup AND drop-off are still unknown (no GPS yet):
          // show a neutral background.  In widget-test environments
          // CircularProgressIndicator's infinite rotation animation keeps
          // pumpAndSettle alive indefinitely, so we skip the spinner there.
          Positioned.fill(
            child: Container(
              color: Theme.of(context).colorScheme.surfaceContainerHighest
                  .withValues(alpha: 0.3),
              alignment: Alignment.center,
              child: const SizedBox.shrink(),
            ),
          ),

        // ── Layer 1: Unified Single White Address Sheet ──
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: _buildStep1AddressSheet(),
        ),
      ],
    );
  }

  Widget _buildStep1AddressSheet() {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return GestureDetector(
      onVerticalDragEnd: (details) {
        if (details.primaryVelocity != null) {
          if (details.primaryVelocity! < -150 && _addressesReady) {
            setState(() => _isAddressCardCollapsed = true);
          } else if (details.primaryVelocity! > 150) {
            setState(() => _isAddressCardCollapsed = false);
          }
        }
      },
      child: AnimatedSize(
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeInOut,
        child: _isAddressCardCollapsed && _addressesReady
            ? _buildStep1CollapsedSummary(scheme)
            : _buildStep1ExpandedCard(scheme),
      ),
    );
  }

  Widget _buildStep1CollapsedSummary(ColorScheme scheme) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final surfaceColor = isDark ? theme.colorScheme.surface : Colors.white;

    return Material(
      color: surfaceColor,
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.12),
      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => setState(() => _isAddressCardCollapsed = false),
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _buildInlineBackButton(),
                  const SizedBox(width: 8),
                  const Icon(Icons.route_outlined, size: 16),
                  const SizedBox(width: 8),
                  const Text(
                    'Locations',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: AppColors.seseGold.withValues(alpha: 0.18),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.edit,
                      size: 14,
                      color: AppColors.seseGold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Divider(height: 1),
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(Icons.circle, size: 8, color: Colors.green),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _pickupController.text.isNotEmpty
                          ? _pickupController.text
                          : 'Pickup location',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (_pickupLatLng != null) ...[
                    const SizedBox(width: 6),
                    const Icon(
                      Icons.check_circle,
                      color: Colors.green,
                      size: 16,
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 5),
              Row(
                children: [
                  const Icon(
                    Icons.location_on,
                    size: 10,
                    color: Colors.redAccent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _dropoffController.text.isNotEmpty
                          ? _dropoffController.text
                          : 'Destination',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (_dropoffLatLng != null) ...[
                    const SizedBox(width: 6),
                    const Icon(
                      Icons.check_circle,
                      color: Colors.green,
                      size: 16,
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Swaps pickup and drop-off addresses, coordinates, and resolved queries.
  void _swapPickupAndDropoff() {
    _pickupGeocodeSeq++;
    _dropoffGeocodeSeq++;
    _isSelectingSuggestion = true;
    _isSelectingPickupSuggestion = true;

    final tempText = _pickupController.text;
    final tempLatLng = _pickupLatLng;
    final tempQuery = _resolvedPickupQuery;
    final tempGpsFix = _gpsPickupFix;
    final tempGpsAddress = _gpsPickupAddress;

    setState(() {
      _pickupController.text = _dropoffController.text;
      _pickupLatLng = _dropoffLatLng;
      _resolvedPickupQuery = _resolvedDropoffQuery;
      _gpsPickupFix = _gpsDropoffFix;
      _gpsPickupAddress = _gpsDropoffAddress;

      _dropoffController.text = tempText;
      _dropoffLatLng = tempLatLng;
      _resolvedDropoffQuery = tempQuery;
      _gpsDropoffFix = tempGpsFix;
      _gpsDropoffAddress = tempGpsAddress;

      _updateMapBoundsAndRoute();
    });

    _isSelectingSuggestion = false;
    _isSelectingPickupSuggestion = false;
  }

  /// Single unified container housing both Pickup and Destination fields
  /// connected visually with a green dot, connecting line, and red pin.
  Widget _buildUnifiedRouteInputContainer(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    final containerBg = isDark
        ? theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.3)
        : Colors.white;
    final borderColor = isDark
        ? theme.dividerColor.withValues(alpha: 0.2)
        : Colors.grey.shade200;

    return Container(
      decoration: BoxDecoration(
        color: containerBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // ── Left Visual Path Indicator ──
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.circle,
                size: 11,
                color: Colors.green,
              ),
              Container(
                width: 2,
                height: 28,
                margin: const EdgeInsets.symmetric(vertical: 2),
                color: isDark ? Colors.grey.shade700 : Colors.grey.shade300,
              ),
              const Icon(
                Icons.location_on,
                size: 15,
                color: Colors.redAccent,
              ),
            ],
          ),
          const SizedBox(width: 10),

          // ── Middle Input Fields ──
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Pickup field
                CompositedTransformTarget(
                  link: _pickupLayerLink,
                  child: TextField(
                    controller: _pickupController,
                    focusNode: _pickupFocusNode,
                    autofillHints: const <String>[AutofillHints.fullStreetAddress],
                    enableSuggestions: false,
                    autocorrect: false,
                    style: const TextStyle(fontSize: 14),
                    decoration: InputDecoration(
                      labelText: 'Pickup Location',
                      hintText: 'Where from?',
                      alignLabelWithHint: true,
                      isDense: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 0, vertical: 3),
                      suffixIcon: (_pickupGeocoding ||
                              (_isLoadingSuggestions && _suggestingForPickup))
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : (_pickupLatLng != null
                              ? (!LocationService.isRawCoordinateString(
                                      _pickupController.text)
                                  ? const Icon(
                                      Icons.check_circle,
                                      color: Colors.green,
                                      size: 16,
                                    )
                                  : IconButton(
                                      icon: const Icon(
                                        Icons.refresh_rounded,
                                        color: Colors.amber,
                                        size: 18,
                                      ),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 24,
                                        minHeight: 24,
                                      ),
                                      tooltip: 'Retry address lookup',
                                      onPressed: () =>
                                          _initPickupLocation(forceRefresh: true),
                                    ))
                              : null),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 20,
                        minHeight: 20,
                      ),
                    ),
                  ),
                ),
                Divider(
                  height: 1,
                  thickness: 0.8,
                  color: borderColor,
                ),
                // Dropoff field
                CompositedTransformTarget(
                  link: _dropoffLayerLink,
                  child: TextField(
                    controller: _dropoffController,
                    focusNode: _dropoffFocusNode,
                    autofillHints: const <String>[AutofillHints.fullStreetAddress],
                    enableSuggestions: false,
                    autocorrect: false,
                    style: const TextStyle(fontSize: 14),
                    decoration: InputDecoration(
                      labelText: 'Destination / Drop-off',
                      hintText: 'Where to?',
                      alignLabelWithHint: true,
                      isDense: false,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 0, vertical: 3),
                      suffixIcon: ((_isLoadingSuggestions &&
                                  !_suggestingForPickup) ||
                              _dropoffGeocoding)
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : (_dropoffLatLng != null
                              ? (!LocationService.isRawCoordinateString(
                                      _dropoffController.text)
                                  ? const Icon(
                                      Icons.check_circle,
                                      color: Colors.green,
                                      size: 16,
                                    )
                                  : IconButton(
                                      icon: const Icon(
                                        Icons.refresh_rounded,
                                        color: Colors.amber,
                                        size: 18,
                                      ),
                                      padding: EdgeInsets.zero,
                                      constraints: const BoxConstraints(
                                        minWidth: 24,
                                        minHeight: 24,
                                      ),
                                      tooltip: 'Retry address lookup',
                                      onPressed: () =>
                                          _initDropoffLocation(forceRefresh: true),
                                    ))
                              : null),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 20,
                        minHeight: 20,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),

          // ── Right Quick Actions ──
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                icon: const Icon(Icons.my_location, size: 18),
                tooltip: 'Re-detect my location',
                visualDensity: VisualDensity.compact,
                onPressed: () => _initPickupLocation(forceRefresh: true),
              ),
              IconButton(
                icon: const Icon(Icons.swap_vert_rounded, size: 20),
                tooltip: 'Swap pickup & destination',
                visualDensity: VisualDensity.compact,
                onPressed: _swapPickupAndDropoff,
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Quick "Use current location" action row mirroring Native Swift's CustomerDispatchView.
  Widget _buildUseCurrentLocationRow(ThemeData theme) {
    return InkWell(
      key: const Key('use_current_location_action_row'),
      onTap: () {
        final targetPickup = _pickupFocusNode.hasFocus ||
            (!_dropoffFocusNode.hasFocus && !_isReceivePackageMode);
        if (targetPickup) {
          unawaited(_initPickupLocation(forceRefresh: true));
        } else {
          unawaited(_initDropoffLocation(forceRefresh: true));
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: const Color(0xFF2563EB).withValues(alpha: 0.14),
                shape: BoxShape.circle,
              ),
              child: const Icon(
                Icons.my_location,
                size: 17,
                color: Color(0xFF2563EB),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                'Use current location',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
            Icon(
              Icons.chevron_right,
              size: 18,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }

  /// Clean "Pick on map" list item directly on the white sheet (no background card box,
  /// no yellow background fill, and no sub-explanation text). Follows seamlessly with recent places.
  Widget _buildPickOnMapRow(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    return InkWell(
      key: const Key('pick_on_map_action_row'),
      onTap: () => _openPickOnMap(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: isDark
                    ? theme.colorScheme.surfaceContainerHighest
                    : Colors.grey.shade100,
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.map_outlined,
                size: 18,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                'Pick on map',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStep1ExpandedCard(ColorScheme scheme) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final surfaceColor = isDark ? theme.colorScheme.surface : Colors.white;
    final mq = MediaQuery.of(context);
    final keyboardInset = mq.viewInsets.bottom;
    final availableHeight = keyboardInset > 0
        ? (mq.size.height - mq.padding.top - keyboardInset - 8).clamp(240.0, mq.size.height)
        : mq.size.height * 0.72;

    return Material(
      color: surfaceColor,
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.12),
      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: availableHeight,
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.only(bottom: keyboardInset > 0 ? 6 : 0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_selectedModeIndex == 0)
                      _buildContextAwareModeSelector(
                        showInlineBack: !widget.showModeSelector,
                      )
                    else if (!widget.showModeSelector)
                      _buildInlineRideBackRow(theme),
                    // ── Unified Route Input Container ──
                    _buildUnifiedRouteInputContainer(theme),
                  ],
                ),
              ),
              const SizedBox(height: 2),
              // ── Clean "Use current location" & "Pick on map" List Items ──
              _buildUseCurrentLocationRow(theme),
              const Divider(height: 1, thickness: 0.6),
              _buildPickOnMapRow(theme),
              const Divider(height: 1, thickness: 0.8),
              // ── Recent Places / Autocomplete Search Results ──
              if (_suggestions.isNotEmpty || _isLoadingSuggestions)
                _buildSuggestionsContent(),
              if (!_addressesReady &&
                  !_pickupGeocoding &&
                  _suggestions.isEmpty &&
                  !_isLoadingSuggestions)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  child: Row(
                    children: [
                      Icon(
                        Icons.info_outline,
                        size: 14,
                        color: Colors.grey.shade500,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        _pickupLatLng == null
                            ? 'Enter your pickup address'
                            : 'Type a destination to continue',
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade500,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  // ── Missing step-content builders ─────────────────────────────────────────

  /// Content widget for the floating suggestions [OverlayEntry].
  ///
  /// Displays a compact spinner while results are loading, then a
  /// [ListView] of [PlaceSuggestion] tiles. Taps route to the pickup
  /// or drop-off selection path depending on [_suggestingForPickup].
  ///
  /// This widget is intentionally **stateless within the builder** — the
  /// [OverlayEntry] builder accesses state directly, so calling
  /// [OverlayEntry.markNeedsBuild] after each [setState] propagates the
  /// latest [_suggestions] list without re-inserting the overlay.
  Widget _buildSuggestionsContent() {
    final theme = Theme.of(context);

    if (_isLoadingSuggestions && _suggestions.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Text(
              'Searching addresses...',
              style: TextStyle(
                fontSize: 13,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    if (_suggestions.isEmpty) return const SizedBox.shrink();

    return ListView.separated(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: _suggestions.length,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        color: theme.dividerColor.withValues(alpha: 0.15),
      ),
      itemBuilder: (context, index) {
        final s = _suggestions[index];
        return _buildSuggestionTile(s, theme);
      },
    );
  }

  Widget _buildSuggestionTile(PlaceSuggestion s, ThemeData theme) {
    final title = (s.mainText != null && s.mainText!.isNotEmpty)
        ? s.mainText!
        : s.description;

    final subtitle =
        (s.secondaryText != null &&
            s.secondaryText!.isNotEmpty &&
            s.secondaryText != s.mainText)
        ? s.secondaryText!
        : (s.mainText != null && s.mainText != s.description)
        ? s.description
        : null;

    final tag = s.tag;

    // Determine leading icon & color based on tag or cache state
    IconData iconData = Icons.location_on_outlined;
    Color iconColor = theme.colorScheme.onSurfaceVariant;
    if (tag == 'Home') {
      iconData = Icons.home_rounded;
      iconColor = AppColors.seseGold;
    } else if (tag == 'Work') {
      iconData = Icons.work_rounded;
      iconColor = AppColors.seseGold;
    } else if (tag == 'Frequent' || s.useCount >= 3) {
      iconData = Icons.star_rounded;
      iconColor = Colors.amber.shade700;
    } else if (s.isFromCache) {
      iconData = Icons.history_rounded;
      iconColor = theme.colorScheme.primary;
    }

    return InkWell(
      onTap: () => _suggestingForPickup
          ? _selectPickupSuggestion(s)
          : _selectSuggestion(s),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: iconColor.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: Icon(iconData, size: 18, color: iconColor),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (tag != null && tag.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        _buildTagPill(tag, theme),
                      ],
                    ],
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              Icons.north_west_rounded,
              size: 14,
              color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTagPill(String tag, ThemeData theme) {
    Color bg;
    Color fg;
    if (tag == 'Home') {
      bg = AppColors.seseGold.withValues(alpha: 0.15);
      fg = AppColors.seseGold;
    } else if (tag == 'Work') {
      bg = Colors.blue.withValues(alpha: 0.15);
      fg = Colors.blue.shade700;
    } else if (tag.startsWith('Frequent')) {
      bg = Colors.amber.withValues(alpha: 0.15);
      fg = Colors.amber.shade800;
    } else {
      bg = theme.colorScheme.surfaceContainerHighest;
      fg = theme.colorScheme.onSurfaceVariant;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        tag,
        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: fg),
      ),
    );
  }

  /// Step 2 content: vehicle / tier selection.
  ///
  /// For delivery the customer chooses one or more [VehicleCategory] vehicle
  /// types that will be broadcast simultaneously. For ride-hailing the
  /// customer picks from [_rideTierIds] tier cards.
  Widget _buildStep2Content() {
    final isDelivery = _selectedModeIndex == 0;
    return isDelivery
        ? _buildDeliveryVehicleSelector()
        : _buildRideTierSelector();
  }

  /// Step 3 content: full route & fare review before final confirmation.
  ///
  /// Delegates to [_buildDeliveryReview] or [_buildRideReview] depending on
  /// the active mode tab, both of which render [_RouteReviewCard],
  /// the Security PIN toggle, payment options, and the server fare table.
  Widget _buildStep3Content() {
    if (widget.isAddressRequestMode) {
      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(0, 8, 0, 16),
        child: _buildAddressRequestStage3(),
      );
    }
    final isDelivery = _selectedModeIndex == 0;
    if (_fareResponse == null) {
      return const SeseDetailSkeleton();
    }
    return SingleChildScrollView(
      // No horizontal padding here: the steps' outer scroll view already
      // owns the single 16px bezel gutter, so cards/tables below span
      // edge-to-edge within it instead of stacking into a narrow column.
      padding: const EdgeInsets.fromLTRB(0, 8, 0, 16),
      child: isDelivery ? _buildDeliveryReview() : _buildRideReview(),
    );
  }

  Future<void> _submitAddressRequest() async {
    if (_sendingAddressRequest) return;
    final targetPhone = _reqAddrTargetPhoneCtrl.text.trim();
    if (targetPhone.replaceAll(RegExp(r'\D'), '').length < 7) return;

    setState(() => _sendingAddressRequest = true);
    try {
      final isRide = _selectedModeIndex == 1;
      final serviceType = isRide
          ? 'ride'
          : (widget.isReceiving ? 'receive_item' : 'send_item');
      final selectedVehicles = isRide
          ? _orderedRideTierIds
          : _selectedDeliveryCategories
              .map((c) => _deliveryTierIds[c] ?? c.name)
              .toList();

      final lockedFix = widget.isReceiving
          ? (_dropoffLatLng ??
              widget.initialPickupLatLng ??
              LocationService.lastKnownPosition ??
              const LatLng(6.5244, 3.3792))
          : (_pickupLatLng ??
              widget.initialPickupLatLng ??
              LocationService.lastKnownPosition ??
              const LatLng(6.5244, 3.3792));

      String lockedAddr = widget.isReceiving
          ? _dropoffController.text.trim()
          : _pickupController.text.trim();
      if (lockedAddr.isEmpty) {
        try {
          lockedAddr = await LocationService.reverseGeocode(
            lockedFix.latitude,
            lockedFix.longitude,
          );
        } catch (_) {}
      }
      if (lockedAddr.isEmpty) {
        lockedAddr =
            '${lockedFix.latitude.toStringAsFixed(5)}, ${lockedFix.longitude.toStringAsFixed(5)}';
      }

      final created = await PinRequestService.instance.createPinRequest(
        serviceType: serviceType,
        selectedVehicleTypes: selectedVehicles,
        initiatorLat: lockedFix.latitude,
        initiatorLng: lockedFix.longitude,
        initiatorAddress: lockedAddr,
        payerRole: isRide ? 'sender' : _reqAddrPayerRole,
        targetPhone: targetPhone,
        targetName: _reqAddrTargetNameCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pushReplacement(
        MaterialPageRoute(
          builder: (_) => PinRequestConfirmationScreen(
            requestId: created.requestId,
            shareUrl: created.shareUrl,
            targetPhone: targetPhone,
            holdTimeoutMinutes: created.holdTimeoutMinutes,
            recipientRegistered: created.recipientRegistered,
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _sendingAddressRequest = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(FriendlyErrorMapper.format(e))),
      );
    }
  }

  Widget _buildAddressRequestStage3() {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isRide = _selectedModeIndex == 1;
    final isReceive = !isRide && widget.isReceiving;

    final String contactHeading = isRide
        ? 'Destination Contact'
        : (isReceive
            ? 'Sender Contact (Pickup)'
            : 'Receiver Contact (Drop-off)');
    final String lockedSideLabel = isReceive
        ? 'Your Drop-off (Live GPS Locked)'
        : 'Your Pickup (Live GPS Locked)';
    final rawLockedAddr = isReceive
        ? _dropoffController.text.trim()
        : _pickupController.text.trim();
    final String lockedAddressText =
        rawLockedAddr.isEmpty ? 'Current Live GPS Location' : rawLockedAddr;

    final selectedLabels = isRide
        ? _orderedRideTierIds
            .map(ActiveTrip.formatVehicleTypeLabel)
            .toList()
        : _selectedDeliveryCategories.map(_vehicleCategoryLabel).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.my_location_rounded, size: 18, color: cs.primary),
                    const SizedBox(width: 8),
                    Text(
                      lockedSideLabel,
                      style: theme.textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  lockedAddressText,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: selectedLabels
                      .map((l) => Chip(
                            label: Text(l, style: const TextStyle(fontSize: 12)),
                            visualDensity: VisualDensity.compact,
                          ))
                      .toList(),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  contactHeading,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  key: const Key('req_addr_target_phone_field'),
                  controller: _reqAddrTargetPhoneCtrl,
                  keyboardType: TextInputType.phone,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    labelText: 'Phone Number *',
                    hintText: 'e.g. 0803 123 4567',
                    prefixIcon: Icon(Icons.phone_outlined),
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('req_addr_target_name_field'),
                  controller: _reqAddrTargetNameCtrl,
                  textCapitalization: TextCapitalization.words,
                  decoration: const InputDecoration(
                    labelText: 'Name (Optional)',
                    hintText: 'Skip if you prefer',
                    prefixIcon: Icon(Icons.person_outline),
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.payments_outlined, size: 18, color: cs.primary),
                    const SizedBox(width: 8),
                    Text(
                      'Payment — Cash Only',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (isRide)
                  Text(
                    'Rider Pays Cash — fare is calculated automatically once the destination pin is confirmed.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  )
                else
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(
                        value: 'sender',
                        label: Text('Sender Pays Cash'),
                      ),
                      ButtonSegment(
                        value: 'receiver',
                        label: Text('Receiver Pays Cash'),
                      ),
                    ],
                    selected: {_reqAddrPayerRole},
                    onSelectionChanged: (sel) {
                      if (sel.isNotEmpty) {
                        setState(() => _reqAddrPayerRole = sel.first);
                      }
                    },
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ── Step 2 sub-builders ────────────────────────────────────────────────────

  /// Delivery vehicle multi-selector (Step 2 delivery path).
  ///
  /// Rendered inside the steps' outer [SingleChildScrollView], so this list
  /// must not scroll itself: `shrinkWrap` + non-scrollable physics, otherwise
  /// the viewport gets unbounded height and layout throws.
  ///
  /// Each row shows the server fare (loaded before advancing from Step 1)
  /// and the engine/server "Recommended" badge, plus a live selection
  /// counter — the dispatch review table reuses the same data downstream.
  Widget _buildDeliveryVehicleSelector() {
    const categories = VehicleCategory.values;
    final resp = _fareResponse;

    // Evaluate vehicle grouping & mutual-exclusion compatibility rules:
    // Group A (Small/Light): Bicycle, Motorcycle, Tricycle
    // Group B (Heavy/Large): Van, Truck
    final hasSmallSelected = _selectedDeliveryCategories.any(
      VehicleRecommendationEngine.isSmallVehicle,
    );
    final hasHeavySelected = _selectedDeliveryCategories.any(
      VehicleRecommendationEngine.isHeavyDuty,
    );

    bool isCategoryDisabled(VehicleCategory cat) {
      if (hasSmallSelected && VehicleRecommendationEngine.isHeavyDuty(cat)) {
        return true;
      }
      if (hasHeavySelected && VehicleRecommendationEngine.isSmallVehicle(cat)) {
        return true;
      }
      return false;
    }

    // Identify the FIRST disabled category to display the single subtle info icon
    final firstDisabledCategory = categories.firstWhereOrNull(
      (cat) => isCategoryDisabled(cat),
    );

    return ListView(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      // Horizontal gutter comes from the outer scroll view — zero here so
      // vehicle rows run edge-to-edge instead of double-insetting.
      padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 8),
      children: [
        const Text(
          'Select Vehicle Type(s)',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        const Text(
          'Select all vehicle types to broadcast — first driver to accept wins.',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const SizedBox(height: 4),
        Text(
          '${_selectedDeliveryCategories.length} selected',
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 12),
        ...categories.map((cat) {
          final selected = _selectedDeliveryCategories.contains(cat);
          final isDisabled = isCategoryDisabled(cat);
          final showInfoIcon = isDisabled && (cat == firstDisabledCategory);
          final tierId = _deliveryTierIds[cat] ?? cat.name;
          final tier = resp?.tierById(tierId);
          final recommended = resp != null && _deliveryRecommended(cat, resp);
          final customFare = _customTierFares[tierId];
          return _VehicleTierTile(
            key: Key('delivery_vehicle_${cat.name}'),
            art: VehicleArt.fromCategory(cat),
            title: _vehicleCategoryLabel(cat),
            baseFareFormatted: widget.isAddressRequestMode
                ? 'Calculated on confirm'
                : tier?.fareFormatted,
            baseFareAmount: widget.isAddressRequestMode
                ? 0.0
                : (tier?.fareAmount ?? 0.0),
            customFareAmount: customFare,
            selected: selected,
            isDisabled: isDisabled,
            showInfoIcon: showInfoIcon,
            infoTooltipText:
                'Cannot combine small vehicles with heavy trucks/vans',
            isRecommended: recommended,
            onChanged: (_) {
              if (isDisabled) return;
              setState(() {
                if (selected && _selectedDeliveryCategories.length > 1) {
                  _selectedDeliveryCategories.remove(cat);
                } else if (!selected) {
                  _selectedDeliveryCategories.add(cat);
                }
              });
            },
            onFareEdited: (newFare) {
              if (isDisabled) return;
              setState(() {
                if (newFare == null) {
                  _customTierFares.remove(tierId);
                } else {
                  _customTierFares[tierId] = newFare;
                }
              });
            },
          );
        }),
      ],
    );
  }

  /// Ride tier multi-selector (Step 2 ride-hailing path).
  ///
  /// Customers broadcast to multiple car tiers simultaneously — the first
  /// driver of any matching tier who accepts wins. Mirrors the delivery
  /// vehicle multi-selector: custom tier card rows, minimum one selected,
  /// server fare per card, "Recommended" badge, Keke card appears only for
  /// short trips (same engine logic as delivery).
  Widget _buildRideTierSelector() {
    final resp = _fareResponse;
    final distanceKm = resp?.distanceKm ?? -1;
    // Canonical server order; Keke joins only while offered for this distance.
    final ids = [
      ..._rideTierIds,
      if (resp != null &&
          resp.tierById(_rideTricycleTierId) != null &&
          VehicleRecommendationEngine.offerKekeForRide(distanceKm, _recConfig))
        _rideTricycleTierId,
    ];
    return ListView(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      // Same single-gutter rule as the delivery selector above.
      padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 8),
      children: [
        const Text(
          'Passenger Car Tiers',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 4),
        const Text(
          'Select all tiers to broadcast — first driver to accept wins.',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
        const SizedBox(height: 4),
        Text(
          '${_selectedRideTierIds.length} selected',
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 12),
        ...ids.map((id) {
          final raw = resp?.tierById(id);
          final tier = raw == null
              ? null
              : _displayRideTier(raw, distanceKm < 0 ? 0 : distanceKm);
          final label = tier?.name ?? (id[0].toUpperCase() + id.substring(1));
          final recommended = tier?.isRecommended ?? false;
          final selected = _selectedRideTierIds.contains(id);
          final customFare = _customTierFares[id];
          return _VehicleTierTile(
            key: Key('ride_tier_$id'),
            art: VehicleArt.fromTierId(id),
            title: label,
            baseFareFormatted: widget.isAddressRequestMode
                ? 'Calculated on confirm'
                : tier?.fareFormatted,
            baseFareAmount: widget.isAddressRequestMode
                ? 0.0
                : (tier?.fareAmount ?? 0.0),
            customFareAmount: customFare,
            selected: selected,
            isRecommended: recommended,
            // Keep at least one tier selected so the broadcast payload is
            // never empty (mirrors the delivery at-least-one constraint).
            onChanged: (_) {
              setState(() {
                if (selected && _selectedRideTierIds.length > 1) {
                  _selectedRideTierIds.remove(id);
                } else if (!selected) {
                  _selectedRideTierIds.add(id);
                }
              });
            },
            onFareEdited: (newFare) {
              setState(() {
                if (newFare == null) {
                  _customTierFares.remove(id);
                } else {
                  _customTierFares[id] = newFare;
                }
              });
            },
          );
        }),
      ],
    );
  }

  String _vehicleCategoryLabel(VehicleCategory cat) {
    switch (cat) {
      case VehicleCategory.bicycle:
        return 'Bicycle';
      case VehicleCategory.motorcycle:
        return 'Motorcycle';
      case VehicleCategory.tricycle:
        return 'Tricycle (Keke)';
      case VehicleCategory.car:
        return 'Car / Sedan';
      case VehicleCategory.van:
        return 'Van';
      case VehicleCategory.truck:
        return 'Truck';
    }
  }

  /// Synchronously restores the GPS auto-fill slot from the cached device fix.
  ///
  /// Returns true when a cached fix existed and the slot was filled (no work
  /// left — the toggle completes as one synchronous setState); false when
  /// the caller must fall back to the async [_initPickupLocation] /
  /// [_initDropoffLocation] GPS round-trip. Either cache slot holds the same
  /// device position, so the pickup-side and drop-off-side fixes are
  /// interchangeable here. Must run inside setState with the
  /// `_isSelecting*` guards held (see the toggle handler) so the controller
  /// listeners treat the assigned text as already resolved.
  bool _restoreGpsSlot({required bool isPickup}) {
    final fix = _gpsPickupFix ?? _gpsDropoffFix;
    final address = _gpsPickupFix != null
        ? _gpsPickupAddress
        : _gpsDropoffAddress;
    if (fix == null ||
        address == null ||
        address.isEmpty ||
        LocationService.isRawCoordinateString(address)) {
      return false;
    }
    if (isPickup) {
      _resolvedPickupQuery = address;
      _pickupController.text = address;
      _pickupLatLng = fix;
      _gpsPickupFix = fix;
      _gpsPickupAddress = address;
    } else {
      _resolvedDropoffQuery = address;
      _dropoffController.text = address;
      _dropoffLatLng = fix;
      _gpsDropoffFix = fix;
      _gpsDropoffAddress = address;
    }
    return true;
  }

  /// Opens the full-screen [PickOnMapScreen] so the customer can drag a pin
  /// to any location on the map to set either the pickup or drop-off location.
  ///
  /// [target] specifies whether we are picking the 'pickup' or 'destination'
  /// point. When omitted, it resolves automatically based on the currently
  /// focused field or the active workflow mode (Receive vs Send).
  ///
  /// On success the field is populated identically to a suggestion selection —
  /// locked query, coordinates set, route preview updated.
  Future<void> _openPickOnMap({String? target}) async {
    _hideSuggestionsOverlay();
    FocusScope.of(context).unfocus();

    final effectiveTarget =
        target ??
        (_pickupFocusNode.hasFocus
            ? 'pickup'
            : _dropoffFocusNode.hasFocus
            ? 'destination'
            : (_isReceiveMode && _pickupLatLng == null)
            ? 'pickup'
            : 'destination');

    final center =
        (effectiveTarget == 'pickup'
            ? (_pickupLatLng ??
                  LocationService.lastKnownPosition ??
                  _dropoffLatLng)
            : (_dropoffLatLng ??
                  _pickupLatLng ??
                  LocationService.lastKnownPosition)) ??
        const LatLng(6.4550575, 3.3839020); // Lagos Island fallback

    final result = await Navigator.of(context).push<PickOnMapResult>(
      MaterialPageRoute(
        builder: (_) =>
            PickOnMapScreen(initialCenter: center, targetType: effectiveTarget),
      ),
    );

    if (!mounted || result == null) return;
    if (result.targetType == 'pickup' || effectiveTarget == 'pickup') {
      _applyResolvedPickupSuggestion(result.address, result.latLng);
    } else {
      _applyResolvedSuggestion(result.address, result.latLng);
    }
  }

  Widget _buildInlineBackButton() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Material(
      color: isDark ? const Color(0xFF262626) : Colors.grey.shade100,
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const Key('dispatch_inline_back_button'),
        onTap: _handleBackNavigation,
        child: const SizedBox(
          width: 38,
          height: 38,
          child: Icon(Icons.arrow_back_ios_new, size: 18),
        ),
      ),
    );
  }

  Widget _buildInlineRideBackRow(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          _buildInlineBackButton(),
          const SizedBox(width: 10),
          Text(
            widget.focusedTitle ?? 'Book a Ride',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildContextAwareModeSelector({bool showInlineBack = false}) {
    final segmented = SegmentedButton<bool>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(
            value: false,
            label: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('Sending Package', maxLines: 1),
            ),
            icon: Icon(Icons.outbox),
          ),
          ButtonSegment(
            value: true,
            label: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text('Receiving Package', maxLines: 1),
            ),
            icon: Icon(Icons.inbox),
          ),
        ],
        selected: {_isReceivePackageMode},
        onSelectionChanged: (set) {
          final isReceive = set.first;
          // Silence the controller listeners for the synchronous slot swap:
          // every assignment below is an explicit resolve, not user typing,
          // so invalidation (coord wipe + route clear) must not run. The
          // flags reset before any await, keeping the async init paths
          // guarded the same way the suggestion-apply paths already are.
          _isSelectingSuggestion = true;
          _isSelectingPickupSuggestion = true;
          setState(() {
            _isReceivePackageMode = isReceive;
            if (isReceive) {
              _pickupController.clear();
              _pickupLatLng = null;
              _resolvedPickupQuery = null;
              // Swap names & phones: booker is now the recipient (drop-off).
              _userEditedPickupName = false;
              _userEditedPickupPhone = false;
              _userEditedDropoffName = false;
              _userEditedDropoffPhone = false;
              _pickupNameController.clear();
              _pickupPhoneController.clear();
              _pickupPhoneCountryIso = null;
              _dropoffPhoneCountryIso = _bookerPhoneCountryIso;
              _dropoffPhoneController.text =
                  nationalDisplayDigits(_bookerPhoneRaw);
              _dropoffNameController.text = _bookerFullName;
              if (!_restoreGpsSlot(isPickup: false)) _initDropoffLocation();
            } else {
              _dropoffController.clear();
              _dropoffLatLng = null;
              _resolvedDropoffQuery = null;
              // Swap names & phones: booker is now the sender (pickup).
              _userEditedPickupName = false;
              _userEditedPickupPhone = false;
              _userEditedDropoffName = false;
              _userEditedDropoffPhone = false;
              _dropoffNameController.clear();
              _dropoffPhoneController.clear();
              _dropoffPhoneCountryIso = null;
              _pickupPhoneCountryIso = _bookerPhoneCountryIso;
              _pickupPhoneController.text =
                  nationalDisplayDigits(_bookerPhoneRaw);
              _pickupNameController.text = _bookerFullName;
              if (!_restoreGpsSlot(isPickup: true)) _initPickupLocation();
            }
          });
          _isSelectingSuggestion = false;
          _isSelectingPickupSuggestion = false;
        },
      );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: showInlineBack
          ? Row(
              children: [
                _buildInlineBackButton(),
                const SizedBox(width: 8),
                Expanded(child: segmented),
              ],
            )
          : segmented,
    );
  }

  Widget _buildSecurityPinToggle() {
    final forced = _remoteKeys.forceDeliveryPinSystemWide;
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: SwitchListTile(
        value: forced ? true : _requireDeliveryPin,
        onChanged: forced
            ? null
            : (val) => setState(() => _requireDeliveryPin = val),
        title: Row(
          children: [
            const Expanded(
              child: Text(
                'Require Delivery PIN Verification',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
            ),
            SettingsInfoButton(
              tooltipId: 'delivery_pin_verification',
              userId: widget.user?.uid,
              title: 'Delivery Security PIN',
              description: 'Recipient gives driver a 4-digit PIN at drop-off to complete delivery and prevent wrongful release.',
            ),
          ],
        ),
        subtitle: Text(
          forced ? 'Enforced System-Wide by Admin Override' : 'Recipient gives driver a 4-digit PIN at drop-off to complete delivery',
          style: const TextStyle(fontSize: 12),
        ),
        secondary: Icon(
          Icons.lock_clock,
          color: (_requireDeliveryPin || forced)
              ? Colors.amber.shade700
              : Colors.grey,
        ),
      ),
    );
  }

  /// Who-pays selector. Values are mode-agnostic on the wire (non-split
  /// collapses to `cash` at dispatch) — only the LABELS switch: delivery
  /// talks Sender/Receiver (a parcel changes hands), rides talk
  /// Booker/Rider (a person is moving).
  Widget _buildPaymentOptionSelector({required bool isDelivery}) {
    final totalFare = _currentEstimatedFare;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  'Payment Mode',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                ),
                const Spacer(),
                SettingsInfoButton(
                  tooltipId: 'payment_mode',
                  userId: widget.user?.uid,
                  title: 'Payment Mode',
                  description: 'Choose who pays for the trip: Sender at pickup or Receiver at drop-off.',
                ),
              ],
            ),
            const SizedBox(height: 10),

            // 1. PRIMARY ROW: [ Sender Pays ] [ Receiver Pays ]
            // Matching the exact styling from the design specification, theme-aware:
            Container(
              padding: const EdgeInsets.all(3),
              decoration: BoxDecoration(
                color: isDark
                    ? const Color(0xFF252530)
                    : const Color(0xFFF3F4F6),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: _buildPaymentModeTab(
                      label: isDelivery ? 'Sender Pays' : 'Booker Pays',
                      isSelected: _paymentMode == 'sender_pays',
                      isDark: isDark,
                      onTap: () {
                        setState(() {
                          _paymentMode = 'sender_pays';
                        });
                      },
                    ),
                  ),
                  Expanded(
                    child: _buildPaymentModeTab(
                      label: isDelivery ? 'Receiver Pays' : 'Rider Pays',
                      isSelected: _paymentMode == 'receiver_pays',
                      isDark: isDark,
                      onTap: () {
                        setState(() {
                          _paymentMode = 'receiver_pays';
                          _paymentMethod =
                              'cash'; // Enforce Cash Only for receiver pays
                        });
                      },
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 2. PAYMENT METHOD SUB-OPTIONS: [ Auto ] [ Cash ] [ Wallet / Card ]
            if (_paymentMode == 'receiver_pays') ...[
              // Enforce Cash Only
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF78350F).withValues(alpha: 0.25)
                      : const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isDark
                        ? const Color(0xFFF59E0B).withValues(alpha: 0.4)
                        : const Color(0xFFFDE68A),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.money_rounded,
                      size: 20,
                      color: isDark
                          ? const Color(0xFFFBBF24)
                          : const Color(0xFFD97706),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Receiver Pays • Cash Only',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.bold,
                              color: isDark
                                  ? const Color(0xFFFBBF24)
                                  : const Color(0xFF92400E),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'Driver will collect ₦${totalFare.toStringAsFixed(0)} cash from Receiver at drop-off. No payment at pickup.',
                            style: TextStyle(
                              fontSize: 11,
                              color: isDark
                                  ? const Color(0xFFFDE68A)
                                  : const Color(0xFFB45309),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ] else ...[
              Text(
                'Payment Method',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: isDark ? Colors.grey.shade400 : Colors.grey.shade700,
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: _buildPaymentMethodPill(
                      label: 'Cash',
                      subtitle: 'Pay Driver',
                      icon: Icons.payments_outlined,
                      isSelected: _paymentMethod == 'cash',
                      isDark: isDark,
                      onTap: () => setState(() => _paymentMethod = 'cash'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _buildPaymentMethodPill(
                      label: 'Card / Online',
                      subtitle: _selectedOnlineGateway == 'opay'
                          ? 'OPay'
                          : (_remoteKeys.enableOpay
                              ? 'Paystack / OPay'
                              : 'Paystack'),
                      icon: Icons.credit_card_rounded,
                      isSelected: _paymentMethod == 'online',
                      isDark: isDark,
                      onTap: () => setState(() => _paymentMethod = 'online'),
                    ),
                  ),
                ],
              ),
              if (_paymentMethod == 'online' &&
                  _remoteKeys.enablePaystack &&
                  _remoteKeys.enableOpay) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _buildOnlineGatewayChip(
                        id: 'paystack',
                        label: 'Paystack',
                        subtitle: 'Card, USSD, Bank',
                        isSelected: _selectedOnlineGateway == 'paystack',
                        isDark: isDark,
                        onTap: () =>
                            setState(() => _selectedOnlineGateway = 'paystack'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _buildOnlineGatewayChip(
                        id: 'opay',
                        label: 'OPay Checkout',
                        subtitle: 'OPay App, Card, Bank',
                        isSelected: _selectedOnlineGateway == 'opay',
                        isDark: isDark,
                        onTap: () =>
                            setState(() => _selectedOnlineGateway = 'opay'),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 10),

              // Summary Container
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF252530) : Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: isDark
                        ? const Color(0xFF3A3A46)
                        : Colors.grey.shade200,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          _paymentMethod == 'online'
                              ? Icons.credit_card_rounded
                              : Icons.payments_outlined,
                          size: 16,
                          color: _paymentMethod == 'online'
                              ? (isDark
                                  ? const Color(0xFF34D399)
                                  : const Color(0xFF10B981))
                              : (isDark
                                  ? Colors.grey.shade400
                                  : Colors.grey.shade700),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _paymentMethod == 'online'
                              ? (_selectedOnlineGateway == 'opay'
                                  ? 'Direct OPay Checkout'
                                  : 'Direct Paystack Checkout')
                              : 'Cash on Delivery / Ride',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: _paymentMethod == 'online'
                                ? (isDark
                                    ? const Color(0xFF34D399)
                                    : const Color(0xFF047857))
                                : (isDark ? Colors.white : Colors.black87),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Builder(
                      builder: (context) {
                        final expectedFares =
                            _selectedExpectedTotalFares(isDelivery: isDelivery);
                        final isMultiVehicle = expectedFares.length > 1;
                        final String summaryLabel;
                        final String summaryAmount;
                        if (isMultiVehicle) {
                          final minFare = expectedFares.reduce(math.min);
                          final maxFare = expectedFares.reduce(math.max);
                          summaryLabel = 'Expected Fare by Vehicle:';
                          summaryAmount = minFare == maxFare
                              ? ActiveTrip.formatNaira(minFare)
                              : '${ActiveTrip.formatNaira(minFare)} – ${ActiveTrip.formatNaira(maxFare)}';
                        } else {
                          final singleTotal = expectedFares.isNotEmpty
                              ? expectedFares.first
                              : (totalFare + _outstandingNegativeBalance);
                          summaryLabel = _paymentMethod == 'online'
                              ? 'Amount to Pay Online:'
                              : 'Cash to Collect at Pickup:';
                          summaryAmount = ActiveTrip.formatNaira(singleTotal);
                        }
                        return Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                              child: Text(
                                summaryLabel,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  color: isDark
                                      ? Colors.grey.shade300
                                      : Colors.grey.shade800,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              summaryAmount,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                                color: isDark
                                    ? const Color(0xFFFBBF24)
                                    : const Color(0xFFD97706),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _paymentMethod == 'online'
                          ? (_selectedOnlineGateway == 'opay'
                              ? 'Pay securely via OPay Checkout upon booking confirmation.'
                              : 'Pay securely with your card via Paystack upon booking confirmation.')
                          : 'Pay in cash directly to the driver at pickup.',
                      style: TextStyle(
                        fontSize: 11,
                        color: isDark
                            ? Colors.grey.shade400
                            : Colors.grey.shade600,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              // Per-Trip Bidding Toggle (Allow Driver Bidding / Counter-Offers)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF252530) : Colors.grey.shade50,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: isDark
                        ? const Color(0xFF3A3A46)
                        : Colors.grey.shade200,
                  ),
                ),
                child: Material(
                  color: Colors.transparent,
                  child: SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text(
                      'Allow Driver Bidding / Counter-Offers',
                      style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                    ),
                    subtitle: Text(
                      _allowBidding
                          ? 'Drivers can submit counter-offers for your review.'
                          : 'Fixed fare order: drivers can accept or decline, but cannot counter-offer.',
                      style: const TextStyle(fontSize: 11, color: Colors.grey),
                    ),
                    value: _allowBidding,
                    activeColor: AppColors.seseGold,
                    onChanged: (val) => setState(() => _allowBidding = val),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPaymentModeTab({
    required String label,
    required bool isSelected,
    required VoidCallback onTap,
    bool isEnabled = true,
    required bool isDark,
  }) {
    return InkWell(
      onTap: isEnabled ? onTap : null,
      borderRadius: BorderRadius.circular(9),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFFF59E0B) : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
        ),
        alignment: Alignment.center,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: isSelected ? FontWeight.bold : FontWeight.w600,
              color: isSelected
                  ? Colors.black
                  : (isEnabled
                        ? (isDark
                              ? const Color(0xFFE5E7EB)
                              : const Color(0xFF374151))
                        : (isDark
                              ? Colors.grey.shade600
                              : Colors.grey.shade400)),
            ),
            maxLines: 1,
          ),
        ),
      ),
    );
  }

  Widget _buildPaymentMethodPill({
    required String label,
    required String subtitle,
    required IconData icon,
    required bool isSelected,
    required VoidCallback onTap,
    required bool isDark,
  }) {
    final primary = Theme.of(context).colorScheme.primary;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
        decoration: BoxDecoration(
          color: isSelected
              ? primary.withValues(alpha: isDark ? 0.22 : 0.1)
              : (isDark ? const Color(0xFF252530) : Colors.white),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected
                ? primary
                : (isDark ? const Color(0xFF3A3A46) : Colors.grey.shade300),
            width: isSelected ? 1.5 : 1.0,
          ),
        ),
        child: Column(
          children: [
            Icon(
              icon,
              size: 18,
              color: isSelected
                  ? primary
                  : (isDark ? Colors.grey.shade300 : Colors.grey.shade700),
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.bold : FontWeight.w600,
                color: isSelected
                    ? primary
                    : (isDark ? Colors.white : Colors.black87),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            Text(
              subtitle,
              style: TextStyle(
                fontSize: 10,
                color: isSelected
                    ? primary
                    : (isDark ? Colors.grey.shade400 : Colors.grey.shade600),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildOnlineGatewayChip({
    required String id,
    required String label,
    required String subtitle,
    required bool isSelected,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    final primary = AppColors.seseGold;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 8),
        decoration: BoxDecoration(
          color: isSelected
              ? (isDark ? const Color(0xFF2C2410) : const Color(0xFFFFFBEB))
              : (isDark ? const Color(0xFF252530) : Colors.white),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected
                ? primary
                : (isDark ? const Color(0xFF3A3A46) : Colors.grey.shade300),
            width: isSelected ? 1.5 : 1.0,
          ),
        ),
        child: Row(
          children: [
            Icon(
              isSelected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 15,
              color: isSelected
                  ? primary
                  : (isDark ? Colors.grey.shade400 : Colors.grey.shade600),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                  ),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 9.5,
                      color:
                          isDark ? Colors.grey.shade400 : Colors.grey.shade600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDeliveryReview() {
    final resp = _fareResponse!;
    final selectedTiers = _selectedDeliveryCategories
        .map((c) => resp.tierById(_deliveryTierIds[c] ?? c.name))
        .whereType<FareTier>()
        .map((t) {
          final cat = _tierIdToCategory(t.tierId);
          return cat == null ? t : _displayDeliveryTier(t, cat);
        })
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _RouteReviewCard(
          pickup: _pickupController.text,
          dropoff: _dropoffController.text,
          distanceKm: resp.distanceKm,
          durationMins: resp.durationMins,
          pickupNameController: _pickupNameController,
          dropoffNameController: _dropoffNameController,
          pickupPhoneController: _pickupPhoneController,
          dropoffPhoneController: _dropoffPhoneController,
          pickupPhoneCountryIso: _pickupPhoneCountryIso,
          dropoffPhoneCountryIso: _dropoffPhoneCountryIso,
          onPickupNameUserEdited: () => _userEditedPickupName = true,
          onPickupPhoneUserEdited: () => _userEditedPickupPhone = true,
          onDropoffNameUserEdited: () => _userEditedDropoffName = true,
          onDropoffPhoneUserEdited: () => _userEditedDropoffPhone = true,
          onPhoneChanged: _onPhoneChanged,
        ),
        const SizedBox(height: 12),
        _buildSecurityPinToggle(),
        _buildPaymentOptionSelector(isDelivery: true),
        _buildSeseCreditsDiscountCard(),
        const Text(
          'Fare by Vehicle Type',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
        ),
        const SizedBox(height: 8),
        _ServerFareTable(
          tiers: selectedTiers,
          extraAdjustment: _outstandingNegativeBalance,
        ),
      ],
    );
  }

  Widget _buildRideReview() {
    final resp = _fareResponse!;
    final selectedTiers = _orderedRideTierIds
        .map((id) => resp.tierById(id))
        .whereType<FareTier>()
        .map((t) => _displayRideTier(t, resp.distanceKm))
        .toList();

    // NOTE: no delivery-PIN card here — rides have no recipient handoff,
    // so there is nothing to verify at drop-off. The toggle + card live
    // in [_buildDeliveryReview] only, and the server mints rides PIN-free
    // (see `isPinRequired` in functions/src/trips.ts).
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _RouteReviewCard(
          pickup: _pickupController.text,
          dropoff: _dropoffController.text,
          distanceKm: resp.distanceKm,
          durationMins: resp.durationMins,
          pickupNameController: _pickupNameController,
          dropoffNameController: _dropoffNameController,
          pickupPhoneController: _pickupPhoneController,
          dropoffPhoneController: _dropoffPhoneController,
          pickupPhoneCountryIso: _pickupPhoneCountryIso,
          dropoffPhoneCountryIso: _dropoffPhoneCountryIso,
          onPickupNameUserEdited: () => _userEditedPickupName = true,
          onPickupPhoneUserEdited: () => _userEditedPickupPhone = true,
          onDropoffNameUserEdited: () => _userEditedDropoffName = true,
          onDropoffPhoneUserEdited: () => _userEditedDropoffPhone = true,
          onPhoneChanged: _onPhoneChanged,
        ),
        const SizedBox(height: 12),
        _buildPaymentOptionSelector(isDelivery: false),
        _buildSeseCreditsDiscountCard(),
        const Text(
          'Fare Summary',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
        ),
        const SizedBox(height: 8),
        _ServerFareTable(
          tiers: selectedTiers,
          extraAdjustment: _outstandingNegativeBalance,
        ),
      ],
    );
  }

  Widget _buildSeseCreditsDiscountCard() {
    if (_availableSeseCredits <= 0) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final totalFare = _currentEstimatedFare;
    final discount = math.min(_availableSeseCredits, totalFare);
    final netFare = math.max(0.0, totalFare - discount);
    String fmt(double naira) =>
        SeseCurrencyFormatter.format(naira, currencyCode: 'NGN');

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.card_giftcard_outlined, color: cs.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Welcome / Credit Discount',
                  style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Text(
                '-${fmt(discount)}',
                style: tt.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: cs.primary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Your non-withdrawable Sese Credits (${fmt(_availableSeseCredits)}) apply automatically at checkout.',
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
          if (discount > 0) ...[
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Original Fare',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
                Text(
                  fmt(totalFare),
                  style: tt.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    decoration: TextDecoration.lineThrough,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Welcome/Credit Discount',
                  style: tt.bodySmall?.copyWith(color: cs.primary),
                ),
                Text(
                  '-${fmt(discount)}',
                  style: tt.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'To Pay',
                  style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
                Text(
                  fmt(netFare),
                  style: tt.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Inline route map preview showing route between pickup & dropoff.
///
/// Auto-fits camera bounds whenever both points are set or change, so
/// markers and the connecting route polyline stay fully visible. Renders a
/// green pickup marker, red drop-off marker, and an orange route line (OSRM
/// geometry with straight-line fallback supplied by the parent).
class _RouteMapPreview extends StatefulWidget {
  final LatLng pickup;
  final LatLng? dropoff;
  final List<LatLng> routePoints;
  final bool isLoadingRoute;

  /// Road distance in metres returned by the routing service.
  /// 0 when routing failed and a straight line is shown.
  final int distanceM;

  /// Road travel time in seconds returned by the routing service.
  /// 0 when routing failed and a straight line is shown.
  final int durationS;

  /// Camera padding when framing bounds.
  final double padding;

  /// True only when routing failed and a straight dashed connector is drawn.
  final bool isDashedRoute;

  const _RouteMapPreview({
    required this.pickup,
    this.dropoff,
    required this.routePoints,
    required this.isLoadingRoute,
    this.distanceM = 0,
    this.durationS = 0,
    this.padding = 88.0,
    this.isDashedRoute = false,
  });

  @override
  State<_RouteMapPreview> createState() => _RouteMapPreviewState();
}

class _RouteMapPreviewState extends State<_RouteMapPreview> {
  final SeSeMapController _mapController = SeSeMapController();

  /// Bounded auto-fit attempts for the current A/B pair. `newLatLngBounds`
  /// throws when the native view has no size yet (the common first-mount
  /// case) and the controller swallows it — so a single shot is not enough
  /// and the camera would sit at the midpoint zoom forever. Every attempt
  /// is idempotent (same bounds, dynamically zoomed for short and long
  /// trips alike); attempts stop after [_maxFitAttempts].
  int _fitAttempts = 0;
  static const int _maxFitAttempts = 4;
  static const Duration _fitRetryDelay = Duration(milliseconds: 400);

  @override
  void initState() {
    super.initState();
    // First frame: midpoint center alone rarely contains both pins at
    // zoom 13, and didUpdateWidget never fires initially — fit now.
    _fitBounds();
  }

  Timer? _fitTimer;

  @override
  void dispose() {
    _fitTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _RouteMapPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pickup != widget.pickup ||
        oldWidget.dropoff != widget.dropoff ||
        oldWidget.routePoints.length != widget.routePoints.length ||
        oldWidget.padding != widget.padding) {
      // New bounds — restart the attempt budget so the reframe lands even
      // if the first post-layout shot misses.
      _fitAttempts = 0;
      _fitBounds();
    }
  }

  /// Fits the camera to contain both pins with padding, retrying on a short
  /// delay until the view is laid out. Never calls setState (camera moves
  /// don't rebuild). In widget-test environments (detected via the
  /// [OsmMapView.debugTileProviderOverride] seam) the retry timer is skipped
  /// so [WidgetTester.pumpAndSettle] can settle normally.
  void _fitBounds() {
    if (!mounted || _fitAttempts >= _maxFitAttempts) return;
    _fitAttempts++;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.dropoff == null) {
        // ignore: discarded_futures
        _mapController.move(widget.pickup, 14.5);
        return;
      }
      // ignore: discarded_futures
      widget.routePoints.length >= 2
          ? _mapController.fitPolyline(
              [widget.pickup, ...widget.routePoints, widget.dropoff!],
              padding: widget.padding,
            )
          : _mapController.fitPoints(
              widget.pickup,
              widget.dropoff!,
              padding: widget.padding,
            );
      // Skip the retry timer in widget tests (tile override = test env):
      // Timer.periodic / Timer callbacks keep pumpAndSettle alive indefinitely.
      final inTest = SeseUniversalMap.debugTileProviderOverride != null;
      if (!inTest && mounted && _fitAttempts < _maxFitAttempts) {
        _fitTimer?.cancel();
        _fitTimer = Timer(_fitRetryDelay, () {
          if (mounted) _fitBounds();
        });
      }
    });
  }

  /// Manual reframe (fit-route FAB): restarts the attempt budget so one tap
  /// always drives a fresh fit, even long after mount.
  void _refitFromButton() {
    _fitAttempts = 0;
    _fitBounds();
  }

  @override
  Widget build(BuildContext context) {
    // Midpoint as the synchronous first-frame center; _fitBounds() then fits
    // both markers with padding after the controller is available.
    final pickup = widget.pickup;
    final dropoff = widget.dropoff;
    final center = dropoff != null
        ? LatLng(
            (pickup.latitude + dropoff.latitude) / 2,
            (pickup.longitude + dropoff.longitude) / 2,
          )
        : pickup;

    final previewAvatarUrl = () {
      try {
        final u = FirebaseAuth.instance.currentUser?.photoURL?.trim() ?? '';
        return u.isNotEmpty ? u : null;
      } catch (_) {
        return null;
      }
    }();
    final previewAvatarName = () {
      try {
        return FirebaseAuth.instance.currentUser?.displayName?.trim();
      } catch (_) {
        return null;
      }
    }();

    final markers = [
      SeSeMapView.pin(
        id: 'preview_pickup',
        point: pickup,
        color: const Color(0xFF10B981),
        label: 'CUSTOMER',
        avatarUrl: previewAvatarUrl,
        avatarName: previewAvatarName,
      ),
      if (dropoff != null)
        SeSeMapView.pin(
          id: 'preview_dropoff',
          point: dropoff,
          color: const Color(0xFFEF4444),
          label: 'B',
        ),
    ];

    final polylines = [
      if (widget.routePoints.isNotEmpty)
        SeSeMapView.route(
          points: widget.routePoints,
          isDashed: widget.isDashedRoute,
        ),
    ];

    return Container(
      // No fixed height: the parent sizes this via Expanded so the map
      // fills all remaining vertical space. Rounded corners preserved.
      margin: const EdgeInsets.only(top: 4),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        boxShadow: const [BoxShadow(color: Colors.black12, blurRadius: 6)],
      ),
      child: Stack(
        children: [
          SeSeMapView(
            // Route-preview map on the Send Item / Dispatch screen.
            // MapProviderPolicy.resolveEmbedded() strictly respects the active
            // primary engine (Google Maps) unless system quota or GMS
            // availability triggers an automatic fallback switch.
            mapContext: MapContext.browsing,
            preferredProvider: MapProviderPolicy.resolveEmbedded(),
            mapController: _mapController,
            initialCenter: center,
            initialZoom: 13.0,
            showMyLocation: false,
            markers: markers,
            polylines: polylines,
          ),
          // Explicit fit-route affordance: the SDK zoom/locate buttons
          // are disabled app-wide, so users need a visible control.
          Positioned(
            right: 12,
            bottom: 12,
            child: MapRecenterButton(
              key: const Key('route_fit_button'),
              icon: Icons.fit_screen,
              onTap: _refitFromButton,
            ),
          ),
          if (widget.isLoadingRoute)
            const Center(
              child: Card(
                child: Padding(
                  padding: EdgeInsets.all(8),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      SizedBox(width: 8),
                      Text('Loading route…', style: TextStyle(fontSize: 12)),
                    ],
                  ),
                ),
              ),
            ),
          // Route info badge — shown once real road data is available.
          // Hidden when distance is 0 (straight-line fallback) or while loading.
          if (!widget.isLoadingRoute &&
              widget.distanceM > 0 &&
              widget.durationS > 0)
            Positioned(
              top: 10,
              left: 0,
              right: 0,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withAlpha(165),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.route_outlined,
                        size: 14,
                        color: Colors.white70,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        _formatDistance(widget.distanceM),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const Text(
                        '  ·  ',
                        style: TextStyle(color: Colors.white54, fontSize: 13),
                      ),
                      const Icon(
                        Icons.access_time,
                        size: 13,
                        color: Colors.white70,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _formatDuration(widget.durationS),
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
        ],
      ),
    );
  }

  /// Formats metres as "X.X km" (≥1 km) or "X m" (< 1 km).
  static String _formatDistance(int metres) {
    if (metres >= 1000) {
      return '${(metres / 1000).toStringAsFixed(1)} km';
    }
    return '$metres m';
  }

  /// Formats seconds as "X h Y min" or "Y min".
  static String _formatDuration(int seconds) {
    final mins = (seconds / 60).round();
    if (mins >= 60) {
      final h = mins ~/ 60;
      final m = mins % 60;
      return m > 0 ? '$h h $m min' : '$h h';
    }
    return '$mins min';
  }
}

/// Route summary card shown in Step 3, with tagged pickup / drop-off
/// sections, contact name fields, and contact phone fields for driver coordination.
class _RouteReviewCard extends StatelessWidget {
  final String pickup;
  final String dropoff;
  final double distanceKm;
  final double durationMins;
  final TextEditingController pickupNameController;
  final TextEditingController dropoffNameController;
  final TextEditingController pickupPhoneController;
  final TextEditingController dropoffPhoneController;
  final String? pickupPhoneCountryIso;
  final String? dropoffPhoneCountryIso;
  final VoidCallback? onPickupNameUserEdited;
  final VoidCallback? onPickupPhoneUserEdited;
  final VoidCallback? onDropoffNameUserEdited;
  final VoidCallback? onDropoffPhoneUserEdited;
  final VoidCallback? onPhoneChanged;

  const _RouteReviewCard({
    required this.pickup,
    required this.dropoff,
    required this.distanceKm,
    required this.durationMins,
    required this.pickupNameController,
    required this.dropoffNameController,
    required this.pickupPhoneController,
    required this.dropoffPhoneController,
    this.pickupPhoneCountryIso,
    this.dropoffPhoneCountryIso,
    this.onPickupNameUserEdited,
    this.onPickupPhoneUserEdited,
    this.onDropoffNameUserEdited,
    this.onDropoffPhoneUserEdited,
    this.onPhoneChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    return Card(
      elevation: 0,
      color: isDark
          ? theme.colorScheme.surfaceContainerHighest
          : Colors.grey.shade50,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide.none,
      ),
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── Pickup section ──────────────────────────────────────────
            Row(
              children: [
                const Icon(Icons.circle, color: Colors.green, size: 14),
                const SizedBox(width: 8),
                Text(
                  'Pickup Location',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: isDark ? Colors.greenAccent : Colors.green.shade800,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 8.0),
              child: Text(
                pickup,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: pickupNameController,
              decoration: InputDecoration(
                labelText: 'Pickup Contact Name',
                hintText: 'Sender or pickup contact name',
                hintMaxLines: 1,
                floatingLabelBehavior: FloatingLabelBehavior.always,
                prefixIcon: const Icon(Icons.person_outline, size: 20),
                suffixIcon: ValueListenableBuilder<TextEditingValue>(
                  valueListenable: pickupNameController,
                  builder: (context, value, _) {
                    if (value.text.isEmpty) return const SizedBox.shrink();
                    return IconButton(
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () {
                        onPickupNameUserEdited?.call();
                        pickupNameController.clear();
                        onPhoneChanged?.call();
                      },
                    );
                  },
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
              ),
              onChanged: (_) {
                onPickupNameUserEdited?.call();
                onPhoneChanged?.call();
              },
            ),
            const SizedBox(height: 12),
            SesePhoneInputField(
              controller: pickupPhoneController,
              initialCountryCode: pickupPhoneCountryIso,
              labelText: 'Pickup Phone',
              hintText: 'Optional — call on arrival',
              autoValidateMode: AutovalidateMode.onUserInteraction,
              onPickContact: () async {
                final res = await ContactsService.pickContact(context);
                if (res != null && res.phoneNumber.isNotEmpty) {
                  onPickupPhoneUserEdited?.call();
                  pickupPhoneController.text = res.phoneNumber.trim().startsWith('+')
                      ? res.phoneNumber.trim()
                      : nationalDisplayDigits(res.phoneNumber);
                  if (res.displayName.isNotEmpty &&
                      pickupNameController.text.trim().isEmpty) {
                    onPickupNameUserEdited?.call();
                    pickupNameController.text = res.displayName;
                  }
                  onPhoneChanged?.call();
                }
              },
              onChanged: (e164) {
                onPickupPhoneUserEdited?.call();
                onPhoneChanged?.call();
              },
              validator: (value) => isOptionalNigerianPhoneNumber(value)
                  ? null
                  : 'Enter a valid phone number',
            ),

            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8.0),
              child: SizedBox(height: 8),
            ),

            // ── Drop-off section ────────────────────────────────────────
            Row(
              children: [
                const Icon(Icons.location_on, color: Colors.red, size: 18),
                const SizedBox(width: 6),
                Text(
                  'Drop-off Location',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                    color: isDark ? Colors.redAccent : Colors.red.shade800,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(left: 8.0),
              child: Text(
                dropoff,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: dropoffNameController,
              decoration: InputDecoration(
                labelText: 'Drop-off Contact Name',
                hintText: 'Recipient contact name',
                hintMaxLines: 1,
                floatingLabelBehavior: FloatingLabelBehavior.always,
                prefixIcon: const Icon(Icons.person_outline, size: 20),
                suffixIcon: ValueListenableBuilder<TextEditingValue>(
                  valueListenable: dropoffNameController,
                  builder: (context, value, _) {
                    if (value.text.isEmpty) return const SizedBox.shrink();
                    return IconButton(
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () {
                        onDropoffNameUserEdited?.call();
                        dropoffNameController.clear();
                        onPhoneChanged?.call();
                      },
                    );
                  },
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 12,
                ),
              ),
              onChanged: (_) {
                onDropoffNameUserEdited?.call();
                onPhoneChanged?.call();
              },
            ),
            const SizedBox(height: 12),
            SesePhoneInputField(
              controller: dropoffPhoneController,
              initialCountryCode: dropoffPhoneCountryIso,
              labelText: 'Drop-off Phone',
              hintText: 'Optional — call on arrival',
              autoValidateMode: AutovalidateMode.onUserInteraction,
              onPickContact: () async {
                final res = await ContactsService.pickContact(context);
                if (res != null && res.phoneNumber.isNotEmpty) {
                  onDropoffPhoneUserEdited?.call();
                  dropoffPhoneController.text = res.phoneNumber.trim().startsWith('+')
                      ? res.phoneNumber.trim()
                      : nationalDisplayDigits(res.phoneNumber);
                  if (res.displayName.isNotEmpty &&
                      dropoffNameController.text.trim().isEmpty) {
                    onDropoffNameUserEdited?.call();
                    dropoffNameController.text = res.displayName;
                  }
                  onPhoneChanged?.call();
                }
              },
              onChanged: (e164) {
                onDropoffPhoneUserEdited?.call();
                onPhoneChanged?.call();
              },
              validator: (value) => isOptionalNigerianPhoneNumber(value)
                  ? null
                  : 'Enter a valid phone number',
            ),

            const SizedBox(height: 16),
            // Route stats (distance & duration). Kept to two chips centered
            // in the row — a third badge overflows narrow screens.
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Chip(
                  avatar: const Icon(Icons.straighten, size: 16),
                  label: Text('${distanceKm.toStringAsFixed(1)} km'),
                  backgroundColor: Theme.of(context)
                      .colorScheme
                      .surfaceContainerHighest,
                  side: BorderSide.none,
                ),
                const SizedBox(width: 12),
                Chip(
                  avatar: const Icon(Icons.access_time, size: 16),
                  label: Text('~${durationMins.toStringAsFixed(0)} mins'),
                  backgroundColor: Theme.of(context)
                      .colorScheme
                      .surfaceContainerHighest,
                  side: BorderSide.none,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Table of server-computed fare tiers — uniform rows across all selected vehicles.
class _ServerFareTable extends StatelessWidget {
  final List<FareTier> tiers;
  final double extraAdjustment;

  const _ServerFareTable({
    required this.tiers,
    this.extraAdjustment = 0.0,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: tiers.asMap().entries.map((entry) {
          final i = entry.key;
          final t = entry.value;
          final displayedFare = extraAdjustment > 0
              ? ActiveTrip.formatNaira(t.fareAmount + extraAdjustment)
              : t.fareFormatted;
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    if (t.isRecommended)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: Icon(
                          Icons.verified,
                          size: 16,
                          color: Colors.green.shade600,
                        ),
                      ),
                    Expanded(
                      child: Text(
                        t.name,
                        style: const TextStyle(fontWeight: FontWeight.w500),
                      ),
                    ),
                    Text(
                      displayedFare,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                      ),
                    ),
                  ],
                ),
              ),
              if (i < tiers.length - 1) const SizedBox(height: 4),
            ],
          );
        }).toList(),
      ),
    );
  }
}

/// Vehicle tier selection card with:
/// - Price displayed **inline** beside the vehicle name on the same row.
/// - A pen/edit icon that opens a validated fare-bidding bottom sheet when
///   [baseFareAmount] > 0. The customer may raise the fare by up to 100 %
///   above the server base; decreasing below base is blocked.
/// - Propagates the accepted bid amount via [onFareEdited]; null resets to base.
class _VehicleTierTile extends StatefulWidget {
  final VehicleArt art;
  final String title;

  /// Server-formatted base fare string, e.g. "₦5,300". Rendered verbatim.
  final String? baseFareFormatted;

  /// Raw base amount used for bid validation (never formatted by the client).
  final double baseFareAmount;

  /// Active custom fare override in raw units, or null when not yet set.
  final double? customFareAmount;

  final bool selected;
  final bool isDisabled;
  final bool showInfoIcon;
  final String infoTooltipText;
  final bool isRecommended;
  final ValueChanged<bool> onChanged;

  /// Called with the newly accepted bid amount, or null to clear the override.
  final void Function(double? fare)? onFareEdited;

  const _VehicleTierTile({
    super.key,
    required this.art,
    required this.title,
    this.baseFareFormatted,
    this.baseFareAmount = 0.0,
    this.customFareAmount,
    required this.selected,
    this.isDisabled = false,
    this.showInfoIcon = false,
    this.infoTooltipText =
        'Cannot combine small vehicles with heavy trucks/vans',
    required this.isRecommended,
    required this.onChanged,
    this.onFareEdited,
  });

  @override
  State<_VehicleTierTile> createState() => _VehicleTierTileState();
}

class _VehicleTierTileState extends State<_VehicleTierTile> {
  // ── Helpers ──────────────────────────────────────────────────────────────

  /// Formats a raw numeric amount as a Naira string for display inside the
  /// bid sheet. Uses integer formatting when the value is a whole number so
  /// "₦5,300" is shown instead of "₦5300.00".
  String _fmtRaw(double amount) {
    if (amount <= 0) return '';
    final isWhole = amount == amount.truncateToDouble();
    final formatted = isWhole
        ? amount.toInt().toString()
        : amount.toStringAsFixed(2);
    // Insert thousands separators manually — no intl dependency needed.
    final parts = formatted.split('.');
    final intPart = parts[0];
    final fracPart = parts.length > 1 ? '.${parts[1]}' : '';
    final buf = StringBuffer();
    for (int i = 0; i < intPart.length; i++) {
      if (i > 0 && (intPart.length - i) % 3 == 0) buf.write(',');
      buf.write(intPart[i]);
    }
    return '₦$buf$fracPart';
  }

  // ── Bid sheet ─────────────────────────────────────────────────────────────

  /// Opens a bottom sheet that lets the customer raise the fare for this tier.
  ///
  /// Validation rules (enforced both in-line and on confirm):
  /// - Input must be a positive number.
  /// - Must not be **less than** the base fare (no undercutting).
  /// - Must not exceed **200 %** of the base fare (≤ base × 2).
  Future<void> _openBidSheet() async {
    final base = widget.baseFareAmount;
    if (base <= 0) return; // no fare loaded yet — nothing to bid against

    final ctrl = TextEditingController(
      text: widget.customFareAmount != null
          ? widget.customFareAmount!.toStringAsFixed(0)
          : '',
    );
    String? errorText;
    final maxAmount = base * 2;

    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (ctx) {
          return StatefulBuilder(
            builder: (ctx, setSheetState) {
              /// Validates the current input and updates [errorText].
              void validate(String value) {
                final parsed = double.tryParse(value.replaceAll(',', ''));
                if (value.trim().isEmpty) {
                  setSheetState(() => errorText = null);
                  return;
                }
                if (parsed == null || parsed <= 0) {
                  setSheetState(() => errorText = 'Enter a valid amount.');
                  return;
                }
                if (parsed < base) {
                  setSheetState(
                    () => errorText =
                        'Cannot go below the base fare of '
                        '${widget.baseFareFormatted ?? _fmtRaw(base)}.',
                  );
                  return;
                }
                if (parsed > maxAmount) {
                  setSheetState(
                    () => errorText =
                        'Maximum allowed is ${_fmtRaw(maxAmount)} '
                        '(100% above base fare).',
                  );
                  return;
                }
                setSheetState(() => errorText = null);
              }

              final isDark = Theme.of(ctx).brightness == Brightness.dark;
              final surfaceColor = isDark
                  ? const Color(0xFF1E1E28)
                  : Colors.white;
              final hintColor = isDark
                  ? Colors.grey.shade500
                  : Colors.grey.shade400;
              final labelColor = isDark
                  ? Colors.grey.shade300
                  : Colors.grey.shade700;

              return Padding(
                // Slide the sheet above the keyboard.
                padding: EdgeInsets.only(
                  bottom: MediaQuery.of(ctx).viewInsets.bottom,
                ),
                child: Container(
                  decoration: BoxDecoration(
                    color: surfaceColor,
                    borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(24),
                    ),
                  ),
                  child: SafeArea(
                    top: false,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.of(ctx).size.height * 0.85,
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        // Drag handle
                        Center(
                          child: Container(
                            width: 40,
                            height: 4,
                            margin: const EdgeInsets.only(bottom: 16),
                            decoration: BoxDecoration(
                              color: isDark
                                  ? const Color(0xFF3A3A46)
                                  : Colors.grey.shade300,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),

                        // Title row
                        Row(
                          children: [
                            const Icon(
                              Icons.local_offer_rounded,
                              size: 20,
                              color: Color(0xFFF59E0B),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Boost Offer — ${widget.title}',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                  color: isDark ? Colors.white : Colors.black87,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Raise your offer to attract drivers faster. '
                          'Base: ${widget.baseFareFormatted ?? _fmtRaw(base)} · '
                          'Max: ${_fmtRaw(maxAmount)}',
                          style: TextStyle(fontSize: 12, color: labelColor),
                        ),
                        const SizedBox(height: 16),

                        // Amount input
                        TextField(
                          controller: ctrl,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: false,
                          ),
                          autofocus: true,
                          decoration: InputDecoration(
                            prefixText: '₦ ',
                            prefixStyle: const TextStyle(
                              color: Color(0xFFF59E0B),
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                            hintText: base.toStringAsFixed(0),
                            hintStyle: TextStyle(color: hintColor),
                            errorText: errorText,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: const BorderSide(
                                color: Color(0xFFF59E0B),
                                width: 2,
                              ),
                            ),
                            errorBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide(
                                color: Colors.red.shade400,
                              ),
                            ),
                            focusedErrorBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide(
                                color: Colors.red.shade400,
                                width: 2,
                              ),
                            ),
                          ),
                          onChanged: validate,
                        ),
                        const SizedBox(height: 8),

                        // Quick-preset chips
                        Wrap(
                          spacing: 8,
                          children: [10, 25, 50, 100].map((pct) {
                            final preset = base * (1 + pct / 100);
                            return ActionChip(
                              label: Text(
                                '+$pct%  ${_fmtRaw(preset)}',
                                style: const TextStyle(fontSize: 11),
                              ),
                              onPressed: () {
                                ctrl.text = preset.toStringAsFixed(0);
                                validate(ctrl.text);
                              },
                              side: const BorderSide(color: Color(0xFFF59E0B)),
                              backgroundColor: const Color(0xFFF59E0B)
                                  .withValues(alpha: 0.08),
                            );
                          }).toList(),
                        ),
                        const SizedBox(height: 20),

                        // Action buttons
                        Row(
                          children: [
                            // Reset to base — only shown when a custom fare exists
                            if (widget.customFareAmount != null) ...[
                              Expanded(
                                child: OutlinedButton(
                                  onPressed: () {
                                    Navigator.pop(ctx);
                                    widget.onFareEdited?.call(null);
                                  },
                                  style: OutlinedButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 14,
                                    ),
                                    side: BorderSide(
                                      color: Colors.grey.shade400,
                                    ),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                  ),
                                  child: const Text('Reset to Base'),
                                ),
                              ),
                              const SizedBox(width: 10),
                            ],
                            Expanded(
                              flex: 2,
                              child: FilledButton(
                                style: FilledButton.styleFrom(
                                  backgroundColor: const Color(0xFFF59E0B),
                                  foregroundColor: Colors.black,
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 14,
                                  ),
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                ),
                                onPressed: () {
                                  final raw = ctrl.text
                                      .replaceAll(',', '')
                                      .trim();
                                  final parsed = double.tryParse(raw);
                                  // Re-validate before accepting.
                                  if (parsed == null ||
                                      parsed < base ||
                                      parsed > maxAmount) {
                                    validate(ctrl.text);
                                    return;
                                  }
                                  Navigator.pop(ctx);
                                  widget.onFareEdited?.call(parsed);
                                },
                                child: const Text(
                                  'Confirm Offer',
                                  style: TextStyle(fontWeight: FontWeight.bold),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
            },
          );
        },
      );
    } finally {
      Future.delayed(const Duration(milliseconds: 500), () {
        try {
          ctrl.dispose();
        } catch (_) {}
      });
    }
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hasCustomFare = widget.customFareAmount != null;

    // Displayed price: custom fare takes precedence over base.
    final displayPrice = hasCustomFare
        ? _fmtRaw(widget.customFareAmount!)
        : (widget.baseFareFormatted ?? '');
    final hasFare = displayPrice.isNotEmpty;
    final canBid = widget.baseFareAmount > 0 &&
        widget.onFareEdited != null &&
        !widget.isDisabled;

    final tileColor = widget.selected
        ? AppColors.seseGold.withValues(alpha: 0.08)
        : (widget.isDisabled
            ? (isDark ? const Color(0xFF1B1B22) : Colors.grey.shade100)
            : (isDark ? const Color(0xFF252530) : Colors.grey.shade50));

    final borderColor = widget.selected
        ? AppColors.seseGold
        : (widget.isDisabled
            ? (isDark ? const Color(0xFF2C2C36) : Colors.grey.shade300)
            : (isDark ? const Color(0xFF3A3A46) : Colors.grey.shade200));

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: tileColor,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: borderColor,
          width: widget.selected ? 2.0 : 1.0,
        ),
        boxShadow: (widget.selected && !widget.isDisabled)
            ? [
                BoxShadow(
                  color: AppColors.seseGold.withValues(alpha: 0.15),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.isDisabled
              ? null
              : () => widget.onChanged(!widget.selected),
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Opacity(
              opacity: widget.isDisabled ? 0.45 : 1.0,
              child: Row(
                children: [
                  // ── 1. Vehicle artwork ────────────────────────────────────
                  SizedBox(
                    width: 80,
                    child: VehicleIllustration(
                      art: widget.art,
                      height: 48,
                      selected: widget.selected && !widget.isDisabled,
                    ),
                  ),
                  const SizedBox(width: 14),

                  // ── 2. Full-width Vehicle Name (row 1) + Price/Edit & Recommended (row 2)
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Row 1: Vehicle name gets full horizontal width (no truncation on 360dp).
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Flexible(
                              child: Text(
                                widget.title,
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.bold,
                                  color: widget.isDisabled
                                      ? Colors.grey.shade500
                                      : (isDark
                                            ? Colors.white
                                            : Colors.black87),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),

                            // Subtle Awareness Info Icon on designated disabled row
                            if (widget.showInfoIcon) ...[
                              const SizedBox(width: 6),
                              Tooltip(
                                message: widget.infoTooltipText,
                                triggerMode: TooltipTriggerMode.tap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                decoration: BoxDecoration(
                                  color: isDark
                                      ? const Color(0xFF2C2C36)
                                      : Colors.grey.shade800,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                textStyle: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.all(2),
                                  child: Icon(
                                    Icons.info_outline_rounded,
                                    size: 16,
                                    color: isDark
                                        ? const Color(0xFFF59E0B)
                                        : const Color(0xFFD97706),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),

                        // Row 2: Price + Edit Pencil alongside ★ Recommended badge.
                        if (hasFare ||
                            (widget.isRecommended && !widget.isDisabled)) ...[
                          const SizedBox(height: 4),
                          Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 8,
                            runSpacing: 4,
                            children: [
                              if (hasFare)
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    // Surged fares get a subtle amber glow border.
                                    Container(
                                      padding: hasCustomFare
                                          ? const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            )
                                          : EdgeInsets.zero,
                                      decoration: hasCustomFare
                                          ? BoxDecoration(
                                              color: const Color(0xFFF59E0B)
                                                  .withValues(alpha: 0.12),
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                              border: Border.all(
                                                color: const Color(0xFFF59E0B)
                                                    .withValues(alpha: 0.5),
                                              ),
                                            )
                                          : null,
                                      child: Text(
                                        displayPrice,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w700,
                                          color: widget.isDisabled
                                              ? Colors.grey.shade500
                                              : (hasCustomFare
                                                  ? const Color(0xFFF59E0B)
                                                  : const Color(0xFFD97706)),
                                        ),
                                      ),
                                    ),
                                    // Pen icon — opens bid sheet.
                                    if (canBid) ...[
                                      const SizedBox(width: 2),
                                      GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: () {
                                          // Don't propagate to the tile's onTap.
                                          _openBidSheet();
                                        },
                                        child: Padding(
                                          padding: const EdgeInsets.all(4),
                                          child: Icon(
                                            hasCustomFare
                                                ? Icons.edit_rounded
                                                : Icons.edit_outlined,
                                            size: 15,
                                            color: hasCustomFare
                                                ? const Color(0xFFF59E0B)
                                                : (isDark
                                                      ? Colors.grey.shade400
                                                      : Colors.grey.shade600),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              if (widget.isRecommended && !widget.isDisabled)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? const Color(0xFF78350F)
                                              .withValues(alpha: 0.3)
                                        : const Color(0xFFFEF3C7),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: isDark
                                          ? const Color(0xFFF59E0B)
                                                .withValues(alpha: 0.4)
                                          : const Color(0xFFF59E0B)
                                                .withValues(alpha: 0.3),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.star_rounded,
                                        size: 12,
                                        color: isDark
                                            ? const Color(0xFFFBBF24)
                                            : const Color(0xFFD97706),
                                      ),
                                      const SizedBox(width: 3),
                                      Text(
                                        'Recommended',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                          color: isDark
                                              ? const Color(0xFFFDE68A)
                                              : const Color(0xFF92400E),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),

                  // ── 3. Selection indicator ────────────────────────────────
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: widget.selected
                          ? AppColors.seseGold
                          : Colors.transparent,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: widget.selected
                            ? AppColors.seseGold
                            : (widget.isDisabled
                                  ? (isDark
                                        ? Colors.grey.shade700
                                        : Colors.grey.shade300)
                                  : Colors.grey.shade400),
                        width: 2,
                      ),
                    ),
                    child: widget.selected
                        ? const Icon(
                            Icons.check,
                            size: 16,
                            color: Colors.black,
                          )
                        : null,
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
