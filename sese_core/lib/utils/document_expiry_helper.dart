import 'package:sese_core/models/vehicle_category.dart';
import 'package:sese_core/models/vehicle_documents.dart';
import 'package:sese_core/models/vehicle_model.dart';

/// Represents a single tracked expiring credential or vehicle document.
class TrackedDocumentExpiry {
  final String key;
  final String label;
  final String source; // 'driver' | 'vehicle'
  final String? vehicleId;
  final String? vehicleTitle;
  final String? documentSlotKey;
  final String? documentUrl;
  final DateTime expiresAt;

  const TrackedDocumentExpiry({
    required this.key,
    required this.label,
    required this.source,
    this.vehicleId,
    this.vehicleTitle,
    this.documentSlotKey,
    this.documentUrl,
    required this.expiresAt,
  });

  Duration remainingFrom(DateTime now) => expiresAt.difference(now);

  bool isExpiredAt(DateTime now) => !expiresAt.isAfter(now);
}

/// Aggregated compliance state across a driver's profile IDs and fleet vehicles.
class DocumentComplianceSummary {
  final List<TrackedDocumentExpiry> items;
  final bool adminOverrideEnabled;
  final String? adminOverrideReason;
  final DateTime? adminOverrideExpiresAt;
  final String? adminOverrideBySeqId;
  final DateTime evaluatedAt;

  const DocumentComplianceSummary({
    required this.items,
    required this.adminOverrideEnabled,
    this.adminOverrideReason,
    this.adminOverrideExpiresAt,
    this.adminOverrideBySeqId,
    required this.evaluatedAt,
  });

  bool get isAdminOverrideActive {
    if (!adminOverrideEnabled) return false;
    final exp = adminOverrideExpiresAt;
    if (exp == null) return true;
    return exp.isAfter(evaluatedAt);
  }

  List<TrackedDocumentExpiry> get expiredItems => items
      .where((i) => i.isExpiredAt(evaluatedAt))
      .toList(growable: false);

  List<TrackedDocumentExpiry> get within7DaysItems => items
      .where((i) =>
          i.remainingFrom(evaluatedAt) <= const Duration(days: 7))
      .toList(growable: false);

  List<TrackedDocumentExpiry> get within3DaysItems => items
      .where((i) =>
          i.remainingFrom(evaluatedAt) <= const Duration(days: 3))
      .toList(growable: false);

  TrackedDocumentExpiry? get mostUrgent {
    if (items.isEmpty) return null;
    final sorted = items.toList()
      ..sort((a, b) => a.expiresAt.compareTo(b.expiresAt));
    return sorted.first;
  }

  bool get anyExpired => expiredItems.isNotEmpty;

  bool get isOrderReceivingPaused => anyExpired && !isAdminOverrideActive;

  bool get shouldShowCountdownBadge {
    final urgent = mostUrgent;
    if (urgent == null) return false;
    if (isAdminOverrideActive) return false;
    return urgent.remainingFrom(evaluatedAt) <= const Duration(days: 3);
  }

  /// Renders the circular countdown badge text (`3` -> `2` -> `1` -> `54m` -> `0`).
  String get countdownBadgeLabel {
    final urgent = mostUrgent;
    if (urgent == null) return '';
    return formatCountdownBadge(urgent.remainingFrom(evaluatedAt));
  }

  static String formatCountdownBadge(Duration remaining) {
    if (remaining <= Duration.zero) return '0';
    if (remaining < const Duration(hours: 1)) {
      final mins = remaining.inMinutes.clamp(1, 59);
      return '${mins}m';
    }
    if (remaining <= const Duration(hours: 24)) return '1';
    if (remaining <= const Duration(hours: 48)) return '2';
    return '3';
  }

  static DateTime? parseDate(dynamic value) {
    if (value == null) return null;
    if (value is DateTime) return value;
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
    if (value is String) return DateTime.tryParse(value.trim());
    try {
      final dynamic dyn = value;
      return dyn.toDate() as DateTime;
    } catch (_) {
      return null;
    }
  }

