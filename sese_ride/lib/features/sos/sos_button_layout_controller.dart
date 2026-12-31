import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:sese_core/sese_core.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persistent local layout preferences for the floating SOS Safety Shield:
/// - Normalized screen position (`normalizedX`, `normalizedY` in `0.0..1.0`),
///   or `null` when using the default top-right anchor.
/// - Button diameter in logical pixels (`44.0..80.0`, default `56.0`).
/// - Position lock (`isPositionLocked`, default `false`).
///
/// Mirrors `SosButtonLayoutStore` in
/// `seseRide/seseRide/Services/SosButtonLayoutStore.swift`.
class SosButtonLayoutController extends ChangeNotifier {
  SosButtonLayoutController._() {
    ensureLoaded();
  }

  static final SosButtonLayoutController instance =
      SosButtonLayoutController._();

  static const double minButtonSize = 44.0;
  static const double maxButtonSize = 80.0;
  static const double defaultButtonSize = 56.0;

  static const String _keyX = 'sos_button_norm_x';
  static const String _keyY = 'sos_button_norm_y';
  static const String _keySize = 'sos_button_size';
  static const String _keyLocked = 'sos_button_locked';

  double? _normalizedX;
  double? _normalizedY;
  double _buttonSize = defaultButtonSize;
  bool _isPositionLocked = false;
  int _suppressionCount = 0;
  bool _loaded = false;

  // Global authenticated shell & active-trip binding for the root SOS overlay
  AppUser? _activeUser;
  String _activeRole = 'customer';
  bool _isOnActiveTrip = false;
  String? _activeTripId;
  String? _activeTripDriverUid;
  String? _activeTripDriverName;
  String? _activeTripVehiclePlate;

  double? get normalizedX => _normalizedX;
  double? get normalizedY => _normalizedY;
  double get buttonSize => _buttonSize;
  bool get isPositionLocked => _isPositionLocked;
  bool get isSuppressedForPermissionsBoard => _suppressionCount > 0;
  bool get isSuppressed => _suppressionCount > 0;
  bool get hasCustomPosition => _normalizedX != null && _normalizedY != null;
  double get scaleFactor => _buttonSize / defaultButtonSize;

  AppUser? get activeUser => _activeUser;
  String get activeRole => _activeRole;
  bool get isOnActiveTrip => _isOnActiveTrip;
  String? get activeTripId => _activeTripId;
  String? get activeTripDriverUid => _activeTripDriverUid;
  String? get activeTripDriverName => _activeTripDriverName;
  String? get activeTripVehiclePlate => _activeTripVehiclePlate;

  bool _notifyScheduled = false;

  /// Notifies listeners safely, deferring to a post-frame callback when called
  /// during build or tree finalization (`initState` / `dispose`) so Flutter
  /// never throws `setState() or markNeedsBuild() called during build / locked`.
  void _safeNotifyListeners() {
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_notifyScheduled) return;
      _notifyScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _notifyScheduled = false;
        notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  void pushSuppression() {
    _suppressionCount += 1;
    _safeNotifyListeners();
  }

  void popSuppression() {
    if (_suppressionCount > 0) {
      _suppressionCount -= 1;
      _safeNotifyListeners();
    }
  }

  void setSuppressedForPermissionsBoard(bool suppressed) {
    if (suppressed) {
      pushSuppression();
    } else {
      popSuppression();
    }
  }

  void bindShellUser(AppUser user, {required String role}) {
    final changed =
        _activeUser?.uid != user.uid ||
        _activeRole != role ||
        _activeUser?.fullName != user.fullName ||
        _activeUser?.phoneNumber != user.phoneNumber;
    _activeUser = user;
    _activeRole = role;
    if (changed) _safeNotifyListeners();
  }

  void unbindShellUser(String uid) {
    if (_activeUser?.uid != uid) return;
    _activeUser = null;
    _isOnActiveTrip = false;
    _activeTripId = null;
    _activeTripDriverUid = null;
    _activeTripDriverName = null;
    _activeTripVehiclePlate = null;
    _safeNotifyListeners();
  }

  void setActiveTripContext({
    required bool isOnActiveTrip,
    String? tripId,
    String? driverUid,
    String? driverName,
    String? vehiclePlate,
  }) {
    final changed =
        _isOnActiveTrip != isOnActiveTrip ||
        _activeTripId != tripId ||
        _activeTripDriverUid != driverUid ||
        _activeTripDriverName != driverName ||
        _activeTripVehiclePlate != vehiclePlate;
    _isOnActiveTrip = isOnActiveTrip;
    _activeTripId = tripId;
    _activeTripDriverUid = driverUid;
    _activeTripDriverName = driverName;
    _activeTripVehiclePlate = vehiclePlate;
    if (changed) _safeNotifyListeners();
  }

  void clearActiveTripContext({String? onlyIfTripId}) {
    if (onlyIfTripId != null && _activeTripId != onlyIfTripId) return;
    if (!_isOnActiveTrip && _activeTripId == null) return;
    _isOnActiveTrip = false;
    _activeTripId = null;
    _activeTripDriverUid = null;
    _activeTripDriverName = null;
    _activeTripVehiclePlate = null;
    _safeNotifyListeners();
  }

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final x = prefs.getDouble(_keyX);
      final y = prefs.getDouble(_keyY);
      if (x != null && y != null && x.isFinite && y.isFinite) {
        _normalizedX = x.clamp(0.0, 1.0);
        _normalizedY = y.clamp(0.0, 1.0);
      }
      final savedSize = prefs.getDouble(_keySize);
      if (savedSize != null && savedSize.isFinite) {
        _buttonSize = savedSize.clamp(minButtonSize, maxButtonSize);
      }
      _isPositionLocked = prefs.getBool(_keyLocked) ?? false;
      notifyListeners();
    } catch (e) {
      debugPrint('[SosButtonLayoutController] load error: $e');
    }
  }

  Future<void> setNormalizedPosition(double x, double y) async {
    final cx = x.clamp(0.0, 1.0);
    final cy = y.clamp(0.0, 1.0);
    _normalizedX = cx;
    _normalizedY = cy;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_keyX, cx);
      await prefs.setDouble(_keyY, cy);
    } catch (e) {
      debugPrint('[SosButtonLayoutController] save position error: $e');
    }
  }

  Future<void> setButtonSize(double size) async {
    final clamped = size.clamp(minButtonSize, maxButtonSize);
    if ((_buttonSize - clamped).abs() < 0.01) return;
    _buttonSize = clamped;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_keySize, clamped);
    } catch (e) {
      debugPrint('[SosButtonLayoutController] save size error: $e');
    }
  }

  Future<void> setPositionLocked(bool locked) async {
    if (_isPositionLocked == locked) return;
    _isPositionLocked = locked;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_keyLocked, locked);
    } catch (e) {
      debugPrint('[SosButtonLayoutController] save lock error: $e');
    }
  }

  Future<void> reset() async {
    _normalizedX = null;
    _normalizedY = null;
    _buttonSize = defaultButtonSize;
    _isPositionLocked = false;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_keyX);
      await prefs.remove(_keyY);
      await prefs.setDouble(_keySize, defaultButtonSize);
      await prefs.setBool(_keyLocked, false);
    } catch (e) {
      debugPrint('[SosButtonLayoutController] reset error: $e');
    }
  }
}
