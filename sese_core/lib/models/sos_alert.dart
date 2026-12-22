import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:sese_core/models/family_link.dart';

/// Emergency contact entry stored in `users/{uid}.sosEmergencyContacts`
/// (up to 5 contacts) or inherited from minor KYC / linked `family_links`.
class SosEmergencyContact {
  static const String statusPending = 'pending';
  static const String statusConfirmed = 'confirmed';
  static const String statusDeclined = 'declined';
  static const String statusSavedExternal = 'saved_external';

  final String id;
  final String fullName;
  final String relationship;
  final String phoneNumber;
  final String phoneNormalized;
  final bool notifyOnSos;
  final bool isLockedPrimary;
  final String? uid;
  final String? linkedUserId;
  final String status;
  final String? requestId;
  final DateTime? respondedAt;

  const SosEmergencyContact({
    required this.id,
    required this.fullName,
    required this.relationship,
    required this.phoneNumber,
    required this.phoneNormalized,
    this.notifyOnSos = true,
    this.isLockedPrimary = false,
    this.uid,
    this.linkedUserId,
    this.status = statusSavedExternal,
    this.requestId,
    this.respondedAt,
  });

  bool get isPending => status == statusPending;
  bool get isConfirmed => status == statusConfirmed || isLockedPrimary;
  bool get isDeclined => status == statusDeclined;
  bool get isSavedExternal => status == statusSavedExternal;

  SosEmergencyContact copyWith({
    String? fullName,
    String? relationship,
    String? phoneNumber,
    String? phoneNormalized,
    bool? notifyOnSos,
    bool? isLockedPrimary,
    String? uid,
    String? linkedUserId,
    String? status,
    String? requestId,
    DateTime? respondedAt,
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
      linkedUserId: linkedUserId ?? this.linkedUserId,
      status: status ?? this.status,
      requestId: requestId ?? this.requestId,
      respondedAt: respondedAt ?? this.respondedAt,
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'fullName': fullName.trim(),
        'relationship': relationship.trim(),
        'phoneNumber': phoneNumber.trim(),
        'phoneNormalized': phoneNormalized.trim(),
        'notifyOnSos': notifyOnSos,
        'status': status,
        if ((linkedUserId ?? uid ?? '').isNotEmpty)
          'linkedUserId': linkedUserId ?? uid,
        if ((uid ?? linkedUserId ?? '').isNotEmpty) 'uid': uid ?? linkedUserId,
        if (requestId != null && requestId!.isNotEmpty) 'requestId': requestId,
        if (respondedAt != null) 'respondedAt': respondedAt!.toIso8601String(),
      };

  Map<String, dynamic> toNotifiedMap() => {
        'fullName': fullName.trim(),
        'phoneNormalized': phoneNormalized.trim(),
        'uid': linkedUserId ?? uid,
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
    final rawUid = (m['linkedUserId'] ?? m['uid'] ?? '').toString().trim();
    final rawStatus = (m['status'] ?? '').toString().trim().toLowerCase();
    final resolvedStatus = locked
        ? statusConfirmed
        : (rawStatus == statusPending ||
                rawStatus == statusConfirmed ||
                rawStatus == statusDeclined ||
                rawStatus == statusSavedExternal)
            ? rawStatus
            : (rawUid.isNotEmpty ? statusPending : statusSavedExternal);
    final rawReqId = (m['requestId'] ?? '').toString().trim();
    DateTime? parsedResponded;
    final rawResp = m['respondedAt'];
    if (rawResp is Timestamp) {
      parsedResponded = rawResp.toDate();
    } else if (rawResp is String && rawResp.trim().isNotEmpty) {
      parsedResponded = DateTime.tryParse(rawResp.trim());
    }
    return SosEmergencyContact(
      id: id.isNotEmpty ? id : 'c_${DateTime.now().millisecondsSinceEpoch}',
      fullName: name.isEmpty ? effectiveNorm : name,
      relationship: (m['relationship'] ?? 'Emergency Contact').toString().trim(),
      phoneNumber: phone.isEmpty ? effectiveNorm : phone,
      phoneNormalized: effectiveNorm,
      notifyOnSos: m['notifyOnSos'] != false,
      isLockedPrimary: locked,
      uid: rawUid.isEmpty ? null : rawUid,
      linkedUserId: rawUid.isEmpty ? null : rawUid,
      status: resolvedStatus,
      requestId: rawReqId.isEmpty ? null : rawReqId,
      respondedAt: parsedResponded,
    );
  }
}

/// Server-managed pending/responded request stored in
/// `emergency_contact_requests/{requestId}`.
class EmergencyContactRequest {
  final String id;
  final String requesterUid;
  final String requesterName;
  final String requesterFirstName;
  final String requesterPhoneNormalized;
  final String recipientUid;
  final String recipientName;
  final String recipientPhoneNormalized;
  final String contactId;
  final String relationship;
  final String status;
  final DateTime? createdAt;
  final DateTime? respondedAt;