  static DocumentComplianceSummary evaluate({
    required Map<String, dynamic> driverData,
    List<VehicleModel> vehicles = const [],
    DateTime? now,
  }) {
    final evalNow = now ?? DateTime.now();
    final items = <TrackedDocumentExpiry>[];

    final licenseExp = parseDate(driverData['licenseExpiry']);
    final idExp = parseDate(driverData['idExpiryDate']);
    final idType = (driverData['idType'] ?? '').toString().trim();
    final idFrontUrl = (driverData['idFrontUrl'] ?? '').toString().trim();
    final licenseRenewalUrl =
        (driverData['licenseRenewalUrl'] ?? '').toString().trim();
    final inspectionRenewalUrl =
        (driverData['inspectionRenewalUrl'] ?? '').toString().trim();
    final insuranceRenewalUrl =
        (driverData['insuranceRenewalUrl'] ?? '').toString().trim();
    final effectiveLicenseUrl = licenseRenewalUrl.isNotEmpty
        ? licenseRenewalUrl
        : (idFrontUrl.isNotEmpty ? idFrontUrl : null);

    if (licenseExp != null) {
      items.add(TrackedDocumentExpiry(
        key: 'driver_license',
        label: "Driver's License",
        source: 'driver',
        documentSlotKey: 'idFront',
        documentUrl: effectiveLicenseUrl,
        expiresAt: licenseExp,
      ));
    }

    if (idExp != null &&
        !(licenseExp != null && idType.toLowerCase().contains('license'))) {
      final label = idType.isNotEmpty ? idType : 'Government ID';
      items.add(TrackedDocumentExpiry(
        key: 'driver_id',
        label: label,
        source: 'driver',
        documentSlotKey: 'idFront',
        documentUrl: idFrontUrl.isNotEmpty ? idFrontUrl : null,
        expiresAt: idExp,
      ));
    }

    final inspectionExp = parseDate(driverData['inspectionExpiry']);
    if (inspectionExp != null) {
      items.add(TrackedDocumentExpiry(
        key: 'driver_inspection',
        label: 'Vehicle Inspection',
        source: 'driver',
        documentUrl:
            inspectionRenewalUrl.isNotEmpty ? inspectionRenewalUrl : null,
        expiresAt: inspectionExp,
      ));
    }

    final insuranceExp = parseDate(driverData['insuranceExpiry']);
    if (insuranceExp != null) {
      items.add(TrackedDocumentExpiry(
        key: 'driver_insurance',
        label: 'Vehicle Insurance',
        source: 'driver',
        documentUrl:
            insuranceRenewalUrl.isNotEmpty ? insuranceRenewalUrl : null,
        expiresAt: insuranceExp,
      ));
    }

    for (final v in vehicles) {
      if (v.lifecycleStatus == VehicleLifecycleStatus.archived ||
          v.isDeletionRequested) {
        continue;
      }
      final reqSlots = VehicleDocumentRequirements.forCategory(v.category).slots;
      final labelMap = {for (final s in reqSlots) s.key: s.label};
      for (final entry in v.documentExpiries.entries) {
        final slotLabel = labelMap[entry.key] ?? entry.key;
        final docUrl = v.documents[slotLabel] ?? v.documents[entry.key];
        items.add(TrackedDocumentExpiry(
          key: 'vehicle_${v.id}_${entry.key}',
          label: '$slotLabel (${v.licensePlate.isNotEmpty ? v.licensePlate : v.displayTitle})',
          source: 'vehicle',
          vehicleId: v.id,
          vehicleTitle: v.displayTitle,
          documentSlotKey: entry.key,
          documentUrl: docUrl,
          expiresAt: entry.value,
        ));
      }
    }

    final overrideRaw = driverData['adminDocumentOverride'];
    final overrideMap =
        overrideRaw is Map ? Map<String, dynamic>.from(overrideRaw) : const <String, dynamic>{};

    return DocumentComplianceSummary(
      items: items,
      adminOverrideEnabled: overrideMap['enabled'] == true,
      adminOverrideReason: overrideMap['reason']?.toString(),
      adminOverrideExpiresAt: parseDate(overrideMap['expiresAt']),
      adminOverrideBySeqId: overrideMap['overriddenBySeqId']?.toString(),
      evaluatedAt: evalNow,
    );
  }
}
