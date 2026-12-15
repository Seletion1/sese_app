import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:sese_core/models/family_link.dart';

/// Emergency contact entry stored in `users/{uid}.sosEmergencyContacts`
/// (up to 5 contacts) or inherited from minor KYC / linked `family_links`.
class SosEmergencyContact {
  final String id;
  final String fullName;
  final String relationship;
  final String phoneNumber;
  final String phoneNormalized;
  final bool notifyOnSos;
  final bool isLockedPrimary;
  final String? uid;

  const SosEmergencyContact({
    required this.id,
    required this.fullName,
    required this.relationship,
    required this.phoneNumber,
    required this.phoneNormalized,
    this.notifyOnSos = true,
    this.isLockedPrimary = false,
    this.uid,
  });

  SosEmergencyContact copyWith({
    String? fullName,
    String? relationship,
    String? phoneNumber,
    String? phoneNormalized,
    bool? notifyOnSos,
    bool? isLockedPrimary,
    String? uid,
  }) {
    return SosEmergencyContact(
      id: id,
      fullName: fullName ?? this.fullName,
      relationship: relationship ?? this.relationship,
      phoneNumber: phoneNumber ?? this.phoneNumber,
      phoneNormalized: phoneNormalized ?? this.phoneNormalized,
      notifyOnSos: notifyOnSos ?? this.notifyOnSos,
      isLockedPrimary: isLockedPrimary ?? this.isLockedPrimary,
      uid: uid ?? this.uid,
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'fullName': fullName.trim(),
        'relationship': relationship.trim(),
        'phoneNumber': phoneNumber.trim(),
        'phoneNormalized': phoneNormalized.trim(),
        'notifyOnSos': notifyOnSos,
        if (uid != null && uid!.isNotEmpty) 'uid': uid,
      };

  Map<String, dynamic> toNotifiedMap() => {
        'fullName': fullName.trim(),
        'phoneNormalized': phoneNormalized.trim(),
        'uid': uid,
      };

  static SosEmergencyContact? fromMap(dynamic raw, {bool locked = false}) {
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    final name = (m['fullName'] ?? m['name'] ?? '').toString().trim();
    final phone = (m['phoneNumber'] ?? m['phone'] ?? '').toString().trim();
    final norm = (m['phoneNormalized'] ?? '').toString().trim();
    final effectiveNorm =
        norm.isNotEmpty ? norm : AgeVerificationRules.normalizePhone(phone);
    if (effectiveNorm.isEmpty && name.isEmpty) return null;
    final id = (m['id'] ?? effectiveNorm).toString().trim();
    final rawUid = (m['uid'] ?? '').toString().trim();
    return SosEmergencyContact(
      id: id.isNotEmpty ? id : 'c_${DateTime.now().millisecondsSinceEpoch}',
      fullName: name.isEmpty ? effectiveNorm : name,
      relationship: (m['relationship'] ?? 'Emergency Contact').toString().trim(),
      phoneNumber: phone.isEmpty ? effectiveNorm : phone,
      phoneNormalized: effectiveNorm,
      notifyOnSos: m['notifyOnSos'] != false,
      isLockedPrimary: locked,
      uid: rawUid.isEmpty ? null : rawUid,
    );
  }
}

/// Live GPS point for `sos_alerts/{alertId}.currentLocation` and `locationTrail`.
class SosLocationPoint {
  final double lat;
  final double lng;
  final double speed;
  final double heading;
  final String timestampIso;
  final DateTime? updatedAt;

  const SosLocationPoint({
    required this.lat,
    required this.lng,
    this.speed = 0.0,
    this.heading = 0.0,
    required this.timestampIso,
    this.updatedAt,
  });

  Map<String, dynamic> toCurrentLocationMap() => {
        'lat': lat,
        'lng': lng,
        'speed': speed,
        'heading': heading,
        'updatedAt': FieldValue.serverTimestamp(),
      };

  Map<String, dynamic> toTrailMap() => {
        'lat': lat,
        'lng': lng,
        'timestamp': timestampIso,
      };

  static SosLocationPoint? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    final lat = (m['lat'] as num?)?.toDouble();
    final lng = (m['lng'] as num?)?.toDouble();
    if (lat == null || lng == null) return null;
    DateTime? parsedUpdated;
    final rawUpd = m['updatedAt'];
    if (rawUpd is Timestamp) {
      parsedUpdated = rawUpd.toDate();
    } else if (rawUpd is String) {
      parsedUpdated = DateTime.tryParse(rawUpd);
    }
    final tsIso = (m['timestamp'] ?? parsedUpdated?.toIso8601String() ?? '')
        .toString();
    return SosLocationPoint(
      lat: lat,
      lng: lng,
      speed: (m['speed'] as num?)?.toDouble() ?? 0.0,
      heading: (m['heading'] as num?)?.toDouble() ?? 0.0,
      timestampIso: tsIso,
      updatedAt: parsedUpdated ?? DateTime.tryParse(tsIso),
    );
  }
}