  const EmergencyContactRequest({
    required this.id,
    required this.requesterUid,
    required this.requesterName,
    required this.requesterFirstName,
    required this.requesterPhoneNormalized,
    required this.recipientUid,
    required this.recipientName,
    required this.recipientPhoneNormalized,
    required this.contactId,
    required this.relationship,
    required this.status,
    this.createdAt,
    this.respondedAt,
  });

  bool get isPending => status == SosEmergencyContact.statusPending;
  bool get isConfirmed => status == SosEmergencyContact.statusConfirmed;
  bool get isDeclined => status == SosEmergencyContact.statusDeclined;

  factory EmergencyContactRequest.fromDoc(
      DocumentSnapshot<Map<String, dynamic>> doc) {
    final m = doc.data() ?? const <String, dynamic>{};
    DateTime? parseTs(dynamic raw) {
      if (raw is Timestamp) return raw.toDate();
      if (raw is String) return DateTime.tryParse(raw);
      return null;
    }

    final reqName = (m['requesterName'] ?? 'A SeSe Ride user').toString().trim();
    final reqFirst = (m['requesterFirstName'] ?? '').toString().trim();
    return EmergencyContactRequest(
      id: doc.id,
      requesterUid: (m['requesterUid'] ?? '').toString().trim(),
      requesterName: reqName,
      requesterFirstName: reqFirst.isNotEmpty
          ? reqFirst
          : (reqName.split(RegExp(r'\s+')).firstOrNull ?? 'Someone'),
      requesterPhoneNormalized:
          (m['requesterPhoneNormalized'] ?? '').toString().trim(),
      recipientUid: (m['recipientUid'] ?? '').toString().trim(),
      recipientName: (m['recipientName'] ?? '').toString().trim(),
      recipientPhoneNormalized:
          (m['recipientPhoneNormalized'] ?? '').toString().trim(),
      contactId: (m['contactId'] ?? '').toString().trim(),
      relationship:
          (m['relationship'] ?? 'Emergency Contact').toString().trim(),
      status: (m['status'] ?? SosEmergencyContact.statusPending)
          .toString()
          .trim()
          .toLowerCase(),
      createdAt: parseTs(m['createdAt']),
      respondedAt: parseTs(m['respondedAt']),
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

/// Metadata for a single uploaded SOS ambient audio chunk stored in
/// `sos_alerts/{alertId}.audioClips`.
class SosAudioClip {
  final int chunkIndex;
  final String storagePath;
  final String downloadUrl;
  final int durationSeconds;
  final DateTime? recordedAt;
  final String recordedAtIso;

  const SosAudioClip({
    required this.chunkIndex,
    required this.storagePath,
    required this.downloadUrl,
    required this.durationSeconds,
    this.recordedAt,
    required this.recordedAtIso,
  });

  Map<String, dynamic> toMap() => {
        'chunkIndex': chunkIndex,
        'storagePath': storagePath,
        'downloadUrl': downloadUrl,
        'durationSeconds': durationSeconds,
        'recordedAt': recordedAtIso,
      };

  static SosAudioClip? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    final url = (m['downloadUrl'] ?? '').toString().trim();
    if (url.isEmpty) return null;
    final rawRecorded = m['recordedAt'];
    DateTime? parsedDt;
    String iso = '';
    if (rawRecorded is Timestamp) {
      parsedDt = rawRecorded.toDate();
      iso = parsedDt.toUtc().toIso8601String();
    } else if (rawRecorded is String) {
      iso = rawRecorded;
      parsedDt = DateTime.tryParse(rawRecorded);
    }
    return SosAudioClip(
      chunkIndex: (m['chunkIndex'] as num?)?.toInt() ?? 0,
      storagePath: (m['storagePath'] ?? '').toString().trim(),
      downloadUrl: url,
      durationSeconds: (m['durationSeconds'] as num?)?.toInt() ?? 0,
      recordedAt: parsedDt,
      recordedAtIso: iso,
    );
  }
}

/// Real-time battery and network telemetry snapshot written alongside 5-second
/// GPS updates in `sos_alerts/{alertId}.deviceTelemetry`.
class SosDeviceTelemetry {
  final int batteryLevel; // 0..100, or -1 if unavailable
  final bool isCharging;
  final String networkType; // 'wifi' | 'cellular' | 'offline'
  final DateTime? lastSeenAt;

  const SosDeviceTelemetry({
    required this.batteryLevel,
    required this.isCharging,
    required this.networkType,
    this.lastSeenAt,
  });

  Map<String, dynamic> toFirestoreMap() => {
        'batteryLevel': batteryLevel.clamp(-1, 100),
        'isCharging': isCharging,
        'networkType': networkType,
        'lastSeenAt': FieldValue.serverTimestamp(),
      };

  static SosDeviceTelemetry? fromMap(dynamic raw) {
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    DateTime? seen;
    final rawSeen = m['lastSeenAt'];
    if (rawSeen is Timestamp) {
      seen = rawSeen.toDate();
    } else if (rawSeen is String) {
      seen = DateTime.tryParse(rawSeen);
    }
    final net = (m['networkType'] ?? 'offline').toString().trim().toLowerCase();
    return SosDeviceTelemetry(
      batteryLevel: (m['batteryLevel'] as num?)?.toInt() ?? -1,
      isCharging: m['isCharging'] == true,
      networkType: (net == 'wifi' || net == 'cellular' || net == 'offline')
          ? net
          : 'offline',
      lastSeenAt: seen,
    );
  }
}

/// Admin-configurable remote safety parameters stored in
/// `app_config/safety_settings` (with safe defaults if not yet created).
class SafetySettings {
  static const int defaultMaxRecordingMinutes = 5;
  static const int defaultChunkDurationSeconds = 30;
  static const int defaultRideCheckStopThresholdMinutes = 4;

  final bool sosAudioEnabled;
  final int sosMaxRecordingMinutes;
  final int sosChunkDurationSeconds;
  final int rideCheckStopThresholdMinutes;
  final DateTime? updatedAt;
  final String? updatedBy;

  const SafetySettings({
    this.sosAudioEnabled = true,
    this.sosMaxRecordingMinutes = defaultMaxRecordingMinutes,
    this.sosChunkDurationSeconds = defaultChunkDurationSeconds,
    this.rideCheckStopThresholdMinutes = defaultRideCheckStopThresholdMinutes,
    this.updatedAt,
    this.updatedBy,
  });

  static const SafetySettings defaults = SafetySettings();

  SafetySettings copyWith({
    bool? sosAudioEnabled,
    int? sosMaxRecordingMinutes,
    int? sosChunkDurationSeconds,
    int? rideCheckStopThresholdMinutes,
  }) {
    return SafetySettings(
      sosAudioEnabled: sosAudioEnabled ?? this.sosAudioEnabled,
      sosMaxRecordingMinutes:
          sosMaxRecordingMinutes ?? this.sosMaxRecordingMinutes,
      sosChunkDurationSeconds:
          sosChunkDurationSeconds ?? this.sosChunkDurationSeconds,
      rideCheckStopThresholdMinutes:
          rideCheckStopThresholdMinutes ?? this.rideCheckStopThresholdMinutes,
      updatedAt: updatedAt,
      updatedBy: updatedBy,
    );
  }

  Map<String, dynamic> toFirestoreMap({String? updatedByUid}) => {
        'sosAudioEnabled': sosAudioEnabled,
        'sosMaxRecordingMinutes': sosMaxRecordingMinutes.clamp(1, 60),
        'sosChunkDurationSeconds': sosChunkDurationSeconds.clamp(10, 120),
        'rideCheckStopThresholdMinutes':
            rideCheckStopThresholdMinutes.clamp(1, 30),
        'updatedAt': FieldValue.serverTimestamp(),
        if (updatedByUid != null && updatedByUid.isNotEmpty)
          'updatedBy': updatedByUid,
      };

  factory SafetySettings.fromMap(Map<String, dynamic>? map) {
    if (map == null) return defaults;
    DateTime? parsedUpdated;
    final rawUpd = map['updatedAt'];
    if (rawUpd is Timestamp) {
      parsedUpdated = rawUpd.toDate();
    } else if (rawUpd is String) {
      parsedUpdated = DateTime.tryParse(rawUpd);
    }
    return SafetySettings(
      sosAudioEnabled: map['sosAudioEnabled'] != false,
      sosMaxRecordingMinutes:
          ((map['sosMaxRecordingMinutes'] as num?)?.toInt() ??
                  defaultMaxRecordingMinutes)
              .clamp(1, 60),
      sosChunkDurationSeconds:
          ((map['sosChunkDurationSeconds'] as num?)?.toInt() ??
                  defaultChunkDurationSeconds)
              .clamp(10, 120),
      rideCheckStopThresholdMinutes:
          ((map['rideCheckStopThresholdMinutes'] as num?)?.toInt() ??
                  defaultRideCheckStopThresholdMinutes)
              .clamp(1, 30),
      updatedAt: parsedUpdated,
      updatedBy: (map['updatedBy'] as String?)?.trim(),
    );
  }
}

/// Shared Firestore model for `sos_alerts/{alertId}`.
/// Mirrors `SosAlert` in `seseRide/seseRide/Models/SosAlert.swift`.
class SosAlert {
  static const String statusActive = 'active';
  static const String statusResolved = 'resolved';

  static const String audioStatusRecording = 'recording';
  static const String audioStatusCompleted = 'completed';
  static const String audioStatusDisabled = 'disabled';
  static const String audioStatusPermissionDenied = 'permission_denied';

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
  final String? audioRecordingStatus;
  final List<SosAudioClip> audioClips;
  final SosDeviceTelemetry? deviceTelemetry;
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
    this.audioRecordingStatus,
    this.audioClips = const [],
    this.deviceTelemetry,
    this.createdAt,
    this.resolvedAt,
    this.resolvedByUid,
  });

  bool get isActive => status == statusActive;
  bool get isRecordingAudio => audioRecordingStatus == audioStatusRecording;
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

    final clipsRaw = map['audioClips'];
    final clips = <SosAudioClip>[];
    if (clipsRaw is List) {
      for (final item in clipsRaw) {
        final c = SosAudioClip.fromMap(item);
        if (c != null) clips.add(c);
      }
      clips.sort((a, b) => a.chunkIndex.compareTo(b.chunkIndex));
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
      audioRecordingStatus: optStr(map['audioRecordingStatus']),
      audioClips: clips,
      deviceTelemetry: SosDeviceTelemetry.fromMap(map['deviceTelemetry']),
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