/// Shared Firestore model for `sos_alerts/{alertId}`.
/// Mirrors `SosAlert` in `seseRide/seseRide/Models/SosAlert.swift`.
class SosAlert {
  static const String statusActive = 'active';
  static const String statusResolved = 'resolved';

  final String alertId;
  final String triggeredByUid;
  final String triggeredByName;
  final String triggeredByPhone;
  final String triggeredByRole; // 'customer' | 'driver'
  final bool isMinor;
  final String status;
  final String? activeTripId;
  final String? activeTripDriverUid;
  final String? activeTripDriverName;
  final String? activeTripVehiclePlate;
  final SosLocationPoint? currentLocation;
  final List<SosLocationPoint> locationTrail;
  final List<Map<String, dynamic>> notifiedContacts;
  final List<String> notifiedContactUids;
  final List<String> notifiedContactPhones;
  final DateTime? createdAt;
  final DateTime? resolvedAt;
  final String? resolvedByUid;

  const SosAlert({
    required this.alertId,
    required this.triggeredByUid,
    required this.triggeredByName,
    required this.triggeredByPhone,
    required this.triggeredByRole,
    required this.isMinor,
    required this.status,
    this.activeTripId,
    this.activeTripDriverUid,
    this.activeTripDriverName,
    this.activeTripVehiclePlate,
    this.currentLocation,
    this.locationTrail = const [],
    this.notifiedContacts = const [],
    this.notifiedContactUids = const [],
    this.notifiedContactPhones = const [],
    this.createdAt,
    this.resolvedAt,
    this.resolvedByUid,
  });

  bool get isActive => status == statusActive;
  String get shareTrackingUrl => 'https://seseride.com/sos/$alertId';

  factory SosAlert.fromMap(String id, Map<String, dynamic> map) {
    DateTime? parseTs(dynamic v) {
      if (v is Timestamp) return v.toDate();
      if (v is DateTime) return v;
      if (v is String) return DateTime.tryParse(v);
      return null;
    }

    String? optStr(dynamic v) {
      final s = (v ?? '').toString().trim();
      return s.isEmpty ? null : s;
    }

    final trailRaw = map['locationTrail'];
    final trail = <SosLocationPoint>[];
    if (trailRaw is List) {
      for (final item in trailRaw) {
        final p = SosLocationPoint.fromMap(item);
        if (p != null) trail.add(p);
      }
    }

    final contactsRaw = map['notifiedContacts'];
    final contacts = <Map<String, dynamic>>[];
    if (contactsRaw is List) {
      for (final item in contactsRaw) {
        if (item is Map) contacts.add(Map<String, dynamic>.from(item));
      }
    }

    List<String> strList(dynamic raw) {
      if (raw is! List) return const [];
      return raw
          .map((e) => (e ?? '').toString().trim())
          .where((e) => e.isNotEmpty)
          .toList();
    }

    return SosAlert(
      alertId: optStr(map['alertId']) ?? id,
      triggeredByUid: (map['triggeredByUid'] ?? '').toString().trim(),
      triggeredByName: (map['triggeredByName'] ?? 'SeSe User').toString().trim(),
      triggeredByPhone: (map['triggeredByPhone'] ?? '').toString().trim(),
      triggeredByRole: (map['triggeredByRole'] ?? 'customer').toString().trim(),
      isMinor: map['isMinor'] == true,
      status: (map['status'] ?? statusActive).toString().trim(),
      activeTripId: optStr(map['activeTripId']),
      activeTripDriverUid: optStr(map['activeTripDriverUid']),
      activeTripDriverName: optStr(map['activeTripDriverName']),
      activeTripVehiclePlate: optStr(map['activeTripVehiclePlate']),
      currentLocation: SosLocationPoint.fromMap(map['currentLocation']),
      locationTrail: trail,
      notifiedContacts: contacts,
      notifiedContactUids: strList(map['notifiedContactUids']),
      notifiedContactPhones: strList(map['notifiedContactPhones']),
      createdAt: parseTs(map['createdAt']),
      resolvedAt: parseTs(map['resolvedAt']),
      resolvedByUid: optStr(map['resolvedByUid']),
    );
  }
}

/// User's live safety profile preferences & contacts.
class UserSafetyProfile {
  final bool isMinor;
  final bool showSosOnIdleHome;
  final List<SosEmergencyContact> savedContacts;
  final SosEmergencyContact? kycGuardianContact;

  const UserSafetyProfile({
    this.isMinor = false,
    this.showSosOnIdleHome = true,
    this.savedContacts = const [],
    this.kycGuardianContact,
  });

  /// Effective visibility on idle home screen:
  /// Minors can NEVER hide SOS; adults default to true unless explicitly toggled off.
  bool get shouldShowSosOnIdleHome => isMinor ? true : showSosOnIdleHome;
}
